import SwiftUI
import Synchronization

/// Resolves CSS styles for the entire DOM tree using the cascade algorithm.
///
/// `nonisolated` (perf fix, style off the main thread): the app target's default isolation is `MainActor`, which made
/// every cascade called from `Task.detached` in `refreshCurrentDocumentStyles` hop back to the main thread. The cascade
/// is pure computation over the DOM + sheets; its shared caches/stores are lock- or atomic-protected.
nonisolated public struct StyleResolver: Sendable {

    private let stylesheets: CSSStyleSheetCollection
    private let viewport: CSSViewport
    /// First-paint prefix (`StyleResolverCache.skipSubtreeRoots`): `resolveAll` gives these elements
    /// `display: none` and does not style their descendants.
    var skipSubtreeRoots: Set<UUID> = []
    let valueParser: CSSValueParser
    /// `@container`: the page's query containers as its last layout measured them. Unmeasured (the default, and every
    /// pipeline that keeps none) = each container query takes its viewport answer.
    public var containerQueries = ContainerQueryTable()
    /// Where the cascade reports the query containers it styled (nil: not collected).
    public var containerSink: ContainerQuerySink?
    /// Incremental cascade: these elements restyle their whole subtree (a query container whose size changed).
    public var forceSubtreeRoots: Set<UUID> = []

    /// Tag-indexed rule buckets: maps a lowercased tag name to the rules whose
    /// subject selector targets that tag.
    private let rulesByTag: [String: [CSSRule]]
    /// Class-indexed rule buckets: maps a class name to rules whose subject
    /// selector requires that class (and has no tag constraint).
    private let rulesByClass: [String: [CSSRule]]
    /// ID-indexed rule buckets: maps an ID to rules whose subject selector
    /// requires that ID (and has no tag or class constraint).
    private let rulesByID: [String: [CSSRule]]
    /// Truly universal rules: selectors with no tag, class, or ID in the subject.
    private let universalRules: [CSSRule]
    /// perf fix (invalidation sets): the rule index's invalidation sets
    /// (`Style/StyleInvalidationSets.swift`), for the model's keyed restyle.
    let invalidationSets: StyleInvalidationSets
    /// The viewport the rules were indexed for (shadow tree scopes, `ShadowStyleScoping.swift`).
    var scopingViewport: CSSViewport { viewport }

    /// Builds the rule index for `stylesheets` (every rule, in document order).
    /// The model does not call this per refresh: it keeps one resolver per
    /// document in `StyleResolverCache` (perf fix: persistent resolver).
    public init(stylesheets: CSSStyleSheetCollection, viewport: CSSViewport = CSSViewport(width: 1024, height: 768)) {
        self.init(stylesheets: stylesheets, viewport: viewport,
                  index: StyleRuleIndex(stylesheets: stylesheets, viewport: viewport))
    }

    /// A resolver over an already built rule index (`StyleRuleIndex`: the
    /// tag / class / id / universal buckets of the viewport-matched rules, each
    /// with its cascade order).
    init(stylesheets: CSSStyleSheetCollection, viewport: CSSViewport, index: StyleRuleIndex) {
        self.stylesheets = stylesheets
        self.viewport = viewport
        self.valueParser = CSSValueParser(viewport: viewport)
        self.rulesByTag = index.rulesByTag
        self.rulesByClass = index.rulesByClass
        self.rulesByID = index.rulesByID
        self.universalRules = index.universalRules
        self.invalidationSets = index.invalidationSets
    }

    /// Resolve styles for every element in the DOM, returning a lookup table.
    /// When `phaseFilter` is non-nil, only properties belonging to that phase are applied.
    public func resolveAll(root: HNode, phaseFilter: CSSPropertyPhase? = nil) -> [UUID: ResolvedStyle] {
        // Main-thread stack fix: never on a thread whose stack we do not size
        // (the iPhone's main thread has 1 MB) — `StyleDeepStack`.
        StyleDeepStack.run { resolveAllOnDeepStack(root: root, phaseFilter: phaseFilter) }
    }

    private func resolveAllOnDeepStack(root: HNode, phaseFilter: CSSPropertyPhase?) -> [UUID: ResolvedStyle] {
        var styleMap: [UUID: ResolvedStyle] = [:]
        var inlineStyleCache: [String: [CSSDeclaration]] = [:]
        // The selector engine memoises `:has()` results for the duration of a
        // match pass — only while this is the one pass in flight (`beginStylePass`).
        Self.beginStylePass()
        defer { Self.endStylePass() }
        resolveTree(root: root, styleMap: &styleMap, inlineStyleCache: &inlineStyleCache, phaseFilter: phaseFilter)
        // Counters and quotes need the whole tree in document order (Lists 3 §4 / Generated Content 3 §3).
        if PseudoElementStore.shared.needsContentPass {
            CSSGeneratedContentPass.run(root: root, styleMap: &styleMap)
        }
        // `::marker` boxes need the list-item numbers.
        CSSListMarkerPass.run(root: root, styleMap: &styleMap)
        return styleMap
    }

    /// Publish the generated `::before` / `::after` boxes' styles under the
    /// synthetic nodes' own ids, so layout and paint look them up exactly like a
    /// real element's. The boxes themselves live in `PseudoElementStore` and are
    /// never children of the document (see `CSSPseudoElements.swift`).
    private static func registerPseudoStyles(for node: HNode, style: ResolvedStyle,
                                             styleMap: inout [UUID: ResolvedStyle],
                                             edit: IncrementalStyleEdit? = nil) {
        guard style.beforePseudo != nil || style.afterPseudo != nil else { return }
        PseudoElementStore.shared.registerStyles(of: node, style: style, into: &styleMap, edit: edit)
    }

    // MARK: `:has()` memo under concurrent passes (perf fix, style off the main thread)

    /// Style passes in flight. The selector engine's `:has()` memo
    /// (`CSSSelectorMatcher.beginMatchPass`) is one process-wide table, and since
    /// the refresh cascade runs off the main thread a forced flush can cascade
    /// on the main thread at the same time — against a DOM a script mutated
    /// after the background pass started. So the memo is on only while exactly
    /// one pass runs: a second pass switches it off (and clears it) for both,
    /// and it comes back with the next pass that starts alone.
    private static let activeStylePasses = Mutex<Int>(0)

    static func beginStylePass() {
        activeStylePasses.withLock { count in
            count += 1
            if count == 1 { CSSSelectorMatcher.beginMatchPass() } else { CSSSelectorMatcher.endMatchPass() }
        }
    }

    static func endStylePass() {
        activeStylePasses.withLock { count in
            count -= 1
            if count == 0 { CSSSelectorMatcher.endMatchPass() }
        }
    }

    /// UA default font-size (CSS `medium`).
    static let defaultFontSize: CGFloat = 16

    /// The root font-size that applies to `node`'s subtree: the `<html>` element's
    /// own computed font-size, or 16 px above/at the root.
    private static func rootFontSize(for node: HNode, style: ResolvedStyle, inherited: CGFloat) -> CGFloat {
        if node.tagName == "html" { return style.fontSize ?? defaultFontSize }
        return inherited
    }

    /// Resolve styles incrementally, recomputing only affected nodes and nodes
    /// whose parent style changed, while reusing previous styles elsewhere.
    /// Skips entire subtrees that contain no affected nodes when the parent
    /// style hasn't changed (no inherited style propagation needed).
    public func resolveIncremental(
        root: HNode,
        previousStyleMap: [UUID: ResolvedStyle],
        affectedNodeIDs: Set<UUID>
    ) -> [UUID: ResolvedStyle] {
        var styleMap = previousStyleMap
        resolveIncremental(root: root, styleMap: &styleMap, affectedNodeIDs: affectedNodeIDs, edit: nil)
        return styleMap
    }

    /// `resolveIncremental` on a map the caller owns, updated in place (perf
    /// fix: flush cost — `Style/IncrementalStyleEdit.swift`). With an `edit`,
    /// every overwritten entry's previous value is logged in it, and with its
    /// `documentOrder` state the counter / marker passes run only when this
    /// restyle can change their output; `edit == nil` runs them every time.
    public func resolveIncremental(
        root: HNode,
        styleMap: inout [UUID: ResolvedStyle],
        affectedNodeIDs: Set<UUID>,
        affectedNodes: [UUID: HNode]? = nil,
        edit: IncrementalStyleEdit?
    ) {
        // Main-thread stack fix: the forced flush calls this on the main thread
        // (1 MB on the iPhone) — run it where the stack is sized (`StyleDeepStack`).
        // The map is edited in place through the pointer: no copy (flush cost).
        withUnsafeMutablePointer(to: &styleMap) { map in
            StyleDeepStack.run {
                resolveIncrementalOnDeepStack(root: root, styleMap: &map.pointee, affectedNodeIDs: affectedNodeIDs,
                                              affectedNodes: affectedNodes, edit: edit)
            }
        }
    }

    private func resolveIncrementalOnDeepStack(
        root: HNode,
        styleMap: inout [UUID: ResolvedStyle],
        affectedNodeIDs: Set<UUID>,
        affectedNodes: [UUID: HNode]?,
        edit: IncrementalStyleEdit?
    ) {
        var inlineStyleCache: [String: [CSSDeclaration]] = [:]
        Self.beginStylePass()
        defer { Self.endStylePass() }

        // Pre-compute which nodes are on the path to an affected node so we can
        // skip entire subtrees that have no affected descendants.
        let ancestorsOfAffected = Self.buildAncestorSet(for: affectedNodeIDs, in: root, knownNodes: affectedNodes)

        resolveIncrementalTree(
            root: root,
            affectedNodeIDs: affectedNodeIDs,
            ancestorsOfAffected: ancestorsOfAffected,
            styleMap: &styleMap,
            inlineStyleCache: &inlineStyleCache,
            edit: edit
        )
        Self.runDocumentOrderPasses(root: root, styleMap: &styleMap, edit: edit)
    }

    /// Counters, quotes and `::marker` boxes after an incremental restyle.
    static func runDocumentOrderPasses(root: HNode, styleMap: inout [UUID: ResolvedStyle],
                                       edit: IncrementalStyleEdit?) {
        if let edit, let state = edit.documentOrder, state.isValid {
            // perf fix (flush cost): nothing the passes read changed — their
            // output is already in the map (`DocumentOrderPassState`).
            var run = edit.documentOrderChanged
            if !run, !edit.mutationsChecked { run = state.mutationsTouchPasses(edit.mutatedNodes, root: root) }
            edit.mutationsChecked = true
            if !run { edit.documentOrderPassSkips += 1; return }
        }
        edit?.documentOrderPassRuns += 1
        // Recomputed over the whole tree, not only the restyled part: one inserted list item renumbers every counter
        // after it.
        if PseudoElementStore.shared.needsContentPass {
            CSSGeneratedContentPass.run(root: root, styleMap: &styleMap, edit: edit)
        }
        // `::marker` boxes need the list-item numbers.
        CSSListMarkerPass.run(root: root, styleMap: &styleMap, edit: edit)
        edit?.documentOrderChanged = false
        edit?.mutationsChecked = true
        edit?.relevantAncestors = nil   // the passes re-noted the relevant elements
    }

    /// Build a set of all node IDs that are ancestors of any affected node.
    /// Used to quickly determine if a subtree contains affected descendants.
    /// `knownNodes` (perf fix: flush cost): the affected nodes, when the caller
    /// has them — then the tree is not walked to find them (a node not in the
    /// document is skipped, as the walk would not find it).
    private static func buildAncestorSet(for affectedNodeIDs: Set<UUID>, in root: HNode,
                                         knownNodes: [UUID: HNode]? = nil) -> Set<UUID> {
        guard !affectedNodeIDs.isEmpty else { return [] }
        var ancestors = Set<UUID>(minimumCapacity: affectedNodeIDs.count * 4)
        // Walk from each affected node up to root.
        // First build an ID→Node index for lookup.
        var idMap: [UUID: HNode] = [:]
        if let knownNodes, affectedNodeIDs.allSatisfy({ knownNodes[$0] != nil }) {
            for id in affectedNodeIDs {
                guard let node = knownNodes[id] else { continue }
                var top = node
                while let p = top.parent { top = p }
                if top == root { idMap[id] = node }
            }
        } else {
            func indexTree(_ node: HNode) {
                if affectedNodeIDs.contains(node.id) {
                    idMap[node.id] = node
                }
                for child in node.children { indexTree(child) }
                if let shadow = node.shadowRoot { for child in shadow.children { indexTree(child) } }
            }
            indexTree(root)
        }

        for nodeID in affectedNodeIDs {
            guard let node = idMap[nodeID] else { continue }
            // Flat-tree ancestors (shadow DOM: slot, shadow tree, host): the
            // incremental walk descends the flat tree (`flatTreeParent` is
            // `parent` until a shadow root exists).
            var ancestor = node.flatTreeParent
            while let current = ancestor {
                if ancestors.contains(current.id) { break } // Already traced this path
                ancestors.insert(current.id)
                ancestor = current.flatTreeParent
            }
        }
        return ancestors
    }

    /// Every property `inherit(from:to:)` propagates, plus the custom-property
    /// map and the `em`/`rem` bases. If two resolutions of the same element agree
    /// on all of them, nothing its descendants inherit has changed and the
    /// subtree can keep its existing styles.
    static func inheritedValuesMatch(_ a: ResolvedStyle, _ b: ResolvedStyle) -> Bool {
        if a.fontSize != b.fontSize { return false }
        // children's skipped state depends on it.
        if a.contentVisibility != b.contentVisibility { return false }
        // Registered custom properties (and any custom property) are inherited.
        if a.customProperties != b.customProperties { return false }
        if a.fontSizeIsAbsolute != b.fontSizeIsAbsolute { return false }
        if a.fontWeight != b.fontWeight { return false }
        if a.fontWeightNumber != b.fontWeightNumber || a.fontStretch != b.fontStretch
            || a.fontSynthesis != b.fontSynthesis || a.fontSizeKeyword != b.fontSizeKeyword { return false }
        if a.fontFamily != b.fontFamily { return false }
        if a.fontStyle != b.fontStyle { return false }
        if a.textAlign != b.textAlign { return false }
        if a.lineHeight != b.lineHeight { return false }
        if a.lineHeightMultiplier != b.lineHeightMultiplier { return false }
        if a.lineHeightIsNormal != b.lineHeightIsNormal { return false }
        if a.letterSpacing != b.letterSpacing { return false }
        if a.wordSpacing != b.wordSpacing { return false }
        if a.whiteSpace != b.whiteSpace { return false }
        if a.textTransform != b.textTransform { return false }
        if a.lineClamp != b.lineClamp { return false }
        if a.textOverflowEllipsis != b.textOverflowEllipsis { return false }
        if a.listStyleType != b.listStyleType { return false }
        if a.listStylePosition != b.listStylePosition || a.listStyleImage != b.listStyleImage { return false }
        if a.visibility != b.visibility { return false }
        if a.visibilitySpecified != b.visibilitySpecified { return false }
        if a.wordBreak != b.wordBreak { return false }
        if a.overflowWrap != b.overflowWrap { return false }
        if a.textAlignLogical != b.textAlignLogical { return false }
        if a.textAlignWebkitCenter != b.textAlignWebkitCenter { return false }
        if a.captionSideBottom != b.captionSideBottom || a.emptyCellsHide != b.emptyCellsHide { return false }
        if a.borderCollapse != b.borderCollapse || a.borderSpacingX != b.borderSpacingX
            || a.borderSpacingY != b.borderSpacingY { return false }
        if a.textIndent != b.textIndent || a.textIndentPercent != b.textIndentPercent
            || a.textIndentHanging != b.textIndentHanging || a.textIndentEachLine != b.textIndentEachLine {
            return false
        }
        if a.tabSize != b.tabSize || a.tabSizeIsLength != b.tabSizeIsLength { return false }
        if a.textAlignLast != b.textAlignLast { return false }
        if a.direction != b.direction { return false }
        if a.lineBreak != b.lineBreak || a.hyphens != b.hyphens { return false }
        if a.rubyPositionUnder != b.rubyPositionUnder { return false }
        if !fontFeaturesMatch(a, b) { return false }
        if a.colorSchemeSupportsDark != b.colorSchemeSupportsDark { return false }
        if a.colorSchemeSupportsLight != b.colorSchemeSupportsLight { return false }
        if sharedCustomPropertiesLegacy, a.customProperties != b.customProperties { return false }   // (compared above)
        if a.quotes != b.quotes { return false }
        if a.textShadows != b.textShadows || a.textUnderlineOffset != b.textUnderlineOffset
            || a.textUnderlinePosition != b.textUnderlinePosition
            || a.textDecorationSkipInk != b.textDecorationSkipInk { return false }
        // text fill / stroke are inherited.
        if a.webkitTextFillColor != b.webkitTextFillColor || a.webkitTextStrokeColor != b.webkitTextStrokeColor
            || a.webkitTextStrokeWidth != b.webkitTextStrokeWidth { return false }
        if a.imageRenderingValue != b.imageRenderingValue { return false }
        // `color` is a SwiftUI Color (not Equatable); compare its description.
        if (a.color == nil) != (b.color == nil) { return false }
        // (Style perf fix: `==` first — `String(describing:)` formats both through CoreFoundation.)
        if let ca = a.color, let cb = b.color, ca != cb, String(describing: ca) != String(describing: cb) { return false }
        return true
    }

    // MARK: Tree walks (main-thread stack fix)
    //
    // Both cascades are iterative pre-order walks — an element, then its
    // children in order, exactly the order the recursion had — so the stack
    // they need does not grow with document depth (the recursive incremental
    // walk was 14.4 KB per level in the Release device build, 92 KB in Debug).
    // The parent's style reaches the children by reference (`ParentStyle`), and
    // the per-element work, which materialises `ResolvedStyle`s (2.7 KB each),
    // is in `@inline(never)` steps: no frame of the loop holds one.

    /// Whether every `@container` query of `rule` holds for `node` (`Style/CSSContainerQueries.swift`).
    func containerQueriesMatch(_ rule: CSSRule, node: HNode) -> Bool {
        if !containerQueries.measured { containerSink?.noteFallback() }
        for q in rule.mediaQueries {
            guard let c = q.container else { continue }
            if !containerQueries.matches(q, condition: c, node: node, viewport: viewport) { return false }
        }
        return true
    }

    /// The style an element hands its children, shared by all of them.
    nonisolated private final class ParentStyle {
        let style: ResolvedStyle
        let rootFontSize: CGFloat
        /// Incremental walk: the children must be recomputed (what they inherit moved).
        let forceChildren: Bool
        /// The render-tree depth of the element whose style this is (WebKit's
        /// composed-tree depth: `<html>` = 1, the document = 0) — its element
        /// children are at `depth + 1` (`applyRenderTreeDepthCap`).
        let depth: Int
        init(_ style: ResolvedStyle, rootFontSize: CGFloat, forceChildren: Bool, depth: Int) {
            self.style = style
            self.rootFontSize = rootFontSize
            self.forceChildren = forceChildren
            self.depth = depth
        }
    }

    private struct TreeWalkItem {
        let node: HNode
        let parent: ParentStyle
    }

    private static func pushChildren(_ children: [HNode], parent: ParentStyle, onto stack: inout [TreeWalkItem]) {
        var i = children.count
        while i > 0 {
            i -= 1
            stack.append(TreeWalkItem(node: children[i], parent: parent))
        }
    }

    // MARK: Nesting-depth render cap
    //
    // WebKit gives no renderer to an element deeper than
    // `Settings::defaultMaximumRenderTreeDepth` (512): `Style::TreeResolver::
    // resolveComposedTree` checks the composed-tree iterator's depth (`<html>` = 1)
    // before resolving an element and, past the limit, resets the subtree's style
    // and skips it (`resetStyleForNonRenderedDescendants`). Such an element has no
    // box: `getBoundingClientRect()` is all zeros, `getClientRects()` is empty,
    // `offsetParent` is null, and `getComputedStyle` resolves it on demand
    // (`display: block`, `width`/`height: auto`). Measured on the ladder's
    // reference (iOS 26.2 WKWebView): level 512 laid out — also a *second* child
    // at 512, i.e. the reference predates WebKit's 2026-05 "first child only at
    // the limit" refinement (312751@main) — level 513 and below not.
    // (WebKit's separate nested-IFC limit `maximumNestedInlineFormattingContextCount`
    // defaults to the same 512 outside Mail, so it never trips first.)
    //
    // Applied here, where every style is born, so layout, generated content,
    // the stacking resolver, hit testing, CSSOM geometry, the view tree and the
    // comparison instrument all see one answer: `display` is `.none`,
    // `depthCappedDisplay` keeps what `getComputedStyle` reports. It also bounds
    // the UIKit view tree (attaching views recurses ~1 KB per view level on the
    // main thread: > ~1 000 nested views overflow the iPhone's 1 MB stack).

    /// WebKit `Settings::defaultMaximumRenderTreeDepth`.
    static let maximumRenderTreeDepth = 512

    /// WebKit's composed-tree depth of `node`: the elements among it and its
    /// ancestors (`<html>` = 1; a document or fragment adds nothing; nil = 0).
    static func renderTreeDepth(of node: HNode?) -> Int {
        var depth = 0
        var cur = node
        while let n = cur {
            if n.nodeType == .element { depth += 1 }
            cur = n.parent
        }
        return depth
    }

    /// Whether `applyRenderTreeDepthCap` takes `node`'s box away.
    @inline(never)
    static func rendersNoBoxBelowDepthCap(_ style: ResolvedStyle, node: HNode, depth: Int) -> Bool {
        depth > maximumRenderTreeDepth && node.nodeType == .element && style.display != .none
    }

    /// No box below `maximumRenderTreeDepth` (see the MARK above). Out of line:
    /// the steps that call it are the cascade's per-element frames.
    @inline(never)
    static func applyRenderTreeDepthCap(to style: inout ResolvedStyle, node: HNode, depth: Int) {
        guard rendersNoBoxBelowDepthCap(style, node: node, depth: depth) else { return }
        style.depthCappedDisplay = style.computedDisplayCSS
        style.display = .none
        style.computedDisplay = nil
    }

    /// Documents whose cap trip was logged (`[Render] nesting depth cap`, once each).
    private static let depthCapReportedDocuments = Mutex<Set<UUID>>([])

    @inline(never)
    static func reportRenderTreeDepthCap(_ node: HNode, depth: Int, document: HNode) {
        let first = depthCapReportedDocuments.withLock { $0.insert(document.id).inserted }
        guard first else { return }
        let tag = node.tagName ?? "element"
        let id = node.attributeValue("id").map { "#" + $0 } ?? ""
        RenderPerfLog.sentinel("[Render] nesting depth cap: \(tag)\(id) at depth \(depth) > \(maximumRenderTreeDepth) "
            + "(WebKit maximumRenderTreeDepth) — no box for it or its subtree")
    }

    /// One element's cascade as a read batch over its tree (Just tree: its tree reads share one hold of the tree's
    /// lock; `HYDRADOM_JUSTTREE_STYLE_BATCH_LEGACY=1` = every read locks). DOMNode: a plain call (inlined).
    @inline(__always)
    private static func styleReadBatch(_ node: HNode, _ body: () -> Void) {
        if styleBatchLegacy { body(); return }
        node.withReadBatch(body)
    }
    nonisolated static let styleBatchLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_STYLE_BATCH_LEGACY"] == "1"
        if on { print("[JustTree] cascade read batches off (HYDRADOM_JUSTTREE_STYLE_BATCH_LEGACY=1)") }
        return on
    }()

    /// The full cascade of `root`'s tree (`resolveAll`).
    private func resolveTree(
        root: HNode,
        styleMap: inout [UUID: ResolvedStyle],
        inlineStyleCache: inout [String: [CSSDeclaration]],
        phaseFilter: CSSPropertyPhase?
    ) {
        var stack = [TreeWalkItem(node: root, parent: ParentStyle(ResolvedStyle(), rootFontSize: Self.defaultFontSize,
                                                                    forceChildren: false,
                                                                    depth: Self.renderTreeDepth(of: root.parent)))]
        var capReported = false
        while let item = stack.popLast() {
            // One read batch per element: its tree reads share one hold of the tree's lock (Just tree; a plain
            // call on DOMNode).
            Self.styleReadBatch(item.node) {
                if !capReported, item.parent.depth >= Self.maximumRenderTreeDepth, item.node.nodeType == .element {
                    capReported = true
                    Self.reportRenderTreeDepthCap(item.node, depth: item.parent.depth + 1, document: root)
                }
                let children = item.node.flatTreeChildren   // shadow DOM: the flat tree (CSS Scoping 1 §2.1)
                let own = resolveStep(item.node, parent: item.parent, hasChildren: !children.isEmpty,
                                      styleMap: &styleMap, inlineStyleCache: &inlineStyleCache, phaseFilter: phaseFilter)
                if !skipSubtreeRoots.isEmpty, skipSubtreeRoots.contains(item.node.id) {
                    styleMap[item.node.id]?.display = CSSDisplay.none   // first-paint prefix: styled after the first paint
                    return
                }
                guard let own else { return }
                Self.pushChildren(children, parent: own, onto: &stack)
            }
        }
    }

    /// One element of `resolveTree`: its style, and the `ParentStyle` its
    /// children get (nil: no children, or not an element).
    @inline(never)
    private func resolveStep(
        _ node: HNode,
        parent: ParentStyle,
        hasChildren: Bool,
        styleMap: inout [UUID: ResolvedStyle],
        inlineStyleCache: inout [String: [CSSDeclaration]],
        phaseFilter: CSSPropertyPhase?
    ) -> ParentStyle? {
        guard node.nodeType == .element || node.nodeType == .document || node.nodeType == .documentFragment else { return nil }
        var style = computeResolvedStyle(
            for: node,
            parentStyle: parent.style,
            rootFontSize: parent.rootFontSize,
            inlineStyleCache: &inlineStyleCache,
            phaseFilter: phaseFilter
        )
        Self.applyBlockification(to: &style, node: node, parentStyle: parent.style, styleMap: styleMap)
        if style.containerType != 0 { containerSink?.note(node) }
        let depth = parent.depth + (node.nodeType == .element ? 1 : 0)
        // The children inherit from (and are blockified against) the element's
        // real style, as WebKit's on-demand resolution of a capped element does.
        let own = hasChildren
            ? ParentStyle(style, rootFontSize: Self.rootFontSize(for: node, style: style, inherited: parent.rootFontSize),
                          forceChildren: false, depth: depth)
            : nil
        Self.applyRenderTreeDepthCap(to: &style, node: node, depth: depth)

        // Style perf fix: the pseudo boxes first, so the store is the style's last use (a move, not a 2.7 KB copy).
        // They never read it.
        Self.registerPseudoStyles(for: node, style: style, styleMap: &styleMap)
        style.intern()   // watch pipeline fix: equal styles share one block (`ResolvedStyleStorage.swift`)
        styleMap[node.id] = style
        return own
    }

    /// The incremental cascade: recomputes affected elements and the ones
    /// whose inherited values moved, and walks only toward affected elements.
    private func resolveIncrementalTree(
        root: HNode,
        affectedNodeIDs: Set<UUID>,
        ancestorsOfAffected: Set<UUID>,
        styleMap: inout [UUID: ResolvedStyle],
        inlineStyleCache: inout [String: [CSSDeclaration]],
        edit: IncrementalStyleEdit?
    ) {
        var stack = [TreeWalkItem(node: root, parent: ParentStyle(ResolvedStyle(), rootFontSize: Self.defaultFontSize,
                                                                    forceChildren: false,
                                                                    depth: Self.renderTreeDepth(of: root.parent)))]
        var capReported = false
        while let item = stack.popLast() {
            if !capReported, item.parent.depth >= Self.maximumRenderTreeDepth, item.node.nodeType == .element {
                capReported = true
                Self.reportRenderTreeDepthCap(item.node, depth: item.parent.depth + 1, document: root)
            }
            Self.styleReadBatch(item.node) {   // one read batch per element (Just tree; a plain call on DOMNode)
                guard let own = resolveIncrementalStep(item.node, parent: item.parent, affectedNodeIDs: affectedNodeIDs,
                                                       ancestorsOfAffected: ancestorsOfAffected, styleMap: &styleMap,
                                                       inlineStyleCache: &inlineStyleCache, edit: edit) else { return }
                Self.pushChildren(item.node.flatTreeChildren, parent: own, onto: &stack)   // shadow DOM: flat tree
            }
        }
    }

    /// One element of `resolveIncrementalTree`; nil skips its subtree.
    @inline(never)
    private func resolveIncrementalStep(
        _ node: HNode,
        parent: ParentStyle,
        affectedNodeIDs: Set<UUID>,
        ancestorsOfAffected: Set<UUID>,
        styleMap: inout [UUID: ResolvedStyle],
        inlineStyleCache: inout [String: [CSSDeclaration]],
        edit: IncrementalStyleEdit?
    ) -> ParentStyle? {
        guard node.nodeType == .element || node.nodeType == .document || node.nodeType == .documentFragment else { return nil }

        let isAffected = affectedNodeIDs.contains(node.id)
        let needsRecompute = parent.forceChildren || isAffected || styleMap.index(forKey: node.id) == nil

        // Fast path: if this node doesn't need recomputation AND it's not an
        // ancestor of any affected node, skip the entire subtree. No child
        // will need recomputation either.
        if !needsRecompute && !ancestorsOfAffected.contains(node.id) {
            return nil
        }

        let depth = parent.depth + (node.nodeType == .element ? 1 : 0)
        // A `details` whose `open` flipped restyles its children
        // (content slot, summary marker — `UAStyleSheet.swift`).
        let detailsFlip = isAffected && node.tagName == "details"
        guard needsRecompute else {
            return Self.keptParentStyle(node, parent: parent, styleMap: styleMap, forceChildren: detailsFlip, depth: depth)
        }
        // Recomputing a node only forces its children when the values the
        // children actually *inherit* moved. Forcing on `needsRecompute` alone
        // meant one affected ancestor re-resolved every descendant, which is how
        // a single class flip cost a whole-document restyle.
        var computed = computeResolvedStyle(
            for: node,
            parentStyle: parent.style,
            rootFontSize: parent.rootFontSize,
            inlineStyleCache: &inlineStyleCache
        )
        Self.applyBlockification(to: &computed, node: node, parentStyle: parent.style, styleMap: styleMap)
        if computed.containerType != 0 { containerSink?.note(node) }
        let capped = Self.rendersNoBoxBelowDepthCap(computed, node: node, depth: depth)
        let own: ParentStyle
        // Style perf fix: the previous entry is moved out (`removeValue`) instead of copied — it is overwritten below
        // anyway.
        if let previous = Self.copyStylesLegacy ? styleMap[node.id] : styleMap.removeValue(forKey: node.id) {
            // Style perf fix (shared custom-property maps): an unchanged map takes
            // the previous one's storage, so this element's children — and the
            // comparison below — hit `==`'s same-storage fast path.
            if !Self.sharedCustomPropertiesLegacy { Self.adoptCustomPropertyStorage(from: previous, into: &computed) }
            // A subtree moved across the depth cap: its children cross it too.
            let inheritedChanged = !Self.inheritedValuesMatch(previous, computed)
                || (previous.depthCappedDisplay != nil) != capped
                || Self.hiddenSubtreeFlipNeedsChildren(previous, computed)
            // The children inherit from (and are blockified against) the real style.
            own = Self.childParentStyle(computed, node: node, parent: parent,
                                        forceChildren: inheritedChanged || detailsFlip
                                            || (!forceSubtreeRoots.isEmpty && forceSubtreeRoots.contains(node.id)),
                                        depth: depth)
            if capped { Self.applyRenderTreeDepthCap(to: &computed, node: node, depth: depth) }
            edit?.noteRestyle(node, old: previous, new: computed)
        } else {
            own = Self.childParentStyle(computed, node: node, parent: parent, forceChildren: true, depth: depth)
            if capped { Self.applyRenderTreeDepthCap(to: &computed, node: node, depth: depth) }
            edit?.noteNew(node, new: computed)
        }
        Self.registerPseudoStyles(for: node, style: computed, styleMap: &styleMap, edit: edit)
        computed.intern()   // watch pipeline fix: equal styles share one block (`ResolvedStyleStorage.swift`)
        styleMap[node.id] = computed
        return own
    }

    /// `HYDRADOM_ANIM_HIDDEN_SUBTREE_LEGACY=1`: `ResolvedStyle.inDisplayNoneSubtree` is never
    /// set, so animations under a `display: none` ancestor run and fire events (A/B).
    nonisolated(unsafe) static var hiddenSubtreeAnimationsLegacy = ProcessInfo.processInfo.environment["HYDRADOM_ANIM_HIDDEN_SUBTREE_LEGACY"] == "1"

    /// Search results page perf fix: the children's `inDisplayNoneSubtree` moves with this element's "no box below
    /// here". A reveal always restyles them (their animations start, WebKit resolves the subtree then too); a hide only
    /// when some animation may be running (stale `false` below a hidden box changes nothing else).
    @inline(__always)
    static func hiddenSubtreeFlipNeedsChildren(_ old: ResolvedStyle, _ new: ResolvedStyle) -> Bool {
        guard !hiddenSubtreeAnimationsLegacy else { return false }
        let wasHidden = old.display == .none || old.inDisplayNoneSubtree
        let isHidden = new.display == .none || new.inDisplayNoneSubtree
        guard wasHidden != isHidden else { return false }
        return !isHidden || CSSAnimationTimeline.shared.hasAnyRecords
    }

    /// `HYDRADOM_STYLE_COPY_LEGACY=1`: the incremental step copies the previous entry
    /// out of the map instead of moving it (A/B).
    nonisolated(unsafe) static var copyStylesLegacy = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_COPY_LEGACY"] == "1"

    /// `HYDRADOM_STYLE_CUSTOM_PROPS_LEGACY=1`: custom-property maps are rebuilt per
    /// element and compared entry by entry, as before (A/B).
    nonisolated(unsafe) static var sharedCustomPropertiesLegacy = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_CUSTOM_PROPS_LEGACY"] == "1"

    /// `style` keeps `previous`'s custom-property dictionary (same storage) when
    /// the two are equal. Out of line: the step's frame holds one `ResolvedStyle`.
    @inline(never)
    private static func adoptCustomPropertyStorage(from previous: ResolvedStyle, into style: inout ResolvedStyle) {
        if style.customProperties == previous.customProperties { style.customProperties = previous.customProperties }
    }

    /// `resolveIncrementalStep` for an element it keeps: its stored style goes to
    /// the children. Out of line, so the step's frame holds one `ResolvedStyle`.
    @inline(never)
    private static func keptParentStyle(_ node: HNode, parent: ParentStyle, styleMap: [UUID: ResolvedStyle],
                                        forceChildren: Bool, depth: Int) -> ParentStyle {
        childParentStyle(styleMap[node.id] ?? parent.style, node: node, parent: parent,
                         forceChildren: forceChildren, depth: depth)
    }

    /// The `ParentStyle` `node`'s children get (out of line: it copies the style).
    @inline(never)
    private static func childParentStyle(_ style: ResolvedStyle, node: HNode, parent: ParentStyle,
                                         forceChildren: Bool, depth: Int) -> ParentStyle {
        ParentStyle(style, rootFontSize: rootFontSize(for: node, style: style, inherited: parent.rootFontSize),
                    forceChildren: forceChildren, depth: depth)
    }

    /// CSS Display §2.7 — **blockification**, written back into the computed
    /// style so `getComputedStyle().display` reports the *used* outer display the
    /// way every browser does.
    ///
    /// The root element, a float, an absolutely-positioned box and a flex/grid
    /// item are all blockified. Only the reported value moves: `display` itself
    /// stays the specified layout value, because the layout engine already
    /// blockifies where it matters (`CSSGridLayout.blockifyItem`) and an
    /// `inline-block` replaced element that became `.block` here would start
    /// stretching instead of shrink-to-fitting.
    ///
    /// This is a product site's `a.tile-link` (`position: absolute` on all nine hero tiles — **not** a cascade bug:
    /// `homepage.built.css` has exactly one `.tile-link` rule and it does not mention `display`), its
    /// `span.visuallyhidden` and `span.nav`.
    static func applyBlockification(to style: inout ResolvedStyle, node: HNode, parentStyle: ResolvedStyle,
                                    styleMap: [UUID: ResolvedStyle]? = nil) {
        // Display 3 App. B: on a replaced element or form control `display: contents` computes to `none` (WebKit:
        // `img#d16i` reports `none`).
        if style.display == .contents, let tag = node.tagName, Self.contentsComputesToNoneTags.contains(tag) {
            style.display = .none
            style.computedDisplay = nil
        }
        // `none` has no box and `contents` has no box of its own: neither is
        // blockified (CSS Display §2.7 operates on the *outer* display type).
        guard style.display != .none, style.display != .contents else { return }

        // §2.5: the children of a `display: contents` element are laid out as children of its box parent, so a
        // flex/grid *box* parent above a `contents` chain blockifies them too.
        var boxParentDisplay = parentStyle.display
        if boxParentDisplay == .contents, let styleMap {
            var ancestor = node.parent?.parent
            var hops = 0
            while let a = ancestor, hops < 64 {
                guard let d = styleMap[a.id]?.display else { break }
                boxParentDisplay = d
                if d != .contents { break }
                ancestor = a.parent
                hops += 1
            }
        }
        let parentIsFlexOrGrid: Bool
        switch boxParentDisplay {
        case .flex, .inlineFlex, .grid, .inlineGrid: parentIsFlexOrGrid = true
        default: parentIsFlexOrGrid = false
        }
        let blockifies = node.tagName == "html"
            || style.cssFloat != .none
            || style.position == .absolute
            || style.position == .fixed
            || parentIsFlexOrGrid
        guard blockifies else { return }
        // Flexbox 1 §3 / Grid 2 §6: `float` does not apply to a flex or grid item, and WebKit computes it to `none`.
        if parentIsFlexOrGrid, style.position != .absolute, style.position != .fixed {
            style.cssFloat = .none
        }

        // A *floated* inline box is an atomic box: the engine has no float
        // algorithm, so a `float: left` `<span style="width:24px; height:10px">`
        // got no box at all (0x7 against WebKit's 24x10, case 397). Laying it out
        // as an atomic inline is strictly closer than laying it out as text, and
        // it cannot disturb anything that does not float an inline element.
        if style.cssFloat != .none, style.display == .inline {
            style.display = .inlineBlock
        }

        switch style.display {
        case .inline, .inlineBlock: style.computedDisplay = "block"
        case .inlineFlex: style.computedDisplay = "flex"
        case .inlineGrid: style.computedDisplay = "grid"
        case .inlineTable: style.computedDisplay = "table"
        // A layout-internal box (`table-cell`, `table-row`, …) that is floated or
        // out of flow is blockified to `block` too.
        case .tableRow, .tableRowGroup, .tableCell, .tableCaption,
             .tableColumn, .tableColumnGroup:
            style.computedDisplay = "block"
        default:
            // `block`, `flex`, `grid`, `table`, `list-item` are already block-level and `-webkit-box` is block-level
            // too, so its preserved keyword survives. But a UA keyword that *reports* an inline-level value over a
            // block layout box — `<img>`/`<video>`/`<canvas>`, which we lay out as `inline-block`/`block` and report as
            // `inline` — must still be blockified: a product site's `video#upgrade` is a flex item, so WebKit says
            // `block` where we still said `inline`.
            //
            // The HTML table parts are laid out as `.block` boxes and only *report* their table-internal keyword
            // (`UAStyleSheet` `td { computedDisplay = "table-cell" }`), so they reach this branch too. Display 3 §2.7:
            // a blockified layout-internal box becomes `block` (its inner display turns into `flow`) — WebKit's
            // `equivalentBlockDisplay` maps every `table-*` value but `inline-table` to `block`. A `<td>` flex item
            // reports `block`, like an author `display: table-cell` item.
            switch style.computedDisplay {
            case "inline", "inline-block": style.computedDisplay = "block"
            case "inline-flex": style.computedDisplay = "flex"
            case "inline-grid": style.computedDisplay = "grid"
            case "inline-table": style.computedDisplay = "table"
            case "table-cell", "table-row", "table-row-group", "table-header-group", "table-footer-group",
                 "table-column", "table-column-group", "table-caption":
                style.computedDisplay = "block"
            default: break
            }
        }
    }

    /// Display 3 Appendix B: elements on which `display: contents` behaves as (and computes to) `display: none`
    static let contentsComputesToNoneTags: Set<String> = [
        "br", "wbr", "meter", "progress", "canvas", "embed", "object", "audio",
        "iframe", "img", "video", "frame", "frameset", "input", "textarea", "select"
    ]

    /// Appends the rules of `runs` (each sorted by `sourceOrder`) in cascade
    /// order, each rule once (perf fix: persistent resolver / rule index).
    private static func mergeCandidateRuns(_ runs: [[CSSRule]], into out: inout [CSSRule]) {
        if runs.count == 1 { out.append(contentsOf: runs[0]); return }
        guard !runs.isEmpty else { return }
        var next = [Int](repeating: 0, count: runs.count)
        var last = Int.min
        while true {
            var best = -1
            var bestOrder = Int.max
            for r in 0..<runs.count where next[r] < runs[r].count {
                let order = runs[r][next[r]].sourceOrder
                if order < bestOrder { bestOrder = order; best = r }
            }
            guard best >= 0 else { break }
            if bestOrder != last { out.append(runs[best][next[best]]); last = bestOrder }
            next[best] += 1
        }
    }

    private func computeResolvedStyle(
        for node: HNode,
        parentStyle: ResolvedStyle,
        rootFontSize: CGFloat = StyleResolver.defaultFontSize,
        inlineStyleCache: inout [String: [CSSDeclaration]],
        phaseFilter: CSSPropertyPhase? = nil
    ) -> ResolvedStyle {
        var style = ResolvedStyle()
        style.customProperties = parentStyle.customProperties

        if let tag = node.tagName {
            applyUserAgentDefaults(tag: tag, to: &style, node: node)
            HydraTopLayer.applyUADefaults(node, tag: tag, to: &style)   // [popover], dialog:modal (HydraTopLayer.swift)
        }

        // `input[type=hidden] { display: none }` (HTML's UA sheet). It is a UA rule, so it sits here with `[hidden]`
        // rather than in layout: an author `display` still wins. a product site's nav search form carries four of them
        // and each was laid out as a 2x16 inline-block.
        if node.tagName == "input",
           (node.attributeValue("type") ?? "").trimmingCharacters(in: .whitespaces).lowercased() == "hidden" {
            style.display = .none
        }

        // `[hidden]:not([hidden="until-found"]) { display: none }` is a *UA* rule
        // (HTML §15.3.1), so any author `display` overrides it — which is why
        // this lives here and not as a hard attribute check in layout and paint.
        if let raw = node.attributeValue("hidden") {
            if raw.trimmingCharacters(in: .whitespaces).lowercased() != "until-found" {
                style.display = .none
            } else {
                // HTML §15.3.1 `[hidden=until-found i] { content-visibility: hidden }`.
                style.contentVisibility = 1
            }
        }

        // HTML presentational attributes (lowest cascade priority — overridden by CSS).
        // Maps HTML element attributes to their CSS equivalents.
        applyPresentationalAttributes(node: node, to: &style, parentStyle: parentStyle)

        // Cascade 4 §7.3: `revert` rolls the cascaded value back to the value the
        // element would have had if the author origin declared nothing — i.e. the
        // state right here, after the UA sheet and presentational hints and before
        // a single author declaration has been applied. A property the UA sheet
        // does not set is left `nil`, so the inheritance pass below still fills it
        // in from the parent, which is exactly what `revert` means for an
        // inherited property.
        // (The `revert` origin snapshot is taken below, once the declarations
        // are known — nothing writes `style` in between.)

        // Multi-level index lookup (`StyleRuleIndex`): every rule sits in one
        // bucket keyed by its subject compound (id > class > tag > universal),
        // so only rules that can match this node are tested. The buckets are
        // merged in cascade order (each is sorted by `sourceOrder`), and a rule
        // filed under two of the node's classes (`.a, .b`) is taken once.
        let tag = node.lowercasedTagName ?? ""
        let nodeClasses = node.classList
        let nodeID = node.idAttribute

        var candidateRules: [CSSRule] = []
        if StyleRuleIndexKey.legacyPriority {
            if let tagRules = rulesByTag[node.tagName ?? ""] { candidateRules.append(contentsOf: tagRules) }
            for cls in nodeClasses { if let classRules = rulesByClass[cls] { candidateRules.append(contentsOf: classRules) } }
            if let id = nodeID, let idRules = rulesByID[id] { candidateRules.append(contentsOf: idRules) }
            candidateRules.append(contentsOf: universalRules)
        }
        if !StyleRuleIndexKey.legacyPriority {
            var runs: [[CSSRule]] = []
            runs.reserveCapacity(3 + nodeClasses.count)
            var estimatedCount = 0
            if let id = nodeID, let idRules = rulesByID[id] { runs.append(idRules); estimatedCount += idRules.count }
            for cls in nodeClasses {
                if let classRules = rulesByClass[cls] { runs.append(classRules); estimatedCount += classRules.count }
            }
            if let tagRules = rulesByTag[tag] { runs.append(tagRules); estimatedCount += tagRules.count }
            if !universalRules.isEmpty { runs.append(universalRules); estimatedCount += universalRules.count }
            candidateRules.reserveCapacity(estimatedCount)
            Self.mergeCandidateRuns(runs, into: &candidateRules)
        }
        if PerfTrace.enabled { PerfTrace.count("style.candidatesPerElement", ms: Double(candidateRules.count)) }
        // Shadow DOM scoping (`Style/ShadowStyleScoping.swift`): a shadow-tree element matches its tree's rules only.
        let shadowScoped = HNode.anyShadowRoots ? shadowScopedRules(for: node) : nil
        if let tree = shadowScoped?.treeCandidates { candidateRules = tree }

        // Collect matching declarations, partitioned into normal vs !important
        // in a single pass to avoid multiple filter/map iterations.
        // Tuple: (specificity, sourceOrder, declaration) — sourceOrder is the
        // tiebreaker when specificities are equal (later source order wins per CSS cascade).
        var normalDeclarations: [(CSSSpecificity, Int, CSSDeclaration)] = []
        var importantDeclarations: [(CSSSpecificity, Int, CSSDeclaration)] = []

        for rule in candidateRules {
            for selector in rule.selectorList.selectors {
                // Skip pseudo-element selectors during normal element matching
                guard selector.pseudoElement == nil else { continue }
                guard CSSSelectorMatcher.matches(selector, node: node, context: shadowScoped?.treeContext ?? .none) else { continue }
                if rule.hasContainerQueries, !containerQueriesMatch(rule, node: node) { break }
                let specificity = CSSSpecificity.calculate(for: selector)
                for decl in rule.declarations {
                    if decl.isImportant {
                        importantDeclarations.append((specificity, rule.sourceOrder, decl))
                    } else {
                        normalDeclarations.append((specificity, rule.sourceOrder, decl))
                    }
                }
            }
        }

        // Sort by specificity, using source order as tiebreaker for equal specificity.
        normalDeclarations.sort { ($0.0, $0.1) < ($1.0, $1.1) }
        importantDeclarations.sort { ($0.0, $0.1) < ($1.0, $1.1) }
        shadowScoped?.mergeInner(normal: &normalDeclarations, important: &importantDeclarations)   // `:host` / `::slotted`

        // CSS Cascade order (lowest to highest priority):
        // 1. Normal stylesheet declarations (sorted by specificity)
        // 2. Normal inline declarations
        // 3. !important stylesheet declarations (sorted by specificity)
        // 4. !important inline declarations
        var orderedDeclarations: [CSSDeclaration] = []
        orderedDeclarations.reserveCapacity(normalDeclarations.count + importantDeclarations.count + 8)
        // SVG 2 §6.6: the outermost svg's `width`/`height` presentation attributes —
        // author level, specificity 0, so first (`svgRootPresentationDeclarations`).
        if node.tagName == "svg" {
            orderedDeclarations.append(contentsOf: Self.svgRootPresentationDeclarations(node))
        }
        for (_, _, decl) in normalDeclarations { orderedDeclarations.append(decl) }

        var inlineDecls: [CSSDeclaration] = []
        var inlineNormal: [CSSDeclaration] = []
        var inlineImportant: [CSSDeclaration] = []
        if let inlineStyleStr = node.inlineStyle {
            if let cached = inlineStyleCache[inlineStyleStr] {
                inlineDecls = cached
            } else {
                inlineDecls = InlineStyleParser.parse(inlineStyleStr)
                inlineStyleCache[inlineStyleStr] = inlineDecls
            }
            for decl in inlineDecls {
                if decl.isImportant {
                    inlineImportant.append(decl)
                } else {
                    inlineNormal.append(decl)
                }
            }
            orderedDeclarations.append(contentsOf: inlineNormal)
        }

        for (_, _, decl) in importantDeclarations { orderedDeclarations.append(decl) }
        orderedDeclarations.append(contentsOf: inlineImportant)

        // Style perf fix: the `revert` origin — the state after the UA sheet and presentational hints — is a 2.7 KB
        // copy, taken only when something can read it (`needsRevertOrigin`).
        var revertOrigin: ResolvedStyle? = Self.needsRevertOrigin(node, orderedDeclarations) ? style : nil

        style.customProperties = computeCustomProperties(
            orderedDeclarations, inherited: parentStyle.customProperties)

        // Pass 1: font-size (and the `font` shorthand, which carries it). `em` and `%`
        // on font-size are relative to the *parent's* computed font-size, so the parser
        // gets the parent's size as its em base. Runs regardless of the phase filter
        // because every em-based layout length below depends on it.
        //
        // `font-family` / `font-weight` / `font-style` ride along in cascade
        // order: they pick the element's first available font, whose `0` advance
        // and x-height every `ch` / `ex` below resolves against (Values 4
        // §6.1.1), and the `font` shorthand resets them — a `font-weight`
        // replayed in pass 2 after the shorthand would undo that reset.
        let parentFontSize = parentStyle.fontSize ?? Self.defaultFontSize
        var fontSizeParser = valueParser
        fontSizeParser.emBase = parentFontSize
        fontSizeParser.rootFontSize = rootFontSize
        if declarationsUseFontRelativeUnits(orderedDeclarations, customProperties: style.customProperties,
                                            where: { $0 == "font-size" || $0 == "font" }) {
            // `font-size: 2ch` measures the *parent's* font.
            Self.lendFontRelativeUnits(of: parentStyle, fallback: parentStyle, size: parentFontSize, to: &fontSizeParser)
        }
        for decl in orderedDeclarations where Self.isFontPassDeclaration(decl) {
            if let keyword = Self.allKeyword(decl) {   // `all` in cascade order
                Self.applyAllToFontProperties(keyword, to: &style, parentStyle: parentStyle, revertOrigin: revertOrigin)
                continue
            }
            guard decl.property != "all" else { continue }
            applyDeclaration(decl, to: &style, parentStyle: parentStyle, phaseFilter: nil, parser: fontSizeParser, revertOrigin: revertOrigin)
        }
        // The element's own computed font-size. An explicit declaration wins;
        // otherwise a UA *relative* size (`<h1>` = 2em, `<small>` = smaller, the
        // monospace 13/16 quirk) resolves against the parent; otherwise inherit.
        // WebKit's fixed-font default (13 px for a generic `monospace` family)
        // applies until an **author** size is in force on the element or an
        // ancestor. The UA sheet's own `html { font-size: 16px }` must not count
        // as one, or `fontSizeIsAbsolute` is true from the root down and the
        // quirk can never fire — which is why `<pre>`/`<code>` measured 16 px.
        let hasAuthorFontSize = orderedDeclarations.contains {
            CSSValueTraits.legacy ? ($0.property == "font-size" || $0.property == "font") : $0.kind.contains(.fontSizing)
        }
        // WebKit's model of the fixed-font quirk. An absolute-size keyword takes its size from the row of the keyword
        // table the element's own family selects (13 px `medium` when the family is exactly the generic `monospace`),
        // is inherited as a keyword, and never makes the size "absolute"; a relative size (em/%/`smaller`) keeps the
        // parent's absoluteness, a length makes it absolute. Then `BuilderState::updateFontForGenericFamilyChange`:
        // while the size is not absolute and the element's "exactly monospace" state differs from its parent's, a
        // keyword size is re-read from the other row and any other size is scaled by 13/16 (16/13 going back). The
        // root's initial size is the keyword `medium`. (Replaces the UA-only `monospaceSizeQuirk`.)
        let ownFixed = Self.isGenericMonospaceOnly(style.fontFamily ?? parentStyle.fontFamily)
        let parentFixed = Self.isGenericMonospaceOnly(parentStyle.fontFamily)
        let parentKeyword: Int8 = parentStyle.fontSize == nil ? 4 : max(0, parentStyle.fontSizeKeyword)
        var ownFontSize: CGFloat
        if let specified = style.fontSize {
            ownFontSize = specified
            style.fontSizeScale = nil
            if style.fontSizeKeyword > 0 {
                ownFontSize = Self.fontSizeForKeyword(Int(style.fontSizeKeyword) - 1, fixedDefault: ownFixed)
                style.fontSizeIsAbsolute = false
            } else if style.fontSizeKeyword < 0 {
                style.fontSizeKeyword = 0
                style.fontSizeIsAbsolute = parentStyle.fontSizeIsAbsolute
            } else {
                style.fontSizeIsAbsolute = style.fontSizeIsAbsolute
                    || hasAuthorFontSize || parentStyle.fontSizeIsAbsolute
            }
        } else {
            style.fontSizeIsAbsolute = parentStyle.fontSizeIsAbsolute
            if let scale = style.fontSizeScale {
                ownFontSize = parentFontSize * scale
                style.fontSizeKeyword = 0
            } else {
                ownFontSize = parentFontSize
                style.fontSizeKeyword = parentKeyword
            }
        }
        if !style.fontSizeIsAbsolute && ownFixed != parentFixed {
            if style.fontSizeKeyword > 0 {
                ownFontSize = Self.fontSizeForKeyword(Int(style.fontSizeKeyword) - 1, fixedDefault: ownFixed)
            } else {
                ownFontSize = ownFixed ? ownFontSize * Self.uaFixedFontScale : ownFontSize / Self.uaFixedFontScale
            }
        }
        style.fontSize = ownFontSize

        // The UA sheet's `em` lengths (`p`/`ul`/`h1`…`{ margin-block: <n>em }`,
        // `pre { margin: 1em 0 }` of the 13 px fixed font) are ems of the
        // element's **own** font, known only now. Author margins land in pass 2,
        // after this, and still win; the `revert` origin gets the same values.
        Self.resolveUAEmLengths(for: node, ownFontSize: ownFontSize, style: &style)
        if revertOrigin != nil { Self.resolveUAEmLengths(for: node, ownFontSize: ownFontSize, style: &revertOrigin!) }
        HydraTopLayer.resolveUAEmLengths(node, ownFontSize: ownFontSize, style: &style)
        if revertOrigin != nil { HydraTopLayer.resolveUAEmLengths(node, ownFontSize: ownFontSize, style: &revertOrigin!) }

        // Pass 2: everything else, with `em`/`ex`/`ch` relative to this element's font-size.
        var parser = valueParser
        parser.emBase = ownFontSize
        parser.rootFontSize = rootFontSize
        if !containerQueries.entries.isEmpty, orderedDeclarations.contains(where: { $0.value.contains("cq") }) {
            let size = containerQueries.unitSize(for: node)
            parser.containerWidth = size.width
            parser.containerHeight = size.height
        }
        if declarationsUseFontRelativeUnits(orderedDeclarations, customProperties: style.customProperties,
                                            where: { !Self.isFontSelectionProperty($0) }) {
            Self.lendFontRelativeUnits(of: style, fallback: parentStyle, size: ownFontSize, to: &parser)
        }

        // Pass 1b: `line-height`. It depends only on the font-size just computed,
        // and the `lh` unit in pass 2 resolves against it (CSS Values 4 §5.1.2),
        // so it has to be applied before the rest and skipped inside pass 2.
        style.fontSize = ownFontSize
        // Fonts 4 §2.8: the `font` shorthand resets `line-height` to `normal`.
        // Running every `line-height` declaration here would replay the ones the
        // shorthand already cancelled, so only those that *follow* the winning
        // `font` declaration in cascade order get applied
        // (`#c35 { line-height: 40px; font: 10px monospace }` is 11 px tall, not 40).
        let lastFontShorthand = orderedDeclarations.lastIndex {
            (CSSValueTraits.legacy ? $0.property == "font" : $0.kind.contains(.fontShorthand))
                && Self.fontShorthandResetsLineHeight($0.value, parser: fontSizeParser)
        } ?? -1
        for (index, decl) in orderedDeclarations.enumerated()
        where Self.isLineHeightPassDeclaration(decl) && index > lastFontShorthand {
            if let keyword = Self.allKeyword(decl) {
                Self.applyAllToLineHeight(keyword, to: &style, revertOrigin: revertOrigin)
                continue
            }
            guard decl.property != "all" else { continue }
            applyDeclaration(decl, to: &style, parentStyle: parentStyle,
                             phaseFilter: phaseFilter, parser: parser, revertOrigin: revertOrigin)
        }
        // `lh` is the element's own computed line-height — an explicit `normal` does not inherit, and `normal` is the
        // used normal line height of its font; `rlh` the root's.
        let lhOwn = style.lineHeightMultiplier.map { $0 * ownFontSize } ?? style.lineHeight
        let lhInherited = style.lineHeightIsNormal ? nil
            : (parentStyle.lineHeightMultiplier.map { $0 * ownFontSize } ?? parentStyle.lineHeight)
        parser.lineHeightBase = lhOwn ?? lhInherited
            ?? Self.normalLineHeightUnit(of: style, fallback: parentStyle, size: ownFontSize,
                                         needed: orderedDeclarations.contains {
                                             CSSValueTraits.legacy ? Self.usesCapOrLineHeightUnit($0.value) : $0.traits.contains(.capOrLh)
                                         })
        if node.parent == nil || node.parent?.nodeType == .document {
            Self.rootLineHeightForRlh = lhOwn
                ?? Self.normalLineHeightUnit(of: style, fallback: parentStyle, size: ownFontSize, needed: true)
        }
        parser.rootLineHeight = Self.rootLineHeightForRlh
        // (`font` is skipped too: the shorthand already applied family/weight/
        // line-height in pass 1, and re-applying it would size `em` against itself.)
        for decl in orderedDeclarations where Self.isMainPassDeclaration(decl) {
            applyDeclaration(decl, to: &style, parentStyle: parentStyle, phaseFilter: phaseFilter, parser: parser, revertOrigin: revertOrigin)
        }
        if style.fontSize == nil { style.fontSize = ownFontSize }

        inherit(from: parentStyle, to: &style)
        Self.applyLanguageGenericFamilies(node: node, style: &style)

        // Cascade 4 §6.1 animation origin: the values the element's CSS animations hold right now, sampled from
        // `CSSAnimationTimeline`, override every normal declaration above and lose to the `!important` ones. Applied
        // after inheritance so an implicit keyframe sees the inherited base value. (An element whose list just became
        // empty still passes through once, so its records are cancelled.) search results page perf fix: an element
        // under a `display: none` ancestor has no box and runs no animation (WebKit resolves no style there).
        if !Self.hiddenSubtreeAnimationsLegacy {
            style.inDisplayNoneSubtree = parentStyle.display == .none || parentStyle.inDisplayNoneSubtree
            if style.inDisplayNoneSubtree, !style.animations.isEmpty, PerfTrace.enabled {
                PerfTrace.count("anim.hiddenSubtreeSkipped", ms: 0)
            }
        }
        if CSSAnimationTimeline.enabled,
           !style.animations.isEmpty || CSSAnimationTimeline.shared.hasRecords(for: node.id) {
            let custom = style.customProperties
            let animated = CSSAnimationTimeline.shared.animatedDeclarations(
                for: node, style: style, cascaded: orderedDeclarations,
                substitute: { Self.substituteVariables(in: $0, lookup: { custom[$0] }) })
            for decl in animated {
                applyDeclaration(decl, to: &style, parentStyle: parentStyle, phaseFilter: phaseFilter,
                                 parser: parser, revertOrigin: revertOrigin)
            }
            style.animationsSampled = true
        }

        // Resolve ::before and ::after. This runs in *every* phase: a generated box has a size and a position, so the
        // layout-only phase needs it too (a product site's `:before` scrim is `position: fixed; height: var(...)`).
        resolvePseudoElementContent(for: node, candidateRules: candidateRules, style: &style,
                                    rootFontSize: rootFontSize, phaseFilter: phaseFilter)
        // `::backdrop` of a top-layer element (HydraTopLayer.swift paints it).
        if HydraTopLayer.isInTopLayer(node) {
            resolveBackdropStyle(for: node, candidateRules: candidateRules, originStyle: style,
                                 rootFontSize: rootFontSize, phaseFilter: phaseFilter)
        }

        // HTML §15.5.4: the `details` content slot (see `UAStyleSheet.swift`). The `summary` disclosure marker is its
        // `::marker` box now (`list-style: inside disclosure-*`), not a UA `::before`.
        Self.applyDetailsContentSlot(for: node, style: &style)
        Self.applyContentVisibility(style: &style, parentStyle: parentStyle)
        Self.applyLegacyLineClamp(style: &style)
        Self.applyReplacedAtomicInline(for: node, style: &style)
        // WebKit iOS RenderTheme adjustments of an `appearance: auto` control (`UAFormControlTheme.swift`).
        if let revertOrigin { Self.applyControlTheme(for: node, style: &style, uaOrigin: revertOrigin) }

        return style
    }

    /// Resolve pseudo-element styles from `::before`, `::after`, `::placeholder`, and `::marker` rules.
    private func resolvePseudoElementContent(
        for node: HNode,
        candidateRules: [CSSRule],
        style: inout ResolvedStyle,
        rootFontSize: CGFloat = StyleResolver.defaultFontSize,
        phaseFilter: CSSPropertyPhase? = nil
    ) {
        // `content: url(...)` on an ordinary element replaces it with the image (Generated Content 3 §1; WebKit ignores
        // every other `content` on a non-pseudo element). It becomes an atomic inline of the image's natural size — the
        // size a replaced `<img>` gets — its children are hidden (`flowChildren`), and it has no `::before`/`::after`.
        // The reported `display` stays the author's.
        let replacementURL = node.nodeType == .element && !Self.noGeneratedContentTags.contains(node.tagName ?? "")
            ? style.contentReplacementURL : nil
        PseudoElementStore.shared.setReplacedByContent(node.id, replacementURL != nil)
        if let url = replacementURL {
            let natural = CSSContentImage.naturalSize(of: url) ?? .zero
            if style.computedDisplay == nil { style.computedDisplay = ResolvedStyle.displayToCSS(style.display) }
            if style.display == .inline { style.display = .inlineBlock }
            let ratio: CGFloat? = natural.height > 0 ? natural.width / natural.height : nil
            let authorW = style.width != nil || style.widthPercent != nil
            let authorH = style.height != nil || style.heightPercent != nil
            if !authorW && !authorH {
                style.width = natural.width
                style.height = natural.height
            } else if let w = style.width, !authorH {
                style.height = ratio.map { w / $0 } ?? natural.height
            } else if let h = style.height, !authorW {
                style.width = ratio.map { h * $0 } ?? natural.width
            }
            style.beforePseudo = nil
            style.afterPseudo = nil
            style.beforeContent = nil
            style.afterContent = nil
            PseudoElementStore.shared.update(origin: node, before: nil, after: nil)
            return
        }
        // Every declaration of every matching ::before / ::after rule, tagged
        // with (specificity, sourceOrder) so the generated box gets the whole
        // cascade and not just its `content`.
        var beforeDecls: [(CSSSpecificity, Int, CSSDeclaration)] = []
        var afterDecls: [(CSSSpecificity, Int, CSSDeclaration)] = []
        // The cascade winner of `content` for each side: !important, then specificity, then source order — and
        // `none`/`normal` can win too (`#x::before { content: none }` beats `.c::before { content: "xx" }`).
        var beforeContentValue: (ContentCascadeKey, CSSContentValue)?
        var afterContentValue: (ContentCascadeKey, CSSContentValue)?
        // ::placeholder tracks specificity per-property
        var placeholderColor: (CSSSpecificity, Color)?
        var placeholderOpacity: (CSSSpecificity, CGFloat)?
        // ::marker tracks specificity per-property
        var markerColor: (CSSSpecificity, Color)?
        var markerFontSize: (CSSSpecificity, CGFloat)?
        var markerContent: (CSSSpecificity, String)?
        var markerDecls: [(CSSSpecificity, Int, CSSDeclaration)] = []

        for rule in candidateRules {
            for selector in rule.selectorList.selectors {
                guard let pseudo = selector.pseudoElement else { continue }

                // Build a selector without the pseudo-element to test against the node
                guard CSSSelectorMatcher.matches(
                    CSSComplexSelector(parts: selector.parts, pseudoElement: nil),
                    node: node
                ) else { continue }

                let specificity = CSSSpecificity.calculate(for: selector)

                switch pseudo {
                case .before, .after:
                    for decl in rule.declarations {
                        if pseudo == .before {
                            beforeDecls.append((specificity, rule.sourceOrder, decl))
                        } else {
                            afterDecls.append((specificity, rule.sourceOrder, decl))
                        }
                    }
                    for decl in rule.declarations where decl.property == "content" {
                        let resolvedValue = resolveCSSVariables(
                            in: decl.value,
                            variables: style.customProperties,
                            visitedVariables: []
                        )
                        guard let parsed = CSSContentParser.parseContent(resolvedValue) else { continue }
                        let key = ContentCascadeKey(important: decl.isImportant, specificity: specificity,
                                                    order: rule.sourceOrder)
                        if pseudo == .before {
                            if beforeContentValue == nil || !(key < beforeContentValue!.0) {
                                beforeContentValue = (key, parsed)
                            }
                        } else {
                            if afterContentValue == nil || !(key < afterContentValue!.0) {
                                afterContentValue = (key, parsed)
                            }
                        }
                    }

                case .placeholder:
                    for decl in rule.declarations {
                        switch decl.property {
                        case "color":
                            if let color = valueParser.parseColor(decl.value) {
                                if placeholderColor == nil || specificity >= placeholderColor!.0 {
                                    placeholderColor = (specificity, color)
                                }
                            }
                        case "opacity":
                            if let opacity = valueParser.parseLength(decl.value) {
                                if placeholderOpacity == nil || specificity >= placeholderOpacity!.0 {
                                    placeholderOpacity = (specificity, opacity)
                                }
                            }
                        default: break
                        }
                    }

                case .marker:
                    // the whole `::marker` cascade feeds the generated marker box (`markerPseudo`).
                    for decl in rule.declarations where Self.markerAppliesProperty(decl.property) {
                        markerDecls.append((specificity, rule.sourceOrder, decl))
                    }
                    for decl in rule.declarations {
                        switch decl.property {
                        case "color":
                            if let color = valueParser.parseColor(decl.value) {
                                if markerColor == nil || specificity >= markerColor!.0 {
                                    markerColor = (specificity, color)
                                }
                            }
                        case "font-size":
                            if let size = valueParser.parseLength(decl.value) {
                                if markerFontSize == nil || specificity >= markerFontSize!.0 {
                                    markerFontSize = (specificity, size)
                                }
                            }
                        case "content":
                            let resolvedValue = resolveCSSVariables(
                                in: decl.value,
                                variables: style.customProperties,
                                visitedVariables: []
                            )
                            if let parsed = valueParser.parseContentValue(resolvedValue) {
                                if markerContent == nil || specificity >= markerContent!.0 {
                                    markerContent = (specificity, parsed)
                                }
                            }
                        default: break
                        }
                    }

                // ::selection / ::first-line / ::first-letter / ::backdrop /
                // ::file-selector-button are parsed by the selector engine but
                // generate no content or box here yet.
                default:
                    break
                }
            }
        }

        // CSS Generated Content §2: `content: none`/`normal` (or no `content` at all) generates nothing; anything else
        // — including the empty string — generates a box.
        style.beforePseudo = makePseudoElement(
            node: node, isAfter: false, winner: beforeContentValue?.1, declarations: beforeDecls,
            originStyle: style, rootFontSize: rootFontSize, phaseFilter: phaseFilter)
        style.afterPseudo = makePseudoElement(
            node: node, isAfter: true, winner: afterContentValue?.1, declarations: afterDecls,
            originStyle: style, rootFontSize: rootFontSize, phaseFilter: phaseFilter)
        style.beforeContent = style.beforePseudo?.content
        style.afterContent = style.afterPseudo?.content
        PseudoElementStore.shared.update(origin: node,
                                         before: style.beforePseudo,
                                         after: style.afterPseudo)
        // Anything whose value depends on document order turns on the
        // counter / quote pass for this document.
        if style.counterReset != nil || style.counterIncrement != nil || style.counterSet != nil
            || node.tagName == "ol"
            || style.beforePseudo?.needsDocumentOrder == true
            || style.afterPseudo?.needsDocumentOrder == true {
            PseudoElementStore.shared.markNeedsContentPass()
        }
        style.placeholderColor = placeholderColor?.1
        style.placeholderOpacity = placeholderOpacity?.1
        style.markerColor = markerColor?.1
        style.markerFontSize = markerFontSize?.1
        style.markerContent = markerContent?.1
        // Lists 3 §3.2: every list item gets a `::marker` box. Its style is the item's inherited values plus the UA
        // `::marker { white-space: pre; text-transform: none }` and the author `::marker` rules (WebKit honours colour
        // and font, not `content`); `CSSListMarkerPass` gives it its text once the numbers are known.
        if Self.generatesListMarker(node: node, style: style) {
            var markerStyle = buildPseudoStyle(declarations: markerDecls, originStyle: style,
                                               rootFontSize: rootFontSize, phaseFilter: phaseFilter)
            markerStyle.whiteSpace = .pre
            markerStyle.textTransform = CSSTextTransform.none
            style.markerPseudo = PseudoElementStyle(style: markerStyle, content: "")
            PseudoElementStore.shared.markHasListMarkers()
            // The number comes from the `list-item` counter (content pass).
            PseudoElementStore.shared.markNeedsContentPass()
        } else {
            style.markerPseudo = nil
        }
    }

    /// True when `node` is a list item that generates a `::marker` box: a `display: list-item` element (or the UA
    /// `summary`, laid out as a block but computing to `list-item`).
    static func generatesListMarker(node: HNode, style: ResolvedStyle) -> Bool {
        guard node.nodeType == .element else { return false }
        if let tag = node.tagName, noGeneratedContentTags.contains(tag) { return false }
        return style.display == .listItem || style.computedDisplay == "list-item"
    }

    /// Lists 3 §3.2: the properties that apply to `::marker` (WebKit: colour and the font properties).
    static func markerAppliesProperty(_ property: String) -> Bool {
        if property.hasPrefix("--") { return true }
        switch property {
        case "color", "font", "white-space", "direction", "unicode-bidi": return true
        default: return property.hasPrefix("font-")
        }
    }

    /// Cascade order of one `content` declaration on a pseudo-element.
    struct ContentCascadeKey: Comparable {
        let important: Bool
        let specificity: CSSSpecificity
        let order: Int
        static func < (a: Self, b: Self) -> Bool {
            if a.important != b.important { return !a.important }
            if a.specificity != b.specificity { return a.specificity < b.specificity }
            return a.order < b.order
        }
        static func == (a: Self, b: Self) -> Bool {
            a.important == b.important && a.specificity == b.specificity && a.order == b.order
        }
    }

    /// Elements that never have `::before`/`::after` boxes in WebKit:
    /// replaced elements and `<br>` (CSS 2.2 §12.1 leaves replaced elements
    /// undefined; WebKit generates nothing for them).
    static let noGeneratedContentTags: Set<String> = [
        "img", "br", "input", "select", "textarea", "video", "audio", "canvas",
        "iframe", "embed", "object", "svg", "wbr"
    ]

    /// The generated box for one side, or `nil` when it has none. `winner` is the cascaded `content`; `q` elements get
    /// the UA `q::before { content: open-quote }` / `q::after { content: close-quote }` (HTML §15.3.3) when no author
    /// rule sets it.
    private func makePseudoElement(
        node: HNode, isAfter: Bool, winner: CSSContentValue?,
        declarations: [(CSSSpecificity, Int, CSSDeclaration)],
        originStyle: ResolvedStyle, rootFontSize: CGFloat, phaseFilter: CSSPropertyPhase?
    ) -> PseudoElementStyle? {
        if let tag = node.tagName, Self.noGeneratedContentTags.contains(tag) { return nil }
        let items: [CSSContentItem]
        switch winner {
        case .items(let list)?:
            items = list
        case nil where node.tagName == "q":
            items = [isAfter ? .closeQuote : .openQuote]
        default:
            return nil
        }
        let pseudoStyle = buildPseudoStyle(declarations: declarations, originStyle: originStyle,
                                           rootFontSize: rootFontSize, phaseFilter: phaseFilter)
        // Strings and attr() are known now; counters and quotes are filled in
        // by `CSSGeneratedContentPass` once the whole tree is styled.
        var parts: [PseudoContentPart] = []
        var run = ""
        var text = ""
        var hasImage = false
        for item in items {
            switch item {
            case .string(let s): run += s; text += s
            case .attr(let name):
                let v = node.attributeValue(name) ?? ""
                run += v; text += v
            case .image(let url):
                if !run.isEmpty { parts.append(.text(run)); run = "" }
                parts.append(.image(url))
                hasImage = true
            default:
                break
            }
        }
        if !run.isEmpty { parts.append(.text(run)) }
        var imageStyle: ResolvedStyle?
        if hasImage {
            var s = ResolvedStyle()
            s.display = .inline
            inherit(from: pseudoStyle, to: &s)
            imageStyle = s
        }
        return PseudoElementStyle(style: pseudoStyle, content: text, items: items,
                                  imageStyle: imageStyle, parts: parts)
    }

    /// Run the ordinary cascade over one pseudo-element's declarations.
    ///
    /// Mirrors `computeResolvedStyle`'s three passes (custom properties,
    /// `font-size`, then everything else with `em` relative to the box's own
    /// size) with the *origin element* standing in for the parent, which is what
    /// CSS Pseudo-Elements §3 says a generated box inherits from. The initial
    /// `display` is `inline`, not `ResolvedStyle`'s `block` default.
    /// CSS Position 4 §3.2 `::backdrop`: the declarations of every matching `::backdrop` rule, cascaded over the
    /// originating element's style (it inherits from it), kept for the top-layer painter (HydraTopLayer).
    private func resolveBackdropStyle(for node: HNode, candidateRules: [CSSRule], originStyle: ResolvedStyle,
                                      rootFontSize: CGFloat, phaseFilter: CSSPropertyPhase?) {
        var decls: [(CSSSpecificity, Int, CSSDeclaration)] = []
        for rule in candidateRules {
            for selector in rule.selectorList.selectors where selector.pseudoElement == .backdrop {
                guard CSSSelectorMatcher.matches(CSSComplexSelector(parts: selector.parts, pseudoElement: nil),
                                                 node: node) else { continue }
                let specificity = CSSSpecificity.calculate(for: selector)
                for decl in rule.declarations { decls.append((specificity, rule.sourceOrder, decl)) }
            }
        }
        HydraTopLayer.setBackdrop(decls.isEmpty ? nil : buildPseudoStyle(declarations: decls, originStyle: originStyle,
                                                                         rootFontSize: rootFontSize, phaseFilter: phaseFilter),
                                  for: node)
    }

    private func buildPseudoStyle(
        declarations: [(CSSSpecificity, Int, CSSDeclaration)],
        originStyle: ResolvedStyle,
        rootFontSize: CGFloat,
        phaseFilter: CSSPropertyPhase?
    ) -> ResolvedStyle {
        var style = ResolvedStyle()
        style.display = .inline
        style.customProperties = originStyle.customProperties
        // A generated box has no UA rules of its own, so `revert` on it rolls
        // back to this initial state (Cascade 4 §7.3).
        let revertOrigin = style

        var normal: [CSSDeclaration] = []
        var important: [CSSDeclaration] = []
        for entry in declarations.sorted(by: { ($0.0, $0.1) < ($1.0, $1.1) }) {
            if entry.2.isImportant { important.append(entry.2) } else { normal.append(entry.2) }
        }
        let ordered = normal + important

        style.customProperties = computeCustomProperties(
            ordered, inherited: originStyle.customProperties)

        let parentFontSize = originStyle.fontSize ?? Self.defaultFontSize
        var fontSizeParser = valueParser
        fontSizeParser.emBase = parentFontSize
        fontSizeParser.rootFontSize = rootFontSize
        if declarationsUseFontRelativeUnits(ordered, customProperties: style.customProperties,
                                            where: { $0 == "font-size" || $0 == "font" }) {
            Self.lendFontRelativeUnits(of: originStyle, fallback: originStyle, size: parentFontSize, to: &fontSizeParser)
        }
        for decl in ordered where Self.isFontSelectionProperty(decl.property) {
            applyDeclaration(decl, to: &style, parentStyle: originStyle, phaseFilter: nil, parser: fontSizeParser, revertOrigin: revertOrigin)
        }
        let ownFontSize = style.fontSize ?? parentFontSize
        style.fontSize = ownFontSize

        var parser = valueParser
        parser.emBase = ownFontSize
        parser.rootFontSize = rootFontSize
        if declarationsUseFontRelativeUnits(ordered, customProperties: style.customProperties,
                                            where: { !Self.isFontSelectionProperty($0) }) {
            Self.lendFontRelativeUnits(of: style, fallback: originStyle, size: ownFontSize, to: &parser)
        }
        // Same `font`-shorthand ordering rule as `computeResolvedStyle` (Fonts 4 §2.8).
        let lastFontShorthand = ordered.lastIndex {
            $0.property == "font" && Self.fontShorthandResetsLineHeight($0.value, parser: fontSizeParser)
        } ?? -1
        for (index, decl) in ordered.enumerated()
        where decl.property == "line-height" && index > lastFontShorthand {
            applyDeclaration(decl, to: &style, parentStyle: originStyle, phaseFilter: phaseFilter, parser: parser, revertOrigin: revertOrigin)
        }
        // `lh` / `rlh` as in `computeResolvedStyle`.
        let lhOwn = style.lineHeightMultiplier.map { $0 * ownFontSize } ?? style.lineHeight
        let lhInherited = style.lineHeightIsNormal ? nil
            : (originStyle.lineHeightMultiplier.map { $0 * ownFontSize } ?? originStyle.lineHeight)
        parser.lineHeightBase = lhOwn ?? lhInherited
            ?? Self.normalLineHeightUnit(of: style, fallback: originStyle, size: ownFontSize,
                                         needed: ordered.contains { Self.usesCapOrLineHeightUnit($0.value) })
        parser.rootLineHeight = Self.rootLineHeightForRlh
        for decl in ordered where !decl.property.hasPrefix("--") && !Self.isFontSelectionProperty(decl.property)
            && decl.property != "line-height" && decl.property != "content" {
            applyDeclaration(decl, to: &style, parentStyle: originStyle, phaseFilter: phaseFilter, parser: parser, revertOrigin: revertOrigin)
        }
        if style.fontSize == nil { style.fontSize = ownFontSize }

        inherit(from: originStyle, to: &style)
        // A generated box never generates generated content of its own.
        style.beforeContent = nil
        style.afterContent = nil
        style.beforePseudo = nil
        style.afterPseudo = nil
        // CSS Display §2.7 blockification, minus the root-element clause that
        // cannot apply to a generated box.
        let originIsFlexOrGrid: Bool
        switch originStyle.display {
        case .flex, .inlineFlex, .grid, .inlineGrid: originIsFlexOrGrid = true
        default: originIsFlexOrGrid = false
        }
        if style.display != .none, style.display != .contents,
           style.cssFloat != .none || style.position == .absolute
            || style.position == .fixed || originIsFlexOrGrid {
            switch style.display {
            case .inline: style.display = .inlineBlock
            default: break
            }
        }
        return style
    }

    /// Elements whose content is outside CSS (HTML §15.4 replaced elements + the form widgets WebKit renders
    /// atomically). An outer `<svg>` (parent not in the SVG namespace) is replaced. Not `object`/`embed`: without
    /// loadable content they render their fallback as an ordinary inline.
    static let atomicReplacedTags: Set<String> = [
        "img", "video", "canvas", "iframe", "input", "textarea", "select", "svg"
    ]

    /// CSS 2.2 §9.2.2 / §10.3.2 + Display 3 §2: a replaced element with `display: inline` is an atomic inline-level
    /// box, laid out like `inline-block` (its own width/height, attributes or natural size); the computed value stays
    /// `inline`. The UA sheet did this for `img`/`svg` by default only, so an author `display: inline` / `initial`
    /// turned them into empty inline boxes: a retail site's message-bar arrow `<svg width=8 height=12>` under
    /// `.MessageBar--arrow { display: initial !important }` was laid out 336x0 and pushed the text onto a second line.
    static func applyReplacedAtomicInline(for node: HNode, style: inout ResolvedStyle) {
        guard style.display == .inline, let tag = node.tagName, atomicReplacedTags.contains(tag) else { return }
        if tag == "svg", let parent = node.parent, parent.nodeType == .element, !parent.isHTMLNamespace { return }
        if style.computedDisplay == nil { style.computedDisplay = "inline" }
        style.display = .inlineBlock
    }

    /// Inherit CSS properties that are inherited by default.
    private func inherit(from parent: ResolvedStyle, to child: inout ResolvedStyle) {
        Self.inheritProperties(from: parent, to: &child)
    }

    /// The inheritance pass itself, static so layout can build the style of an anonymous box, which inherits from its
    /// parent box like any element.
    static func inheritProperties(from parent: ResolvedStyle, to child: inout ResolvedStyle) {
        if child.color == nil { child.color = parent.color }
        if child.fontSize == nil {
            if let scale = child.fontSizeScale {
                // UA-relative size (`<h1>` = 2em, `<small>` = smaller, the
                // monospace 13/16 quirk). Browsers resolve these against the
                // *parent's* font-size, not against a hard-coded 16 px.
                child.fontSize = (parent.fontSize ?? Self.defaultFontSize) * scale
            } else {
                child.fontSize = parent.fontSize
            }
        }
        if child.fontWeight == nil { child.fontWeight = parent.fontWeight; child.fontWeightNumber = parent.fontWeightNumber }
        if child.fontStretch == nil { child.fontStretch = parent.fontStretch }
        if child.fontSynthesis == nil { child.fontSynthesis = parent.fontSynthesis }
        if child.fontFamily == nil { child.fontFamily = parent.fontFamily }
        if child.fontStyle == nil { child.fontStyle = parent.fontStyle }
        if child.textAlign == nil {
            child.textAlign = parent.textAlign
            child.textAlignLogical = parent.textAlignLogical
            child.textAlignWebkitCenter = parent.textAlignWebkitCenter
        }
        if child.lineHeight == nil && !child.lineHeightIsNormal {
            if let multiplier = parent.lineHeightMultiplier {
                // CSS spec: unitless line-height is inherited as a multiplier,
                // recomputed against each element's own font-size.
                child.lineHeightMultiplier = multiplier
                let childFontSize = child.fontSize ?? parent.fontSize ?? 16
                child.lineHeight = CSSValueParser.usedLineHeight(multiplier: multiplier, fontSize: childFontSize)
            } else {
                child.lineHeight = parent.lineHeight
            }
        }
        if child.letterSpacing == nil { child.letterSpacing = parent.letterSpacing }
        if child.wordSpacing == nil { child.wordSpacing = parent.wordSpacing }
        if let mode = child.textWrapMode {
            child.whiteSpace = (child.whiteSpace ?? parent.whiteSpace ?? .normal).withWrapMode(mode)
            child.textWrapMode = nil
        }
        if child.whiteSpace == nil { child.whiteSpace = parent.whiteSpace }
        if child.textTransform == nil { child.textTransform = parent.textTransform }
        if !child.textOverflowEllipsis { child.textOverflowEllipsis = parent.textOverflowEllipsis }
        if child.listStyleType == nil { child.listStyleType = parent.listStyleType }
        if child.listStylePosition == nil { child.listStylePosition = parent.listStylePosition }
        if child.listStyleImage == nil { child.listStyleImage = parent.listStyleImage }
        if !child.visibilitySpecified { child.visibility = parent.visibility }
        if child.wordBreak == nil { child.wordBreak = parent.wordBreak }
        if child.overflowWrap == nil { child.overflowWrap = parent.overflowWrap }
        // inherited text properties (Text 3 §4.2, §5.3, §5.4, §6.1, §6.3, §7.1; Writing Modes 3 §2.1).
        if !child.textIndentSpecified {
            child.textIndent = parent.textIndent
            child.textIndentPercent = parent.textIndentPercent
            child.textIndentHanging = parent.textIndentHanging
            child.textIndentEachLine = parent.textIndentEachLine
        }
        if child.tabSize == nil {
            child.tabSize = parent.tabSize
            child.tabSizeIsLength = parent.tabSizeIsLength
        }
        if !child.textAlignLastSpecified { child.textAlignLast = parent.textAlignLast }
        if child.direction == nil { child.direction = parent.direction }
        if child.lineBreak == nil { child.lineBreak = parent.lineBreak }
        if child.hyphens == nil { child.hyphens = parent.hyphens }
        if child.rubyPositionUnder == nil { child.rubyPositionUnder = parent.rubyPositionUnder }
        Self.inheritFontFeatures(from: parent, to: &child)
        // Generated Content 3 §3.1 `quotes` is inherited.
        if child.quotes == nil { child.quotes = parent.quotes }
        // CSS 2.2 §17.4.1, §17.6.1.1.
        if child.captionSideBottom == nil { child.captionSideBottom = parent.captionSideBottom }
        if child.emptyCellsHide == nil { child.emptyCellsHide = parent.emptyCellsHide }
        // CSS 2.2 §17.6: `border-collapse` and `border-spacing` are inherited (an anonymous table takes them from its
        // parent box).
        if !child.borderCollapseSpecified { child.borderCollapse = parent.borderCollapse }
        if !child.borderSpacingSpecified {
            child.borderSpacingX = parent.borderSpacingX
            child.borderSpacingY = parent.borderSpacingY
        }
        // inherited decoration properties.
        if child.textShadows == nil { child.textShadows = parent.textShadows }
        if child.textUnderlineOffset == nil { child.textUnderlineOffset = parent.textUnderlineOffset }
        if child.textUnderlinePosition == nil { child.textUnderlinePosition = parent.textUnderlinePosition }
        if child.textDecorationSkipInk == nil { child.textDecorationSkipInk = parent.textDecorationSkipInk }
        // text fill / stroke (`currentcolor` inherits as the keyword).
        if child.webkitTextFillColor == nil { child.webkitTextFillColor = parent.webkitTextFillColor }
        if child.webkitTextStrokeColor == nil { child.webkitTextStrokeColor = parent.webkitTextStrokeColor }
        if child.webkitTextStrokeWidth == nil { child.webkitTextStrokeWidth = parent.webkitTextStrokeWidth }
        // Images 3 §6.1 `image-rendering` is inherited.
        if child.imageRenderingValue == nil { child.imageRenderingValue = parent.imageRenderingValue }
    }

    private func applyDeclaration(_ declaration: CSSDeclaration, to style: inout ResolvedStyle, parentStyle: ResolvedStyle? = nil, phaseFilter: CSSPropertyPhase? = nil, parser: CSSValueParser? = nil, revertOrigin: ResolvedStyle? = nil) {
        let valueParser = parser ?? self.valueParser
        // Fast path: skip phase-irrelevant properties before doing any work.
        if let filter = phaseFilter, CSSValueParser.phase(for: declaration.property) != filter {
            return
        }

        // Fast path: skip variable resolution when value contains no var() reference.
        let rawValue = declaration.value
        var resolvedValue: String
        // Variables 1 §3.1: a declaration whose value came out of a `var()`
        // substitution was accepted at parse time on trust. If the substitution
        // fails (a guaranteed-invalid reference with no fallback) or produces a
        // value the property's grammar rejects, the declaration is *invalid at
        // computed-value time* and the property behaves as `unset` — it does
        // **not** fall back to an earlier declaration the way a parse-time
        // invalid value does (that one never entered the cascade at all).
        var substituted = false
        // Style perf fix (value traits, 2026-09-29): the declaration's byte-level
        // facts were computed once when it was parsed (`CSSDeclaration.traits`);
        // a substituted value is scanned once here. `HYDRADOM_STYLE_VALUE_SCAN_LEGACY=1`:
        // Foundation scans per element, as before.
        let fastScan = !CSSValueTraits.legacy
        var traits = declaration.traits
        if fastScan ? traits.contains(.hasVar) : rawValue.range(of: "var(", options: .caseInsensitive) != nil {
            guard let resolved = Self.substituteVariables(in: rawValue, lookup: { style.customProperties[Self.canonicalVariableName($0)] }) else {
                Self.applyUnset(declaration.property, parentStyle: parentStyle, to: &style, parser: valueParser)
                return
            }
            resolvedValue = resolved
            substituted = true
            if fastScan { traits = CSSValueTraits.scan(resolved) }
        } else {
            resolvedValue = rawValue
        }
        // env(safe-area-inset-*) → concrete px (inside or outside calc()).
        if fastScan ? traits.contains(.hasEnv) : resolvedValue.contains("env(") {
            resolvedValue = CSSValueParser.resolveEnvFunctions(in: resolvedValue)
            if fastScan { traits = CSSValueTraits.scan(resolvedValue) }
        }

        // Only a CSS-wide keyword, `all`, `font-weight` and `font` read the
        // trimmed lowercased value below; everything else skips building it.
        let kind = declaration.kind
        let needsTrimmed = !fastScan || traits.contains(.maybeCSSWideKeyword)
            || !kind.isDisjoint(with: [.all, .fontWeight, .fontShorthand])
        let trimmed = needsTrimmed ? resolvedValue.trimmingCharacters(in: .whitespaces).lowercased() : ""

        // Cascade 4 §3.2 `all`: the shorthand of every property except
        // `direction`, `unicode-bidi` and custom properties. Only the CSS-wide
        // keywords are valid on it.
        if declaration.property == "all",
           ["inherit", "initial", "unset", "revert", "revert-layer"].contains(trimmed) {
            applyAllShorthand(keyword: trimmed, to: &style, parentStyle: parentStyle, revertOrigin: revertOrigin)
            return
        }

        // Cascade 4 §7.3 `revert` / Cascade 5 §7.4 `revert-layer`: roll the
        // cascaded value back to the origin below the author origin. We have a
        // single author layer, so `revert-layer` rolls back to the same place
        // (Cascade 5 §7.4: outside of a layer it is equivalent to `revert`).
        if trimmed == "revert" || trimmed == "revert-layer" {
            let prop = declaration.property
            if let revertOrigin {
                Self.copyProperty(prop, from: revertOrigin, to: &style)
                if prop == "font-size" || prop == "font" {
                    // `font-size` carries three satellite fields (the UA
                    // `<h1>`/`<small>` scale and the monospace quirk); rolling
                    // back the number alone would leave the element sized by a
                    // scale the author declaration had cleared.
                    style.fontSizeScale = revertOrigin.fontSizeScale
                    style.fontSizeIsAbsolute = revertOrigin.fontSizeIsAbsolute
                    style.monospaceSizeQuirk = revertOrigin.monospaceSizeQuirk
                }
                if prop == "visibility" { style.visibilitySpecified = revertOrigin.visibilitySpecified }
            } else {
                // No origin snapshot (shouldn't happen): fall back to `unset`.
                Self.applyUnset(prop, parentStyle: parentStyle, to: &style, parser: valueParser)
            }
            return
        }

        // Handle CSS-wide keywords: inherit, initial, unset
        if trimmed == "inherit" || trimmed == "initial" || trimmed == "unset" {
            let prop = declaration.property
            if trimmed == "unset" {
                Self.applyUnset(prop, parentStyle: parentStyle, to: &style, parser: valueParser)
            } else if trimmed == "inherit", let parentStyle {
                Self.copyProperty(prop, from: parentStyle, to: &style)
            } else {
                Self.applyInitialValue(prop, to: &style, parser: valueParser)
            }
            return
        }

        // IACVT (see above): put the property in its `unset` state first, so a
        // substituted value the parser rejects — it leaves the style untouched —
        // ends up `unset` rather than keeping the previous declaration.
        // (`#v45k { font-size: 8px; font-size: var(--bad) }` with `--bad: red`
        // inherits the parent's 40px.) An accepted value simply overwrites it.
        if substituted {
            Self.applyUnset(declaration.property, parentStyle: parentStyle, to: &style, parser: valueParser)
        }

        // Fonts 4 §2.4: `bolder` / `lighter` step off the *inherited* weight,
        // which only the cascade knows (the value parser used to return nil for
        // them, so the element silently kept its parent's weight).
        let inheritedWeight = parentStyle?.cssFontWeight ?? 400   // exact (350 → bolder 700)
        if declaration.property == "font-weight" {
            if let weight = ResolvedStyle.relativeFontWeight(trimmed, inheritedWeight: inheritedWeight) {
                style.fontWeight = ResolvedStyle.fontWeight(fromCSSNumber: weight)
                style.fontWeightNumber = Int16(weight)
                return
            }
        }

        // A system font keyword is a whole `font` value on its own.
        if declaration.property == "font", let equivalent = ResolvedStyle.systemFontShorthand(trimmed) {
            resolvedValue = equivalent
            if fastScan { traits = CSSValueTraits.scan(resolvedValue) }
        }

        let resolvedDeclaration = fastScan
            ? CSSDeclaration(property: declaration.property, value: resolvedValue, isImportant: declaration.isImportant,
                             traits: traits, kind: kind)
            : CSSDeclaration(property: declaration.property, value: resolvedValue, isImportant: declaration.isImportant)
        // `currentColor` resolves against the element's *computed* `color`, but
        // `inherit(from:to:)` runs after this whole declaration loop, so an element
        // that only inherits its colour has `style.color == nil` right here and
        // `background-color: currentColor` used to come out black. Lend the parser
        // the inherited colour for this one declaration.
        if style.color == nil,
           declaration.property != "color",
           let inheritedColor = parentStyle?.color,
           fastScan ? traits.contains(.hasCurrentColor) : resolvedValue.lowercased().contains("currentcolor") {
            // (Style perf fix: in place — the copy in and out moved 2 × 2.7 KB per use.)
            style.color = inheritedColor
            valueParser.apply(declaration: resolvedDeclaration, to: &style, phaseFilter: nil)
            style.color = nil
            return
        }

        // Pass nil for phaseFilter since we already checked above.
        valueParser.apply(declaration: resolvedDeclaration, to: &style, phaseFilter: nil)

        // The same relative weight inside a valid `font` shorthand
        // (`font: bolder 12px serif`), which the parser reset to `normal`.
        if declaration.property == "font",
           let keyword = ResolvedStyle.relativeWeightKeyword(inFontShorthand: trimmed),
           Self.fontShorthandResetsLineHeight(resolvedValue, parser: valueParser),
           let weight = ResolvedStyle.relativeFontWeight(keyword, inheritedWeight: inheritedWeight) {
            style.fontWeight = ResolvedStyle.fontWeight(fromCSSNumber: weight)
            style.fontWeightNumber = Int16(weight)
        }
    }

    /// `all: <css-wide-keyword>` (Cascade 4 §3.2). Rather than replaying the
    /// keyword over a property list that would immediately rot, this replaces
    /// the whole style with the one the keyword names. `all` never touches
    /// `direction`, `unicode-bidi` or custom properties.
    ///
    /// The font-selection longhands and `line-height` are cascaded in earlier passes (they are the `em` / `lh` base for
    /// everything here), so pass 1 and pass 1b apply `all` to them **in cascade order** (`applyAllToFontProperties` /
    /// `applyAllToLineHeight`); this pass-2 step keeps what those passes computed. (all: unset }` used to survive, and
    /// `unset` reset `display` to the resolver's blank `block`, not `inline`.)
    private func applyAllShorthand(
        keyword: String,
        to style: inout ResolvedStyle,
        parentStyle: ResolvedStyle?,
        revertOrigin: ResolvedStyle?
    ) {
        let kept = style

        switch keyword {
        case "revert", "revert-layer":
            guard let revertOrigin else { return }
            style = revertOrigin
        case "inherit":
            guard let parentStyle else { return }
            style = parentStyle
            style.beforeContent = nil
            style.afterContent = nil
            style.beforePseudo = nil
            style.afterPseudo = nil
        case "initial":
            style = Self.initialValues
        default:
            // `unset`: initial for the non-inherited properties; every
            // inherited one this model stores as "nil means inherit" is left
            // nil so the inheritance pass supplies the parent's value.
            style = Self.initialValues
            style.color = nil
            style.lineHeightIsNormal = false
            style.letterSpacing = nil   // inherited
            style.wordSpacing = nil
            style.visibilitySpecified = false
        }

        style.customProperties = kept.customProperties
        style.direction = kept.direction
        style.unicodeBidi = kept.unicodeBidi
        Self.restoreFontSelection(from: kept, to: &style)
        style.lineHeight = kept.lineHeight
        style.lineHeightMultiplier = kept.lineHeightMultiplier
        style.lineHeightIsNormal = kept.lineHeightIsNormal
    }

    private static func restoreFontSelection(from kept: ResolvedStyle, to style: inout ResolvedStyle) {
        style.fontSize = kept.fontSize
        style.fontSizeScale = kept.fontSizeScale
        style.fontSizeIsAbsolute = kept.fontSizeIsAbsolute
        style.monospaceSizeQuirk = kept.monospaceSizeQuirk
        style.fontSizeKeyword = kept.fontSizeKeyword
        style.fontFamily = kept.fontFamily
        style.fontWeight = kept.fontWeight
        style.fontWeightNumber = kept.fontWeightNumber
        style.fontStyle = kept.fontStyle
        style.fontStretch = kept.fontStretch
        style.fontSynthesis = kept.fontSynthesis
    }

    /// Pass 1's share of `all` (see `applyAllShorthand`): the font-selection
    /// longhands, in cascade order with `font` / `font-*`.
    private static func applyAllToFontProperties(_ keyword: String, to style: inout ResolvedStyle,
                                                 parentStyle: ResolvedStyle?, revertOrigin: ResolvedStyle?) {
        let source: ResolvedStyle
        switch keyword {
        case "revert", "revert-layer":
            guard let revertOrigin else { return }
            source = revertOrigin
        case "initial":
            source = initialValues
        case "inherit", "unset":
            // Every font longhand is inherited: nil = the parent's value.
            source = ResolvedStyle()
        default:
            return
        }
        restoreFontSelection(from: source, to: &style)
    }

    /// Pass 1b's share of `all`: `line-height`.
    private static func applyAllToLineHeight(_ keyword: String, to style: inout ResolvedStyle,
                                             revertOrigin: ResolvedStyle?) {
        let source: ResolvedStyle
        switch keyword {
        case "revert", "revert-layer":
            guard let revertOrigin else { return }
            source = revertOrigin
        case "initial": source = initialValues
        case "inherit", "unset": source = ResolvedStyle()
        default: return
        }
        style.lineHeight = source.lineHeight
        style.lineHeightMultiplier = source.lineHeightMultiplier
        style.lineHeightIsNormal = source.lineHeightIsNormal
    }

    private static func allKeyword(_ decl: CSSDeclaration) -> String? {
        guard decl.property == "all" else { return nil }
        let k = decl.value.trimmingCharacters(in: .whitespaces).lowercased()
        return ["inherit", "initial", "unset", "revert", "revert-layer"].contains(k) ? k : nil
    }

    /// True when `font: <value>` is a shorthand the value parser actually applies, and therefore one that resets
    /// `line-height` to `normal` (Fonts 4 §2.8). A `font` value with no `<font-size>` — `font: "San Francisco (SF)",
    /// Open Sans, sans-serif`, which a page puts on `body` right after Bootstrap's `line-height: 1.5` — is an invalid
    /// declaration: it is dropped whole and must leave the earlier `line-height` standing.
    nonisolated(unsafe) private static var fontShorthandValidity: [String: Bool] = [:]
    private static let fontShorthandValidityLock = NSLock()

    static func fontShorthandResetsLineHeight(_ value: String, parser: CSSValueParser) -> Bool {
        fontShorthandValidityLock.lock()
        let cached = fontShorthandValidity[value]
        fontShorthandValidityLock.unlock()
        if let cached { return cached }
        // `font: menu` and the other system keywords set every longhand.
        if ResolvedStyle.systemFontShorthand(value) != nil { return true }

        var probe = ResolvedStyle()
        parser.apply(
            declaration: CSSDeclaration(property: "font", value: value, isImportant: false),
            to: &probe,
            phaseFilter: nil
        )
        // The shorthand requires a `<font-size>`; the parser only commits when
        // it found one (system-font keywords like `font: menu` are left alone).
        let valid = probe.fontSize != nil

        fontShorthandValidityLock.lock()
        fontShorthandValidity[value] = valid
        fontShorthandValidityLock.unlock()
        return valid
    }

    /// Cascade 4 §7.3.3 `unset`: the inherited value for an inherited property,
    /// the initial value otherwise. Also what an IACVT declaration computes to
    /// (Variables 1 §3.1).
    private static func applyUnset(_ property: String, parentStyle: ResolvedStyle?, to style: inout ResolvedStyle,
                                   parser: CSSValueParser? = nil) {
        if isInheritedProperty(property), let parentStyle {
            copyProperty(property, from: parentStyle, to: &style)
        } else {
            applyInitialValue(property, to: &style, parser: parser)
        }
    }

    /// Returns true if the CSS property is inherited by default per spec.
    private static func isInheritedProperty(_ property: String) -> Bool {
        if fontFeatureInheritedProperties.contains(property) { return true }
        switch property {
        case "color", "font-family", "font-size", "font-weight", "font-style",
             "font-stretch", "font-synthesis",
             "font-variant", "font", "line-height", "letter-spacing", "word-spacing",
             "text-align", "text-indent", "text-transform", "white-space",
             "visibility", "cursor", "list-style", "list-style-type",
             "list-style-position", "list-style-image", "direction",
             "word-break", "overflow-wrap", "word-wrap",
             "text-align-last", "tab-size", "-moz-tab-size", "line-break", "hyphens", "-webkit-hyphens",
             "ruby-position", "-webkit-ruby-position",
             "quotes",
             "caption-side", "empty-cells",
             "text-shadow", "text-underline-offset", "text-underline-position",
             "-webkit-text-underline-position", "text-decoration-skip-ink",
             "-webkit-text-fill-color", "-webkit-text-stroke-color", "-webkit-text-stroke-width", "-webkit-text-stroke",
             "image-rendering":
            return true
        default:
            return false
        }
    }

    /// Copies a single property value from one ResolvedStyle to another.
    /// Returns false when the property has no case here (the keyword then
    /// falls back to `applyInitialValue`'s parser path for `initial`/`unset`).
    @discardableResult
    private static func copyProperty(_ property: String, from source: ResolvedStyle, to target: inout ResolvedStyle) -> Bool {
        // a logical longhand is its physical twin in horizontal-tb / ltr (the parser maps it the same way), and the
        // two-value axis shorthands are their two sides.
        let property = CSSValueParser.logicalToPhysical[property] ?? property
        if let sides = logicalAxisSides[property] {
            var handled = true
            for side in sides { handled = copyProperty(side, from: source, to: &target) && handled }
            return handled
        }
        // Grid and grid-alignment properties.
        if copyGridProperty(property, from: source, to: &target) { return true }
        if copyFontFeatureProperty(property, from: source, to: &target) { return true }
        switch property {
        case "color": target.color = source.color
        case "font-family": target.fontFamily = source.fontFamily
        case "font-size": target.fontSize = source.fontSize; target.fontSizeKeyword = source.fontSizeKeyword
        case "font-weight": target.fontWeight = source.fontWeight; target.fontWeightNumber = source.fontWeightNumber
        case "font-stretch": target.fontStretch = source.fontStretch
        case "font-synthesis": target.fontSynthesis = source.fontSynthesis
        case "font-style": target.fontStyle = source.fontStyle
        case "font":
            // The shorthand's longhands this model stores.
            target.fontFamily = source.fontFamily
            target.fontSize = source.fontSize
            target.fontSizeKeyword = source.fontSizeKeyword
            target.fontWeight = source.fontWeight
            target.fontWeightNumber = source.fontWeightNumber
            target.fontStretch = source.fontStretch
            target.fontStyle = source.fontStyle
            target.lineHeight = source.lineHeight
            target.lineHeightMultiplier = source.lineHeightMultiplier
            target.lineHeightIsNormal = source.lineHeightIsNormal
        case "flex":
            target.flexGrow = source.flexGrow
            target.flexShrink = source.flexShrink
            target.flexBasis = source.flexBasis
        case "inset":
            target.top = source.top
            target.topPercent = source.topPercent
            target.right = source.right
            target.rightPercent = source.rightPercent
            target.bottom = source.bottom
            target.bottomPercent = source.bottomPercent
            target.left = source.left
            target.leftPercent = source.leftPercent
        case "line-height":
            // the COMPUTED value travels — a `<number>` stays a number and is re-applied to the target's own font-size
            // (`inherit` of `1.5` under a 20 px font is 30 px, not the parent's 18 px) — and `normal` stays `normal`.
            target.lineHeightMultiplier = source.lineHeightMultiplier
            target.lineHeightIsNormal = source.lineHeightIsNormal
            if let m = source.lineHeightMultiplier, let fs = target.fontSize {
                target.lineHeight = CSSValueParser.usedLineHeight(multiplier: m, fontSize: fs)
            } else {
                target.lineHeight = source.lineHeight
            }
        case "letter-spacing": target.letterSpacing = source.letterSpacing
        case "word-spacing": target.wordSpacing = source.wordSpacing
        case "text-align":
            target.textAlign = source.textAlign
            target.textAlignLogical = source.textAlignLogical
            target.textAlignWebkitCenter = source.textAlignWebkitCenter
        case "text-align-last":
            target.textAlignLast = source.textAlignLast
            target.textAlignLastSpecified = true
        case "direction": target.direction = source.direction ?? .ltr
        case "unicode-bidi": target.unicodeBidi = source.unicodeBidi
        case "tab-size", "-moz-tab-size":
            target.tabSize = source.tabSize ?? 8
            target.tabSizeIsLength = source.tabSizeIsLength
        case "line-break", "-webkit-line-break": target.lineBreak = source.lineBreak ?? .auto
        case "hyphens", "-webkit-hyphens": target.hyphens = source.hyphens ?? .manual
        case "ruby-position", "-webkit-ruby-position": target.rubyPositionUnder = source.rubyPositionUnder ?? false
        case "text-transform": target.textTransform = source.textTransform
        case "white-space": target.whiteSpace = source.whiteSpace
        case "visibility":
            target.visibility = source.visibility
            target.visibilitySpecified = true   // the value is this element's own now
        case "list-style-type": target.listStyleType = source.listStyleType
        case "list-style-position": target.listStylePosition = source.listStylePosition
        case "list-style-image": target.listStyleImage = source.listStyleImage
        case "list-style":
            target.listStyleType = source.listStyleType
            target.listStylePosition = source.listStylePosition
            target.listStyleImage = source.listStyleImage
        case "-webkit-line-clamp": target.lineClamp = source.lineClamp
        case "display":
            target.display = source.display
            target.computedDisplay = source.computedDisplay
        case "background-color": target.backgroundColor = source.backgroundColor
        case "background":
            target.backgroundColor = source.backgroundColor
            target.backgroundImageLayers = source.backgroundImageLayers
            target.backgroundSizes = source.backgroundSizes
            target.backgroundRepeats = source.backgroundRepeats
            target.backgroundPositions = source.backgroundPositions
            target.backgroundOrigins = source.backgroundOrigins
            target.backgroundClips = source.backgroundClips
            target.backgroundAttachments = source.backgroundAttachments
        case "background-attachment": target.backgroundAttachments = source.backgroundAttachments
        case "background-blend-mode": target.backgroundBlendModes = source.backgroundBlendModes
        case "background-image":
            target.backgroundImageLayers = source.backgroundImageLayers
        case "background-size": target.backgroundSizes = source.backgroundSizes
        case "background-repeat": target.backgroundRepeats = source.backgroundRepeats
        case "background-position": target.backgroundPositions = source.backgroundPositions
        case "background-origin": target.backgroundOrigins = source.backgroundOrigins
        case "background-clip", "-webkit-background-clip": target.backgroundClips = source.backgroundClips
        case "border": target.border = source.border
        // each border property copies exactly its own longhands (`CSSBorder.copy`). Copying the whole struct made
        // `border-style: solid; border-width: var(--w)` lose the `solid` whenever the var() declaration went through
        // `unset` (IACVT).
        case "border-width": target.border.copy(.width, side: nil, from: source.border)
        case "border-style": target.border.copy(.style, side: nil, from: source.border)
        case "border-color": target.border.copy(.color, side: nil, from: source.border)
        case "border-top", "border-top-width", "border-top-style", "border-top-color",
             "border-right", "border-right-width", "border-right-style", "border-right-color",
             "border-bottom", "border-bottom-width", "border-bottom-style", "border-bottom-color",
             "border-left", "border-left-width", "border-left-style", "border-left-color":
            let parts = property.split(separator: "-")
            let side = ["top": 0, "right": 1, "bottom": 2, "left": 3][String(parts[1])] ?? 0
            if parts.count == 2 {
                target.border.copy(.width, side: side, from: source.border)
                target.border.copy(.style, side: side, from: source.border)
                target.border.copy(.color, side: side, from: source.border)
            } else {
                let part: CSSBorder.Part = parts[2] == "width" ? .width : parts[2] == "style" ? .style : .color
                target.border.copy(part, side: side, from: source.border)
            }
        // the percentage / calc() / `auto` companions travel with the length, or `width: 50%; width: unset` kept the 50
        // %.
        case "margin":
            target.margin = source.margin
            target.marginPercent = source.marginPercent
            target.marginAutoTop = source.marginAutoTop; target.marginAutoRight = source.marginAutoRight
            target.marginAutoBottom = source.marginAutoBottom; target.marginAutoLeft = source.marginAutoLeft
        case "margin-top":
            target.margin.top = source.margin.top
            target.marginPercent.top = source.marginPercent.top; target.marginPercent.topCalc = source.marginPercent.topCalc
            target.marginAutoTop = source.marginAutoTop
        case "margin-right":
            target.margin.right = source.margin.right
            target.marginPercent.right = source.marginPercent.right; target.marginPercent.rightCalc = source.marginPercent.rightCalc
            target.marginAutoRight = source.marginAutoRight
        case "margin-bottom":
            target.margin.bottom = source.margin.bottom
            target.marginPercent.bottom = source.marginPercent.bottom; target.marginPercent.bottomCalc = source.marginPercent.bottomCalc
            target.marginAutoBottom = source.marginAutoBottom
        case "margin-left":
            target.margin.left = source.margin.left
            target.marginPercent.left = source.marginPercent.left; target.marginPercent.leftCalc = source.marginPercent.leftCalc
            target.marginAutoLeft = source.marginAutoLeft
        case "padding":
            target.padding = source.padding
            target.paddingPercent = source.paddingPercent
        case "padding-top":
            target.padding.top = source.padding.top
            target.paddingPercent.top = source.paddingPercent.top; target.paddingPercent.topCalc = source.paddingPercent.topCalc
        case "padding-right":
            target.padding.right = source.padding.right
            target.paddingPercent.right = source.paddingPercent.right; target.paddingPercent.rightCalc = source.paddingPercent.rightCalc
        case "padding-bottom":
            target.padding.bottom = source.padding.bottom
            target.paddingPercent.bottom = source.paddingPercent.bottom; target.paddingPercent.bottomCalc = source.paddingPercent.bottomCalc
        case "padding-left":
            target.padding.left = source.padding.left
            target.paddingPercent.left = source.paddingPercent.left; target.paddingPercent.leftCalc = source.paddingPercent.leftCalc
        case "top":
            target.top = source.top
            target.topPercent = source.topPercent
        case "right":
            target.right = source.right
            target.rightPercent = source.rightPercent
        case "bottom":
            target.bottom = source.bottom
            target.bottomPercent = source.bottomPercent
        case "left":
            target.left = source.left
            target.leftPercent = source.leftPercent
        case "text-indent":
            target.textIndent = source.textIndent
            target.textIndentPercent = source.textIndentPercent
            // the keywords travel with it, and the value is now this element's own (the inheritance pass must not
            // replace it).
            target.textIndentHanging = source.textIndentHanging
            target.textIndentEachLine = source.textIndentEachLine
            target.textIndentSpecified = true
        case "vertical-align":
            // the <length>/<percentage> forms travel too.
            target.verticalAlign = source.verticalAlign
            target.verticalAlignLength = source.verticalAlignLength
            target.verticalAlignPercent = source.verticalAlignPercent
        case "flex-basis": target.flexBasis = source.flexBasis
        case "flex-wrap": target.flexWrap = source.flexWrap
        case "align-self": target.alignSelf = source.alignSelf
        case "align-content": target.alignContent = source.alignContent
        case "gap":   // both axes, percentages too
            target.gap = source.gap
            target.rowGap = source.rowGap; target.rowGapPercent = source.rowGapPercent
            target.columnGap = source.columnGap; target.columnGapPercent = source.columnGapPercent
        case "row-gap": target.rowGap = source.rowGap; target.rowGapPercent = source.rowGapPercent
        case "column-gap": target.columnGap = source.columnGap; target.columnGapPercent = source.columnGapPercent
        case "float": target.cssFloat = source.cssFloat
        case "clear": target.clear = source.clear   // gap
        case "overflow-x": target.overflowX = source.overflowX
        case "overflow-y": target.overflowY = source.overflowY
        case "box-sizing": target.boxSizing = source.boxSizing
        case "width":
            target.width = source.width; target.widthPercent = source.widthPercent
            target.widthCalcExpr = source.widthCalcExpr; target.widthSizing = source.widthSizing
        case "height":
            target.height = source.height; target.heightPercent = source.heightPercent
            target.heightCalcExpr = source.heightCalcExpr; target.heightSizing = source.heightSizing
        case "min-width":
            target.minWidth = source.minWidth; target.minWidthPercent = source.minWidthPercent
            target.minWidthCalcExpr = source.minWidthCalcExpr; target.minWidthSizing = source.minWidthSizing
        case "max-width":
            target.maxWidth = source.maxWidth; target.maxWidthPercent = source.maxWidthPercent
            target.maxWidthCalcExpr = source.maxWidthCalcExpr; target.maxWidthSizing = source.maxWidthSizing
        case "min-height":
            target.minHeight = source.minHeight; target.minHeightPercent = source.minHeightPercent
            target.minHeightCalcExpr = source.minHeightCalcExpr
        case "max-height":
            target.maxHeight = source.maxHeight; target.maxHeightPercent = source.maxHeightPercent
            target.maxHeightCalcExpr = source.maxHeightCalcExpr
        case "aspect-ratio":
            target.aspectRatio = source.aspectRatio; target.aspectRatioAuto = source.aspectRatioAuto
        case "opacity": target.opacity = source.opacity
        case "overflow": target.overflow = source.overflow
        case "position": target.position = source.position
        case "border-radius": target.borderRadius = source.borderRadius
        case "flex-grow": target.flexGrow = source.flexGrow
        case "flex-shrink": target.flexShrink = source.flexShrink
        case "flex-direction": target.flexDirection = source.flexDirection
        case "justify-content": target.justifyContent = source.justifyContent
        case "align-items": target.alignItems = source.alignItems
        case "transform": target.transform = source.transform
        case "z-index": target.zIndex = source.zIndex
        case "cursor": target.cursor = source.cursor
        case "user-select": target.userSelect = source.userSelect
        case "appearance", "-webkit-appearance": target.appearanceNone = source.appearanceNone
        case "pointer-events": target.pointerEvents = source.pointerEvents
        case "outline": target.outline = source.outline
        case "box-shadow": target.boxShadow = source.boxShadow
        case "filter": target.filter = source.filter
        case "backdrop-filter": target.backdropFilter = source.backdropFilter
        case "text-decoration", "-webkit-text-decoration": target.textDecoration = source.textDecoration
        // the longhands copy only their own part.
        case "text-decoration-line", "-webkit-text-decoration-line":
            target.textDecoration.underline = source.textDecoration.underline
            target.textDecoration.overline = source.textDecoration.overline
            target.textDecoration.lineThrough = source.textDecoration.lineThrough
            target.textDecoration.blink = source.textDecoration.blink
        case "text-decoration-style", "-webkit-text-decoration-style": target.textDecoration.style = source.textDecoration.style
        case "text-decoration-color", "-webkit-text-decoration-color": target.textDecoration.color = source.textDecoration.color
        case "text-decoration-thickness": target.textDecoration.thickness = source.textDecoration.thickness
        case "text-shadow": target.textShadows = source.textShadows ?? []
        case "text-underline-offset": target.textUnderlineOffset = source.textUnderlineOffset ?? .auto
        case "text-underline-position", "-webkit-text-underline-position":
            target.textUnderlinePosition = source.textUnderlinePosition ?? .auto
        case "text-decoration-skip-ink": target.textDecorationSkipInk = source.textDecorationSkipInk ?? true
        // nil in the source = the initial value.
        case "-webkit-text-fill-color": target.webkitTextFillColor = source.webkitTextFillColor ?? .currentColor
        case "-webkit-text-stroke-color": target.webkitTextStrokeColor = source.webkitTextStrokeColor ?? .currentColor
        case "-webkit-text-stroke-width": target.webkitTextStrokeWidth = source.webkitTextStrokeWidth ?? 0
        case "-webkit-text-stroke":
            target.webkitTextStrokeColor = source.webkitTextStrokeColor ?? .currentColor
            target.webkitTextStrokeWidth = source.webkitTextStrokeWidth ?? 0
        case "image-rendering": target.imageRenderingValue = source.imageRenderingValue ?? .auto
        case "word-break": target.wordBreak = source.wordBreak
        case "overflow-wrap", "word-wrap": target.overflowWrap = source.overflowWrap
        case "quotes": target.quotes = source.quotes
        case "caption-side": target.captionSideBottom = source.captionSideBottom ?? false
        case "empty-cells": target.emptyCellsHide = source.emptyCellsHide ?? false
        case "border-collapse":
            target.borderCollapse = source.borderCollapse
            target.borderCollapseSpecified = true
        case "border-spacing":
            target.borderSpacingX = source.borderSpacingX
            target.borderSpacingY = source.borderSpacingY
            target.borderSpacingSpecified = true
        case "counter-reset": target.counterReset = source.counterReset
        case "counter-increment": target.counterIncrement = source.counterIncrement
        case "counter-set": target.counterSet = source.counterSet
        case "content":
            target.contentItems = source.contentItems
            target.contentValue = source.contentValue
        default: return false
        }
        return true
    }

    /// CSS Contain 2 §4 `content-visibility`. `hidden`: the element gets size, layout, style and paint containment (its
    /// box keeps its own size — an auto height of 0 plus its padding and border) and its contents are skipped: the
    /// element children are laid out (WebKit reports their rects) but not painted. `auto`: layout, style and paint
    /// containment; the contents stay rendered (they are "relevant to the user" in a full-page capture).
    static func applyContentVisibility(style: inout ResolvedStyle, parentStyle: ResolvedStyle) {
        if parentStyle.contentVisibility == 1, style.skippedContentKind == 0, style.display != .none {
            style.skippedContentKind = 2
        }
        switch style.contentVisibility {
        case 1: style.contain.formUnion([.size, .layout, .style, .paint])
        case 2: style.contain.formUnion([.layout, .style, .paint])
        default: break
        }
    }

    /// Overflow 4 §5 legacy `-webkit-line-clamp`. It is not inherited and only has an effect on a `display:
    /// -webkit-box` (or `-webkit-inline-box`) with `-webkit-box-orient: vertical`. WebKit lays such a box out as a
    /// block container whose height ends after its Nth line (the IFC's clamp hook, `layoutInlineFormattingContext`) and
    /// paints an ellipsis at the end of that line (`InlineTextPainter.applyLineClampAndEllipsis`). Anywhere else the
    /// used value is `none`. `-webkit-box-orient` is not `flex-direction` in WebKit, whose `getComputedStyle` keeps
    /// `row`.
    static func applyLegacyLineClamp(style: inout ResolvedStyle) {
        guard style.lineClamp != nil else { return }
        let legacyBox = style.computedDisplay == "-webkit-box" || style.computedDisplay == "-webkit-inline-box"
        guard legacyBox, style.flexDirection == .column else {
            style.lineClamp = nil
            return
        }
        style.display = style.computedDisplay == "-webkit-inline-box" ? .inlineBlock : .block
        style.flexDirection = .row
    }

    /// The Logical 1 axis shorthands, as their physical sides.
    private static let logicalAxisSides: [String: [String]] = [
        "margin-inline": ["margin-left", "margin-right"], "margin-block": ["margin-top", "margin-bottom"],
        "padding-inline": ["padding-left", "padding-right"], "padding-block": ["padding-top", "padding-bottom"],
        "inset-inline": ["left", "right"], "inset-block": ["top", "bottom"],
        "border-inline": ["border-left", "border-right"], "border-block": ["border-top", "border-bottom"],
        "border-inline-width": ["border-left-width", "border-right-width"],
        "border-block-width": ["border-top-width", "border-bottom-width"],
        "border-inline-style": ["border-left-style", "border-right-style"],
        "border-block-style": ["border-top-style", "border-bottom-style"],
        "border-inline-color": ["border-left-color", "border-right-color"],
        "border-block-color": ["border-top-color", "border-bottom-color"],
    ]

    /// Every property's CSS **initial value** as one style. `ResolvedStyle()` is the resolver's blank slate, not the
    /// initial values: its `display` is `block` (the unknown-element default the UA path relies on) where the initial
    /// value is `inline` (Display 3 §2), and its `nil` colour / line-height mean "inherit". `initial`, `unset` on a
    /// non-inherited property, IACVT and `all: initial|unset` copy from this.
    static let initialValues: ResolvedStyle = {
        var s = ResolvedStyle()
        s.display = .inline
        s.computedDisplay = nil
        s.color = .black                 // CanvasText
        s.lineHeightIsNormal = true
        s.visibilitySpecified = true
        s.fontSize = defaultFontSize     // medium
        s.fontSizeKeyword = 4
        s.fontWeight = .regular
        s.fontWeightNumber = 400
        s.fontStyle = "normal"
        s.letterSpacing = 0   // normal
        s.wordSpacing = 0                // normal
        return s
    }()

    /// The initial value, as CSS text, of properties `copyProperty` has no field-level case for: `initial` / `unset` /
    /// IACVT apply it through the value parser, which writes every companion field exactly as an authored value would.
    private static let initialValueCSS: [String: String] = [
        "order": "0", "-webkit-order": "0", "object-fit": "fill", "object-position": "50% 50%",
        "transform-origin": "50% 50%", "-webkit-transform-origin": "50% 50%",
        "translate": "none", "rotate": "none", "scale": "none", "perspective": "none",
        "perspective-origin": "50% 50%", "transform-style": "flat", "backface-visibility": "visible",
        "-webkit-transform": "none", "clip-path": "none", "-webkit-clip-path": "none", "clip": "auto",
        "mask-image": "none", "-webkit-mask-image": "none", "mask": "none", "-webkit-mask": "none",
        "outline-width": "medium", "outline-style": "none", "outline-color": "currentcolor",
        "outline-offset": "0", "border-top-left-radius": "0", "border-top-right-radius": "0",
        "border-bottom-left-radius": "0", "border-bottom-right-radius": "0",
        "border-image": "none", "border-image-source": "none", "text-overflow": "clip",
        "isolation": "auto", "mix-blend-mode": "normal", "will-change": "auto", "contain": "none", "container-type": "normal", "container-name": "none",
        "content-visibility": "visible", "transition": "all 0s ease 0s", "animation": "none 0s ease 0s 1 normal none running",
        "flex-flow": "row nowrap", "justify-self": "auto", "justify-items": "legacy",
        "place-content": "normal", "place-items": "normal", "place-self": "auto",
        "table-layout": "auto", "border-collapse": "separate", "border-spacing": "0",
        "unicode-bidi": "normal", "writing-mode": "horizontal-tb", "column-count": "auto",
        "resize": "none", "touch-action": "auto", "scroll-snap-type": "none", "scroll-snap-align": "none", "scroll-snap-stop": "normal",
        "scroll-margin": "0", "scroll-padding": "auto", "scroll-margin-top": "0", "scroll-margin-right": "0",
        "scroll-margin-bottom": "0", "scroll-margin-left": "0", "scroll-padding-top": "auto", "scroll-padding-right": "auto",
        "scroll-padding-bottom": "auto", "scroll-padding-left": "auto",
        "overscroll-behavior": "auto", "text-decoration": "none", "background-blend-mode": "normal",
        "filter": "none", "-webkit-filter": "none", "backdrop-filter": "none", "-webkit-backdrop-filter": "none",
        "box-shadow": "none", "-webkit-box-shadow": "none", "vertical-align": "baseline",
        "-webkit-line-clamp": "none", "line-clamp": "none", "-webkit-box-orient": "horizontal",
    ]

    /// Cascade 4 §7.3.1 `initial` for one property.
    private static func applyInitialValue(_ property: String, to style: inout ResolvedStyle, parser: CSSValueParser?) {
        if copyProperty(property, from: initialValues, to: &style) { return }
        let physical = CSSValueParser.logicalToPhysical[property] ?? property
        if let parser, let css = initialValueCSS[physical] {
            _ = parser.apply(declaration: CSSDeclaration(property: physical, value: css, isImportant: false), to: &style)
        }
    }

    /// Variables 1 §2-§3: the **computed** custom properties of an element.
    ///
    /// `inherited` is the parent's map, whose values are already computed (no
    /// `var()` left in them), so a custom property that inherits is never
    /// re-resolved in the child's context. For each property this element
    /// declares, the winning declaration (the last one in cascade order) is
    /// computed here:
    ///
    ///   * `initial` is the **guaranteed-invalid value** (§2.1) — the name is
    ///     removed, so `var(--x, fb)` takes its fallback; `inherit`, `unset`,
    ///     `revert` and `revert-layer` take the parent's value (custom
    ///     properties inherit and the UA sets none);
    ///   * an empty value (`--x:;`) is valid and stays the empty string;
    ///   * a value with `var()` references is substituted. Declared properties
    ///     that reference each other — through a fallback too (§2.3) — form a
    ///     dependency graph; every property on a cycle is invalid at
    ///     computed-value time (§3.2), i.e. guaranteed-invalid, and so is one
    ///     whose substitution fails. Memory census fix (shared custom-property maps, part 2; storage only — the
    ///     computation is `computeCustomPropertiesUncached`): an element that declares custom properties got its own
    ///     copy of the whole inherited map (a retail site: 2 400–3 600 maps of ~9–12 KB = 20–40 MB), even when its
    ///     siblings declare exactly the same values under the same parent map. The result is a function of (parent map,
    ///     the element's custom declarations, the `@property` registry), so equal inputs now share one result storage
    ///     (`CustomPropertyMapIntern`). `HYDRADOM_CUSTOM_PROPS_INTERN=0` = a fresh map per element (A/B).
    ///
    /// Shared by content: the memo above keys on the parent map's *storage*, so equal content one level down was never
    /// shared — Tailwind v4 re-declares ~91 `--tw-*` on every element and pseudo-element, and a news site held 11 660
    /// maps (60 MB). Now (a) a result equal to the parent's map *is* the parent's storage
    /// (`computeCustomPropertiesUncached` writes only what differs: the common case costs a pointer copy), and (b) any
    /// other result is replaced by the one storage with the same content (`CustomPropertyMapIntern.canonical`: content
    /// hash + `==`), so equal maps anywhere in the document — and the memo's keys one level down — share.
    private func computeCustomProperties(
        _ declarations: [CSSDeclaration],
        inherited parentMap: [String: String]
    ) -> [String: String] {
        guard CustomPropertyMapIntern.enabled else {
            return computeCustomPropertiesUncached(declarations, inherited: parentMap)
        }
        var names: [String] = []
        var values: [String] = []
        for decl in declarations where decl.property.hasPrefix("--") {
            names.append(decl.property)
            values.append(decl.value)
        }
        guard !names.isEmpty else {
            // Nothing declared: the parent's storage, unless a registered
            // `inherits: false` property reset a value (then share by content).
            let result = computeCustomPropertiesUncached(declarations, inherited: parentMap)
            if CustomPropertyMapIntern.storageID(result) == CustomPropertyMapIntern.storageID(parentMap) { return result }
            return CustomPropertyMapIntern.shared.canonical(result)
        }
        let registry = CSSPropertyRegistry.shared.all
        let key = CustomPropertyMapIntern.Key(parent: CustomPropertyMapIntern.storageID(parentMap),
                                              registry: CustomPropertyMapIntern.storageID(registry),
                                              names: names, values: values)
        if let hit = CustomPropertyMapIntern.shared.lookup(key) { return hit }
        var result = computeCustomPropertiesUncached(declarations, inherited: parentMap)
        if CustomPropertyMapIntern.storageID(result) != CustomPropertyMapIntern.storageID(parentMap) {
            result = CustomPropertyMapIntern.shared.canonical(result)
        }
        CustomPropertyMapIntern.shared.store(key, result: result, parent: parentMap, registry: registry)
        return result
    }

    private func computeCustomPropertiesUncached(
        _ declarations: [CSSDeclaration],
        inherited parentMap: [String: String]
    ) -> [String: String] {
        // Properties & Values API 1 §2-§3: a registered property with `inherits: false` starts from its initial
        // value on every element, and one that is never declared anywhere has its initial value (it is not the
        // guaranteed-invalid value, so `var(--p, fallback)` does not take the fallback).
        let registry = CSSPropertyRegistry.shared.all
        var inherited = parentMap
        if !registry.isEmpty {
            // Style perf fix (shared custom-property maps, 2026-09-29): write only
            // what differs, so an element that declares nothing keeps its
            // parent's dictionary *storage* — one copy per element before
            // (every `@property` with `inherits: false`), and every
            // `inheritedValuesMatch` then compared two big maps entry by entry
            // instead of taking `==`'s same-storage fast path.
            for (name, reg) in registry where !reg.inherits || inherited[name] == nil {
                if !Self.sharedCustomPropertiesLegacy, inherited[name] == reg.initialValue { continue }
                inherited[name] = reg.initialValue
            }
        }
        var specified: [String: String] = [:]
        // Style perf fix (value traits): kind / traits instead of `hasPrefix` and
        // a trim per custom declaration per element.
        let fastScan = !CSSValueTraits.legacy
        var specifiedHasVar = Set<String>()
        var specifiedMaybeKeyword = Set<String>()
        for decl in declarations where fastScan ? decl.kind.contains(.custom) : decl.property.hasPrefix("--") {
            let name = Self.canonicalVariableName(decl.property)
            if fastScan, !decl.traits.contains(.mayNeedTrim) {
                specified[name] = decl.value
            } else {
                specified[name] = decl.value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if fastScan {
                if decl.traits.contains(.hasVar) { specifiedHasVar.insert(name) } else { specifiedHasVar.remove(name) }
                if decl.traits.contains(.maybeCSSWideKeyword) { specifiedMaybeKeyword.insert(name) } else { specifiedMaybeKeyword.remove(name) }
            }
        }
        guard !specified.isEmpty else { return inherited }
        /// `var(` in a specified value (`range(of:options:)` before the fix).
        /// Trimming never adds or removes a `var(`, so the declaration's trait holds.
        func hasVarCall(_ name: String, _ value: String) -> Bool {
            fastScan ? specifiedHasVar.contains(name) : value.range(of: "var(", options: .caseInsensitive) != nil
        }

        var result = inherited
        // Custom-property maps shared by content (2026-10-07): write only what
        // differs, so an element that re-declares its parent's values (Tailwind
        // v4's `*, ::before, ::after { --tw-*: … }` on every element) keeps the
        // inherited dictionary *storage* — a subscript write copies a shared
        // dictionary even when the value is the same. `HYDRADOM_CUSTOM_PROPS_INTERN=0`:
        // every write, as before.
        let writeChangedOnly = CustomPropertyMapIntern.enabled
        @inline(__always) func put(_ name: String, _ value: String?) {
            if writeChangedOnly, result[name] == value { return }
            result[name] = value
        }
        var pending: [String: String] = [:]
        for (name, value) in specified {
            // Only a possible CSS-wide keyword needs the lowercased copy.
            switch fastScan && !specifiedMaybeKeyword.contains(name) ? "" : value.lowercased() {
            case "initial":
                if let reg = registry[name] { put(name, reg.initialValue) } else { put(name, nil) }
            case "inherit":
                put(name, registry[name] != nil ? (parentMap[name] ?? registry[name]?.initialValue) : inherited[name])
            case "unset", "revert", "revert-layer":
                put(name, inherited[name])
            default:
                // A registered property whose value does not match its syntax
                // is invalid at computed-value time → its `unset` value.
                if let reg = registry[name], !hasVarCall(name, value),
                   !reg.accepts(value) {
                    put(name, inherited[name])
                    continue
                }
                if hasVarCall(name, value) {
                    pending[name] = value
                } else {
                    put(name, value)
                }
            }
        }
        guard !pending.isEmpty else { return result }

        // Only properties declared here *with* a `var()` can be on a cycle:
        // anything else they reference is already a final value.
        var edges: [String: [String]] = [:]
        for (name, value) in pending {
            edges[name] = Self.referencedVariables(in: value)
                .map { Self.canonicalVariableName($0) }
                .filter { pending[$0] != nil }
        }
        let cyclic = Self.namesOnCycles(edges)

        var done: [String: String?] = [:]
        func computed(_ name: String) -> String? {
            if let cached = done[name] { return cached }
            guard !cyclic.contains(name), let value = pending[name] else {
                done[name] = .some(nil)
                return nil
            }
            // Acyclic, so this recursion terminates.
            let substituted = Self.substituteVariables(in: value, lookup: { ref in
                let key = Self.canonicalVariableName(ref)
                return pending[key] != nil ? computed(key) : result[key]
            })?.trimmingCharacters(in: .whitespacesAndNewlines)
            done[name] = .some(substituted)
            return substituted
        }
        for name in pending.keys {
            let value = computed(name)
            if let reg = registry[name], value == nil || !reg.accepts(value!) {
                put(name, inherited[name])   // IACVT on a registered property → unset
            } else {
                put(name, value)
            }
        }
        return result
    }

    /// Whether `computeResolvedStyle` needs its `revert` origin snapshot: a
    /// value that may be (or, through `var()`, become) a CSS-wide keyword,
    /// `all`, an animation (its keyframe values go through the same path) or
    /// a form control (`applyControlTheme` compares against it).
    /// `HYDRADOM_STYLE_VALUE_SCAN_LEGACY=1`: always (as before).
    @inline(__always)
    private static func needsRevertOrigin(_ node: HNode, _ declarations: [CSSDeclaration]) -> Bool {
        if CSSValueTraits.legacy { return true }
        switch node.tagName {
        case "input", "button", "select", "textarea": return true
        default: break
        }
        if CSSAnimationTimeline.enabled, CSSAnimationTimeline.shared.hasRecords(for: node.id) { return true }
        for d in declarations where !d.traits.isDisjoint(with: [.maybeCSSWideKeyword, .hasVar])
            || !d.kind.isDisjoint(with: [.all, .animation]) { return true }
        return false
    }

    /// Pass membership of a declaration (style perf fix, value traits: the
    /// declaration's `kind` instead of property-string compares per element).
    @inline(__always)
    private static func isFontPassDeclaration(_ d: CSSDeclaration) -> Bool {
        CSSValueTraits.legacy ? (isFontSelectionProperty(d.property) || d.property == "all")
            : !d.kind.isDisjoint(with: [.fontSelection, .all])
    }

    @inline(__always)
    private static func isLineHeightPassDeclaration(_ d: CSSDeclaration) -> Bool {
        CSSValueTraits.legacy ? (d.property == "line-height" || d.property == "all")
            : !d.kind.isDisjoint(with: [.lineHeight, .all])
    }

    @inline(__always)
    private static func isMainPassDeclaration(_ d: CSSDeclaration) -> Bool {
        CSSValueTraits.legacy
            ? (!d.property.hasPrefix("--") && !isFontSelectionProperty(d.property) && d.property != "line-height")
            : d.kind.isDisjoint(with: [.custom, .fontSelection, .lineHeight])
    }

    /// The properties that select the element's font — cascaded together in
    /// pass 1, ahead of everything that can use `em` / `ch` / `ex`.
    private static func isFontSelectionProperty(_ property: String) -> Bool {
        switch property {
        case "font", "font-size", "font-family", "font-weight", "font-style": return true
        default: return false
        }
    }

    /// True when a declaration picked by `filter` uses a `ch` / `ex` length,
    /// directly or through a `var()` substitution.
    private func declarationsUseFontRelativeUnits(
        _ declarations: [CSSDeclaration],
        customProperties: [String: String],
        where filter: (String) -> Bool
    ) -> Bool {
        if !CSSValueTraits.legacy {
            // Style perf fix (value traits): the declaration's scan answers both
            // unit questions; only a `var()` value is substituted and scanned.
            for decl in declarations where !decl.kind.contains(.custom) && filter(decl.property) {
                if decl.traits.contains(.chOrEx) || decl.traits.contains(.capOrLh) { return true }
                if decl.traits.contains(.hasVar),
                   let substituted = Self.substituteVariables(in: decl.value, lookup: {
                       customProperties[Self.canonicalVariableName($0)]
                   }),
                   CSSValueTraits.scan(substituted).contains(.chOrEx) {
                    return true
                }
            }
            return false
        }
        for decl in declarations where !decl.property.hasPrefix("--") && filter(decl.property) {
            if FontMetrics.usesFontRelativeUnits(decl.value) || Self.usesCapOrLineHeightUnit(decl.value) { return true }   // cap
            if decl.value.range(of: "var(", options: .caseInsensitive) != nil,
               let substituted = Self.substituteVariables(in: decl.value, lookup: {
                   customProperties[Self.canonicalVariableName($0)]
               }),
               FontMetrics.usesFontRelativeUnits(substituted) {
                return true
            }
        }
        return false
    }

    /// Hands `parser` the `ch` / `ex` of `style`'s font at `size`; a font
    /// longhand the style has not set yet is taken from `fallback` (the parent,
    /// which is what the inheritance pass will copy in anyway).
    private static func lendFontRelativeUnits(of style: ResolvedStyle, fallback: ResolvedStyle,
                                              size: CGFloat, to parser: inout CSSValueParser) {
        let fontStyle = style.fontStyle ?? fallback.fontStyle
        let units = FontMetrics.relativeUnits(
            familyList: style.fontFamily ?? fallback.fontFamily,
            cssWeight: ResolvedStyle.cssFontWeightNumber(style.fontWeight ?? fallback.fontWeight),
            italic: fontStyle == "italic" || fontStyle == "oblique",
            size: size
        )
        parser.chAdvance = units.ch
        parser.exHeight = units.ex
        // `cap` from the same face.
        parser.capHeight = capHeightOfFace(
            familyList: style.fontFamily ?? fallback.fontFamily,
            cssWeight: ResolvedStyle.cssFontWeightNumber(style.fontWeight ?? fallback.fontWeight),
            italic: fontStyle == "italic" || fontStyle == "oblique",
            size: size)
    }

    /// Tarjan's strongly-connected components: every node that lies on a cycle
    /// of `edges` (an SCC of two or more nodes, or a node with a self-loop).
    static func namesOnCycles(_ edges: [String: [String]]) -> Set<String> {
        var index = 0
        var indices: [String: Int] = [:]
        var lowlink: [String: Int] = [:]
        var onStack: Set<String> = []
        var stack: [String] = []
        var cyclic: Set<String> = []

        func strongConnect(_ v: String) {
            indices[v] = index
            lowlink[v] = index
            index += 1
            stack.append(v)
            onStack.insert(v)
            for w in edges[v] ?? [] {
                if indices[w] == nil {
                    strongConnect(w)
                    lowlink[v] = min(lowlink[v]!, lowlink[w]!)
                } else if onStack.contains(w) {
                    lowlink[v] = min(lowlink[v]!, indices[w]!)
                }
            }
            if lowlink[v] == indices[v] {
                var component: [String] = []
                while let w = stack.popLast() {
                    onStack.remove(w)
                    component.append(w)
                    if w == v { break }
                }
                if component.count > 1 || (edges[v] ?? []).contains(v) {
                    cyclic.formUnion(component)
                }
            }
        }
        for v in edges.keys where indices[v] == nil {
            strongConnect(v)
        }
        return cyclic
    }

    /// `var()` substitution for the pseudo-element `content` paths, which want a
    /// string back: a failed substitution is marked with U+FFFD, which no
    /// `content` parser accepts.
    private func resolveCSSVariables(
        in value: String,
        variables: [String: String],
        visitedVariables: Set<String>
    ) -> String {
        Self.substituteVariables(in: value, lookup: { variables[Self.canonicalVariableName($0)] }) ?? "\u{FFFD}"
    }

    /// Variables 1 §3 `var()` substitution. Every `var(<custom-property-name>
    /// [, <fallback>]?)` in `value` is replaced by `lookup(name)`; when that is
    /// the guaranteed-invalid value (`nil`) the fallback — *everything* after the
    /// first top-level comma, which may itself be empty or contain `var()` — is
    /// substituted instead. Returns nil when a reference has neither, i.e. the
    /// whole value is invalid at computed-value time.
    ///
    /// Names are case-sensitive (§2: `--UP` and `--up` are different
    /// properties); the `var` function name is ASCII case-insensitive.
    static func substituteVariables(in value: String, lookup: (String) -> String?) -> String? {
        if !varSubstitutionLegacy {
            var bytes = value
            return bytes.withUTF8 { substituteVariablesUTF8($0, original: value, lookup: lookup) }
        }
        let chars = Array(value)
        var result = ""
        result.reserveCapacity(value.count)
        var i = 0
        while i < chars.count {
            if let call = Self.varCall(in: chars, at: i) {
                let name = String(chars[call.nameRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard name.hasPrefix("--") else { return nil }
                if let replacement = lookup(name) {
                    result += replacement
                } else if let fallbackRange = call.fallbackRange {
                    let fallback = String(chars[fallbackRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let replaced = substituteVariables(in: fallback, lookup: lookup) else { return nil }
                    result += replaced
                } else {
                    return nil
                }
                i = call.end
            } else {
                result.append(chars[i])
                i += 1
            }
        }
        return result
    }

    /// Every custom-property name referenced by a `var()` anywhere in `value`,
    /// fallbacks included (Variables 1 §2.3 adds an edge for those too).
    static func referencedVariables(in value: String) -> [String] {
        if !varSubstitutionLegacy {
            var bytes = value
            return bytes.withUTF8 { b in
                var names: [String] = []
                var i = 0
                while i < b.count {
                    if let call = varCallUTF8(in: b, at: i) {
                        names.append(trimmedString(b, call.nameRange))
                        if let fallbackRange = call.fallbackRange {
                            names.append(contentsOf: referencedVariables(in: String(decoding: UnsafeBufferPointer(rebasing: b[fallbackRange]), as: UTF8.self)))
                        }
                        i = call.end
                    } else {
                        i += 1
                    }
                }
                return names
            }
        }
        let chars = Array(value)
        var names: [String] = []
        var i = 0
        while i < chars.count {
            if let call = Self.varCall(in: chars, at: i) {
                names.append(String(chars[call.nameRange]).trimmingCharacters(in: .whitespacesAndNewlines))
                if let fallbackRange = call.fallbackRange {
                    names.append(contentsOf: referencedVariables(in: String(chars[fallbackRange])))
                }
                i = call.end
            } else {
                i += 1
            }
        }
        return names
    }

    // MARK: `var()` on UTF-8 bytes
    //
    // `substituteVariables` used to split every value into `[Character]` (grapheme breaking) and rebuild it one
    // `Character` at a time — 5–11 % of the style thread on a product site / search results page. Everything it looks
    // for (`var(`, parentheses, commas, quotes, backslashes) is ASCII, and in UTF-8 an ASCII byte never occurs inside a
    // multi-byte sequence, so the same scan runs on the bytes and copies the text between calls in runs. A byte ≥ 0x80
    // before `var(` counts as an identifier byte (CSS: non-ASCII code points are name code points).
    // `HYDRADOM_STYLE_VAR_SUBST_LEGACY=1` = the `Character` version (A/B).
    nonisolated(unsafe) static var varSubstitutionLegacy = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_VAR_SUBST_LEGACY"] == "1"

    private static func substituteVariablesUTF8(_ b: UnsafeBufferPointer<UInt8>, original: String,
                                                lookup: (String) -> String?) -> String? {
        var out: [UInt8] = []
        var i = 0
        var runStart = 0
        var any = false
        while i < b.count {
            // Cheap filter before the call parser: `v`/`V` only.
            guard b[i] | 0x20 == 0x76, let call = varCallUTF8(in: b, at: i) else { i += 1; continue }
            if !any { out.reserveCapacity(b.count + 16); any = true }
            out.append(contentsOf: UnsafeBufferPointer(rebasing: b[runStart..<i]))
            let name = trimmedString(b, call.nameRange)
            guard name.hasPrefix("--") else { return nil }
            if let replacement = lookup(name) {
                out.append(contentsOf: replacement.utf8)
            } else if let fallbackRange = call.fallbackRange {
                let fallback = trimmedString(b, fallbackRange)
                guard let replaced = substituteVariables(in: fallback, lookup: lookup) else { return nil }
                out.append(contentsOf: replaced.utf8)
            } else {
                return nil
            }
            i = call.end
            runStart = i
        }
        guard any else { return original }
        out.append(contentsOf: UnsafeBufferPointer(rebasing: b[runStart..<b.count]))
        return String(decoding: out, as: UTF8.self)
    }

    /// `String(bytes[range]).trimmingCharacters(in: .whitespacesAndNewlines)`,
    /// without Foundation when both ends are ASCII.
    private static func trimmedString(_ b: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> String {
        var lo = range.lowerBound, hi = range.upperBound
        func isSpace(_ c: UInt8) -> Bool { c == 0x20 || (c >= 0x09 && c <= 0x0D) }
        while lo < hi, isSpace(b[lo]) { lo += 1 }
        while hi > lo, isSpace(b[hi - 1]) { hi -= 1 }
        let s = String(decoding: UnsafeBufferPointer(rebasing: b[lo..<hi]), as: UTF8.self)
        if lo < hi, b[lo] >= 0x80 || b[hi - 1] >= 0x80 {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)   // Unicode white space at an end
        }
        return s
    }

    /// `varCall` on UTF-8 bytes (same grammar, byte indices).
    private static func varCallUTF8(in b: UnsafeBufferPointer<UInt8>, at i: Int)
        -> (nameRange: Range<Int>, fallbackRange: Range<Int>?, end: Int)? {
        guard i + 4 <= b.count,
              b[i] | 0x20 == 0x76, b[i + 1] | 0x20 == 0x61, b[i + 2] | 0x20 == 0x72, b[i + 3] == 0x28 else { return nil }
        if i > 0 {
            let prev = b[i - 1]
            let lower = prev | 0x20
            if (lower >= 0x61 && lower <= 0x7A) || (prev >= 0x30 && prev <= 0x39) || prev == 0x2D || prev == 0x5F
                || prev == 0x5C || prev >= 0x80 { return nil }
        }
        var depth = 1
        var j = i + 4
        var comma: Int?
        var quote: UInt8 = 0
        while j < b.count {
            let ch = b[j]
            if quote != 0 {
                if ch == 0x5C { j += 2; continue }
                if ch == quote { quote = 0 }
            } else if ch == 0x22 || ch == 0x27 {
                quote = ch
            } else if ch == 0x28 {
                depth += 1
            } else if ch == 0x29 {
                depth -= 1
                if depth == 0 {
                    let nameEnd = comma ?? j
                    return (i + 4..<nameEnd, comma.map { $0 + 1..<j }, j + 1)
                }
            } else if ch == 0x2C, depth == 1, comma == nil {
                comma = j
            }
            j += 1
        }
        return nil
    }

    /// A `var(` function token starting at `i` (not the tail of a longer
    /// identifier such as `somevar(`): the name's range, the fallback's range
    /// when a top-level comma is present (possibly empty), and the index just
    /// past the closing parenthesis. Nil when there is no call at `i` or it is
    /// never closed. Quoted strings are skipped when looking for the comma and
    /// the closing parenthesis.
    private static func varCall(in chars: [Character], at i: Int)
        -> (nameRange: Range<Int>, fallbackRange: Range<Int>?, end: Int)? {
        guard i + 4 <= chars.count,
              chars[i] == "v" || chars[i] == "V",
              chars[i + 1] == "a" || chars[i + 1] == "A",
              chars[i + 2] == "r" || chars[i + 2] == "R",
              chars[i + 3] == "(" else { return nil }
        if i > 0 {
            let prev = chars[i - 1]
            if prev.isLetter || prev.isNumber || prev == "-" || prev == "_" || prev == "\\" { return nil }
        }
        var depth = 1
        var j = i + 4
        var comma: Int?
        var quote: Character?
        while j < chars.count {
            let ch = chars[j]
            if let q = quote {
                if ch == "\\" { j += 2; continue }
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth == 0 {
                    let nameEnd = comma ?? j
                    return (i + 4..<nameEnd, comma.map { $0 + 1..<j }, j + 1)
                }
            } else if ch == ",", depth == 1, comma == nil {
                comma = j
            }
            j += 1
        }
        return nil
    }

    /// Custom property names are case-sensitive (Variables 1 §2), so the canonical form only drops surrounding white
    /// space. Static: the substitution closures no longer capture — and copy — the resolver; a name with no white space
    /// at either end (all of them in practice) is returned as is.
    private static func canonicalVariableName(_ key: String) -> String {
        if !CSSValueTraits.legacy, let first = key.utf8.first, let last = key.utf8.last,
           first > 0x20, first < 0x80, last > 0x20, last < 0x80 {
            return key
        }
        return key.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Memory census fix: one storage per distinct custom-property result (see `StyleResolver.computeCustomProperties`).
/// Two tables, both locked (sheets and nested documents may resolve on other threads), both cleared at every navigation
/// (`PageEngine.load`, the watch's `load`):
///
///   * the **memo** — (storage of the parent map, storage of the `@property`
///     registry, the element's custom declarations in order) → result. Each
///     entry keeps its parent and registry alive, so an address is never reused
///     while its key exists. Cleared at 2 048 entries.
///   * the **content table** (2026-10-07, "Custom-property maps shared by
///     content") — every distinct map the cascade produced, by content hash
///     (`Dictionary`'s own: names and values; a custom-property map is unordered
///     and no consumer enumerates it in order without sorting) and verified with
///     `==`, so equal maps share one storage wherever they occur in the tree.
///     It holds each map's storage object, so `purgeUnreferenced` can drop the
///     maps only the table still holds (the watch after every render and when it
///     releases its styles; the phone when the table doubles).
nonisolated final class CustomPropertyMapIntern: @unchecked Sendable {
    static let shared = CustomPropertyMapIntern()
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_CUSTOM_PROPS_INTERN"] != "0"

    struct Key: Hashable {
        let parent: UInt
        let registry: UInt
        let names: [String]
        let values: [String]
    }
    private struct Entry {
        let result: [String: String]
        let parent: [String: String]
        let registry: [String: CSSRegisteredProperty]
    }
    private var entries: [Key: Entry] = [:]
    /// Content hash → the storages of the distinct maps with that hash.
    private var buckets: [Int: [AnyObject]] = [:]
    private var mapCount = 0
    private var purgeAt = CustomPropertyMapIntern.minimumPurgeAt
    private static let minimumPurgeAt = 4096
    private let lock = NSLock()

    /// The dictionary's storage object (a native Swift dictionary is one reference).
    static func storageID<K, V>(_ d: [K: V]) -> UInt {
        unsafeBitCast(d, to: UInt.self)
    }

    /// A dictionary's storage as an object reference (and back): a native Swift
    /// dictionary is exactly one strong reference to its storage.
    @inline(__always) private static func object(_ map: [String: String]) -> AnyObject {
        unsafeBitCast(map, to: AnyObject.self)
    }
    @inline(__always) private static func map(_ object: AnyObject) -> [String: String] {
        unsafeBitCast(object, to: [String: String].self)
    }

    /// `isKnownUniquelyReferenced` answers for a dictionary storage held as
    /// `AnyObject` (checked once; when it does not, a purge clears the table).
    private static let uniquenessWorks: Bool = {
        guard MemoryLayout<[String: String]>.size == MemoryLayout<AnyObject>.size else { return false }
        var held: [String: String] = [:]
        held["--rn-probe-\(ProcessInfo.processInfo.processIdentifier)"] = "1"   // a heap storage, not a literal
        var objects = [object(held)]
        let sharedAnswer = withExtendedLifetime(held) { isKnownUniquelyReferenced(&objects[0]) }
        held = [:]
        let uniqueAnswer = isKnownUniquelyReferenced(&objects[0])
        return !sharedAnswer && uniqueAnswer
    }()

    func lookup(_ key: Key) -> [String: String]? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]?.result
    }

    func store(_ key: Key, result: [String: String], parent: [String: String],
               registry: [String: CSSRegisteredProperty]) {
        lock.lock(); defer { lock.unlock() }
        if entries.count >= 2048 { entries.removeAll(keepingCapacity: true) }
        entries[key] = Entry(result: result, parent: parent, registry: registry)
    }

    /// The one storage with `map`'s content: an equal map seen before, else
    /// `map` itself (recorded). The hash is taken outside the lock.
    func canonical(_ map: [String: String]) -> [String: String] {
        guard !map.isEmpty else { return map }
        let hash = map.hashValue
        lock.lock(); defer { lock.unlock() }
        if let bucket = buckets[hash] {
            for object in bucket {
                let existing = Self.map(object)
                if existing == map { return existing }
            }
        }
        if mapCount >= purgeAt {
            purgeLocked()
            purgeAt = max(Self.minimumPurgeAt, mapCount * 2)
        }
        buckets[hash, default: []].append(Self.object(map))
        mapCount += 1
        return map
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }
    /// Distinct maps in the content table (logs).
    var mapTableCount: Int { lock.lock(); defer { lock.unlock() }; return mapCount }

    /// Drops the maps only the tables hold (the memo is cleared: its entries
    /// hold results and parents). Returns the maps kept.
    @discardableResult
    func purgeUnreferenced() -> Int {
        lock.lock(); defer { lock.unlock() }
        purgeLocked()
        return mapCount
    }

    private func purgeLocked() {
        entries.removeAll()
        guard Self.uniquenessWorks else {
            buckets.removeAll()
            mapCount = 0
            return
        }
        var kept = 0
        for hash in Array(buckets.keys) {
            // Out of the table first: the bucket's buffer must be unique, or the
            // in-place access below would copy it (a retain of every element).
            guard var bucket = buckets.removeValue(forKey: hash) else { continue }
            var i = 0
            while i < bucket.count {
                if isKnownUniquelyReferenced(&bucket[i]) {
                    bucket.swapAt(i, bucket.count - 1)
                    bucket.removeLast()
                } else {
                    i += 1
                }
            }
            if !bucket.isEmpty {
                kept += bucket.count
                buckets[hash] = bucket
            }
        }
        mapCount = kept
    }

    /// A new document: drop the previous one's maps.
    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
        buckets.removeAll()
        mapCount = 0
        purgeAt = Self.minimumPurgeAt
    }
}
