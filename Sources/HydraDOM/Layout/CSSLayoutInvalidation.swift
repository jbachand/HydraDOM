import Foundation
import Synchronization
import CoreGraphics

// MARK: - Incremental relayout for forced layout flushes
//
// A CSSOM View read after a DOM/style write has to see the new layout (`PageEngine.flushLayoutForGeometryRead`). A full
// layout of www.a product site is ~1 s in Debug, so the flush lays out only the subtree of the nearest **layout
// boundary** above everything that changed and keeps every other box of the previous layout:
//
//  * Dirty nodes = the nodes the restyle recomputed (the mutated nodes, their
//    subtrees, and what sibling / `:has()` selectors reach). Their lowest
//    common ancestor is where relayout has to start; a dirty node's *own* box
//    may change, so the boundary is a strict ancestor of every dirty node.
//  * A boundary B is a box whose contents cannot move anything outside it as
//    long as its border-box size stays the same: an in-flow, block-level box
//    in a block container (not a flex/grid item or table part, not floated,
//    not absolutely positioned, not sticky) that establishes an independent
//    formatting context (BFC root — `overflow`, `flow-root`, … — or a flex,
//    grid or table container: floats and margins cannot cross its edges), and
//    whose used width cannot depend on its contents (a fixed `width`, or no
//    shrink-to-fit / flex / grid / table-cell / out-of-flow ancestor).
//  * B is laid out alone in a fresh engine with its parent's content width,
//    exactly as `layoutBlockContainer` would lay it out. The result is accepted
//    only if B's border box comes out the same size and nothing escaped it
//    (no absolutely positioned box whose containing block is outside B, no
//    fixed or sticky box); then B's subtree is moved onto B's old position and
//    merged into the previous layout. Otherwise the next boundary up is tried
//    (at most `maxAttempts`), and the caller falls back to a full layout.
//
// Quirks mode (percentage heights look through auto-height ancestors, Quirks
// §3.5) always takes the full path. `HYDRADOM_FLUSH_VERIFY=1` compares every
// incremental result with a full layout (`[FlushVerify]`).

extension CSSLayoutEngine {

    struct IncrementalRelayout {
        let result: LayoutResult
        /// What was laid out: `tag#id.class` of each relayout root, "clean"
        /// when no box can have moved, "transform-only".
        let boundaryLabel: String
        let attempts: Int
    }

    /// Result of `relayoutIncrementally`: the merged layout, or why the caller
    /// has to lay the document out in full.
    enum IncrementalOutcome {
        case done(IncrementalRelayout)
        case fallback(String)
    }

    /// - `styleDirty`: nodes whose computed style changed in a way layout reads
    ///   (`layoutStyleEqual`), and new nodes — their own box may change.
    /// - `contentDirty`: nodes whose in-flow children / text changed; their box
    ///   may change, but they can still be the boundary.
    /// - `newOutOfFlow`: absolutely / fixed positioned elements just inserted
    ///   (their parent's in-flow content did not change).
    /// - `visualDirty`: some `transform` changed — recompute transformed bounds.
    nonisolated static func relayoutIncrementally(
        root: HNode,
        styleMap: [UUID: ResolvedStyle],
        previousStyles: StyleMapSnapshotView,
        previous: LayoutResult,
        styleDirty: Set<UUID>,
        contentDirty: Set<UUID>,
        newOutOfFlow: Set<UUID>,
        visualDirty: Bool,
        viewport: CSSViewport,
        textMeasurer: TextMeasurer,
        quirksMode: Bool,
        limitedQuirksMode: Bool,
        maxAttempts: Int = 3,
        knownNodes: [UUID: HNode] = [:],
        detachedSinceBase: Set<UUID>? = nil,
        appendedTo: [UUID: [HNode]] = [:],
        memo: CSSLayoutMemo? = nil,
        memoFontGeneration: Int = 0
    ) -> IncrementalOutcome {
        if quirksMode { return .fallback("quirks") }
        var outcome: IncrementalOutcome = .fallback("no result")
        let done = DispatchSemaphore(value: 0)
        let stack = layoutStackSize
        // perf fix (flush cost): the job and its engines are main-actor classes,
        // so their deinit waits for the main actor — after the script that
        // forced this flush. `releaseInputs()` drops their references to the
        // caller's style map now; one kept until then made the next flush of
        // the same script copy the whole map (it edits the map in place).
        let job = IncrementalJob(root: root, styleMap: styleMap, previousStyles: previousStyles,
                                 viewport: viewport, textMeasurer: textMeasurer,
                                 limitedQuirksMode: limitedQuirksMode, acc: previous)
        job.knownNodes = knownNodes
        job.detachedSinceBase = detachedSinceBase
        job.appendedTo = appendedTo
        if CSSLayoutMemo.enabled, let memo, memo.compatible(viewport: CGSize(width: viewport.width, height: viewport.height),
                                                           fontGeneration: memoFontGeneration, quirks: false,
                                                           limitedQuirks: limitedQuirksMode) {
            job.memo = memo
        }
        let profSpawn: UInt64 = GeoProfile.enabled ? TaskClock.now() : 0
        let thread = Thread {
            let t0: UInt64 = GeoProfile.enabled ? TaskClock.now() : 0
            if GeoProfile.enabled { GeoProfile.shared.add("inc:threadSpawn", t0 &- profSpawn) }
            outcome = job.run(styleDirty: styleDirty, contentDirty: contentDirty,
                              newOutOfFlow: newOutOfFlow, visualDirty: visualDirty, maxAttempts: maxAttempts)
            if IncrementalJob.memoDebug {
                switch outcome {
                case .done(let r): job.reportMemoUse("done " + r.boundaryLabel)
                case .fallback(let why): job.reportMemoUse("fallback " + String(why.prefix(60)))
                }
            }
            if GeoProfile.enabled { GeoProfile.shared.add("inc:run(total)", TaskClock.now() &- t0) }
            job.releaseInputs()
            done.signal()
        }
        thread.stackSize = stack
        thread.qualityOfService = .userInteractive
        thread.name = "CSSLayoutEngine.incremental"
        thread.start()
        done.wait()
        return outcome
    }

    // MARK: Boundary rules

    fileprivate static func isFixedLength(width style: ResolvedStyle) -> Bool {
        style.width != nil && style.widthPercent == nil && style.widthCalcExpr == nil && style.widthSizing == nil
    }

    /// B's used width cannot depend on its contents.
    fileprivate static func widthIsContentIndependent(_ b: HNode, styleMap: [UUID: ResolvedStyle]) -> Bool {
        guard let bs = styleMap[b.id] else { return false }
        if isFixedLength(width: bs) { return true }
        var cur = b.parent
        while let a = cur, a.nodeType == .element {
            guard let s = styleMap[a.id] else { return false }
            // Anything but a block container above means B (or an ancestor) is a
            // flex / grid item, a table part or inside an inline / atomic box.
            switch s.display {
            case .block, .listItem: break
            default: return false
            }
            if s.cssFloat != .none { return isFixedLength(width: s) }
            if s.position == .absolute || s.position == .fixed { return isFixedLength(width: s) }
            if s.widthSizing != nil { return false }
            if isFixedLength(width: s) { return true }
            cur = a.parent
        }
        return true
    }

    fileprivate static func isOutOfFlow(_ s: ResolvedStyle) -> Bool {
        s.position == .absolute || s.position == .fixed
    }

    /// Both axes of an out-of-flow box are placed by insets (its static
    /// position — where it would sit in the flow — is never used).
    fileprivate static func hasInsetsOnBothAxes(_ s: ResolvedStyle) -> Bool {
        let h = s.left != nil || s.leftPercent != nil || s.right != nil || s.rightPercent != nil
        let v = s.top != nil || s.topPercent != nil || s.bottom != nil || s.bottomPercent != nil
        return (h && v) || s.insetCalc != nil
    }

    /// nil when in-flow box `b` can be relaid out alone (see the file comment), else why not.
    fileprivate func inFlowBoundaryRejection(_ b: HNode, previous: LayoutResult, styleMap: [UUID: ResolvedStyle],
                                             previousStyles: StyleMapSnapshotView) -> String? {
        guard b.nodeType == .element else { return "not-element" }
        guard previous.rects[b.id] != nil else { return "no-box" }
        guard let s = styleMap[b.id], let parent = b.parent, parent.nodeType == .element,
              let ps = styleMap[parent.id] else { return "no-parent" }
        if let tag = b.tagName, tag == "html" || tag == "body" { return "root" }
        switch s.display {
        case .block, .listItem, .flex, .grid, .table: break
        default: return "display"
        }
        guard s.position == .static || s.position == .relative else { return "position" }
        guard s.cssFloat == .none, !s.isSkippedContent else { return "float" }
        switch ps.display {
        case .block, .listItem: break
        default: return "parent-display"
        }
        if CSSLayoutEngine.replacedElements.contains(parent.tagName ?? "") { return "replaced-parent" }
        if !ps.paddingPercent.isEmpty { return "parent-%-padding" }
        let used = self.styleMap[b.id]?.style ?? s
        let independent = s.display == .flex || s.display == .grid || s.display == .table
            || establishesBlockFormattingContext(b, style: used)
        if !independent, let why = plainBlockBoundaryRejection(b, style: s, previous: previous,
                                                               styleMap: styleMap, previousStyles: previousStyles) {
            return why
        }
        if !Self.widthIsContentIndependent(b, styleMap: styleMap) { return "width-depends-on-content" }
        return nil
    }

    /// A block that is not a formatting-context root can still be a boundary
    /// when nothing can cross its edges: no float anywhere inside it (before or
    /// after), and no child margin that collapses through its top or bottom
    /// edge (CSS 2.2 §8.3.1) — a non-zero border/padding on that edge, or no
    /// in-flow child now and none in the previous layout.
    fileprivate func plainBlockBoundaryRejection(_ b: HNode, style s: ResolvedStyle, previous: LayoutResult,
                                                 styleMap: [UUID: ResolvedStyle],
                                                 previousStyles: StyleMapSnapshotView) -> String? {
        let topEdge = (s.border.topWidth ?? s.border.width) + s.padding.top + (s.paddingPercent.isEmpty ? 0 : 1)
        let bottomEdge = (s.border.bottomWidth ?? s.border.width) + s.padding.bottom + (s.paddingPercent.isEmpty ? 0 : 1)
        let fixedHeight = s.height != nil && s.heightPercent == nil && s.heightCalcExpr == nil
        var visited = 0
        var hasFloat = false
        func scan(_ n: HNode) {
            for c in n.flatTreeChildren where c.nodeType == .element {
                visited += 1
                if visited > 20_000 || hasFloat { return }
                if let st = styleMap[c.id], st.cssFloat != .none { hasFloat = true; return }
                if let o = previousStyles[c.id], o.cssFloat != .none { hasFloat = true; return }
                scan(c)
            }
        }
        scan(b)
        if hasFloat { return "float-inside" }
        if topEdge > 0 && (bottomEdge > 0 || fixedHeight) { return nil }
        // Margins can only escape through a child in normal flow.
        for c in b.flatTreeChildren {
            if c.nodeType == .text,
               !(c.textContent ?? "").allSatisfy({ $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" }) {
                return "margins-may-escape"
            }
            guard c.nodeType == .element, let st = styleMap[c.id] else { continue }
            if st.display == .none || Self.isOutOfFlow(st) { continue }
            return "margins-may-escape"
        }
        // …and there was none before either (its old content height is 0).
        if let old = previous.rects[b.id], !fixedHeight,
           old.height - topEdge - bottomEdge > 0.01 { return "had-content" }
        return nil
    }

    /// perf fix (flush cost): the page-wide fast-path flags of a lazily boxed
    /// pass (`beginLayoutPass(lazyBoxing:)`), for laying out `subtree` alone.
    /// They only skip work that is a no-op for a box without the feature
    /// (percentage margin/padding, intrinsic sizing keywords, skipped content),
    /// so taking them over the boxes this engine can lay out — the subtree,
    /// its generated boxes and markers — gives the same boxes as the
    /// document-wide flags a full layout computes.
    func pinPassFlags(forSubtree subtree: HNode) {
        var percentEdges = false
        var intrinsicSizing = false
        var skipped = false
        let store = PseudoElementStore.shared
        var stack = [subtree]
        var visited = 0
        while let n = stack.popLast() {
            visited += 1
            if visited > 400_000 { percentEdges = true; intrinsicSizing = true; skipped = true; break }
            if let boxed = styleMap[n.id] {
                if !boxed.style.paddingPercent.isEmpty || !boxed.style.marginPercent.isEmpty { percentEdges = true }
                if boxed.style.widthSizing != nil || boxed.style.minWidthSizing != nil
                    || boxed.style.maxWidthSizing != nil { intrinsicSizing = true }
                if boxed.style.skippedContentKind != 0 { skipped = true }
            }
            stack.append(contentsOf: n.flatTreeChildren)
            if n.nodeType == .element {
                let g = store.boxes(of: n.id)
                if let b = g.before { stack.append(b) }
                if let a = g.after { stack.append(a) }
                if let m = store.marker(of: n.id) { stack.append(m.node) }
            }
        }
        hasPercentEdges = percentEdges
        hasWidthDependentValues = percentEdges || intrinsicSizing
        hasSkippedContent = skipped
    }

    /// `HYDRADOM_GROWTH_LEGACY=1`: a boundary whose size changed always falls back (before 1b).
    /// `HYDRADOM_APPEND_LEGACY=1`: trailing in-flow children appended to a block always fall back (before 2026-10-15).
    nonisolated static let appendEnabled = ProcessInfo.processInfo.environment["HYDRADOM_APPEND_LEGACY"] == nil
    nonisolated static let growthEnabled = ProcessInfo.processInfo.environment["HYDRADOM_GROWTH_LEGACY"] == nil
    nonisolated static let profileBoundaryReasons = ProcessInfo.processInfo.environment["HYDRADOM_FLUSH_PROFILE"] != nil
    nonisolated static let docGrowthLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_INC_DOC_GROWTH_LEGACY"] == "1"
        if on { print("[IncDocGrowth] the document box does not grow with a boundary (HYDRADOM_INC_DOC_GROWTH_LEGACY=1)") }
        return on
    }()
    nonisolated static let docGrowthDebug = ProcessInfo.processInfo.environment["HYDRADOM_INC_DOC_GROWTH_DEBUG"] == "1"
    nonisolated static let chainDebug = ProcessInfo.processInfo.environment["HYDRADOM_FLUSH_CHAIN_DEBUG"] == "1"

    nonisolated static func label(_ n: HNode) -> String {
        var s = n.tagName ?? "?"
        if let id = n.attributes["id"], !id.isEmpty { s += "#" + id }
        if let c = n.attributes["class"]?.split(separator: " ").first { s += "." + c }
        return s
    }
}

struct RelayoutRejection: Error { let reason: String }

/// One incremental relayout: the running merged layout (`acc`) and the steps
/// that update it. Runs on the large-stack layout thread.
nonisolated private final class IncrementalJob {
    nonisolated static let detachedPruneLegacy = ProcessInfo.processInfo.environment["HYDRADOM_LAYOUT_DETACHED_PRUNE_LEGACY"] == "1"
    let root: HNode
    private(set) var styleMap: [UUID: ResolvedStyle]
    private(set) var previousStyles: StyleMapSnapshotView
    let viewport: CSSViewport
    let textMeasurer: TextMeasurer
    let limitedQuirksMode: Bool
    var acc: CSSLayoutEngine.LayoutResult
    var laidOut = 0
    var fixedAdditions = Set<UUID>()
    var collapsedAdditions: [UUID: CSSBorder] = [:]
    /// The subtrees `merge` replaced (disjoint), for `finish`.
    var relaidRoots: [HNode] = []
    /// Every box `merge` laid out (a detached candidate in here was re-inserted).
    var relaidIDs = Set<UUID>()
    /// Nodes the caller already holds (the flush's mutated and restyled
    /// nodes), so `paths(of:)` need not search the document for them.
    var knownNodes: [UUID: HNode] = [:]
    /// Every node that may have left the document since `acc` was laid out
    /// (the caller's record of removed subtrees); nil = unknown, `finish`
    /// then walks the document to find them.
    var detachedSinceBase: Set<UUID>?
    /// Why `trailingStaticOrigin` gave up (the fallback reason).
    var staticWhy = ""
    /// A boundary changed height and the boxes after it were moved: the transformed bounds are recomputed in full.
    var grew = false
    /// Parents whose child list only gained trailing children (the flush's record), see `placeAppended`.
    var appendedTo: [UUID: [HNode]] = [:]
    /// `gridParentMeasures` per grid item (grid item boundary fix): nil value = does not measure.
    var gridColumnQueryCache: [HNodeKey: String?] = [:]
    /// Subtree reuse (`CSSLayoutMemo`) for the engines this job lays out with; `memoDirty` is computed once, lazily.
    var memo: CSSLayoutMemo?
    private lazy var memoDirty: Set<UUID> = memo?.dirtySubtrees(root: root, styleMap: styleMap) ?? []

    init(root: HNode, styleMap: [UUID: ResolvedStyle], previousStyles: StyleMapSnapshotView,
         viewport: CSSViewport, textMeasurer: TextMeasurer, limitedQuirksMode: Bool,
         acc: CSSLayoutEngine.LayoutResult) {
        self.root = root
        self.styleMap = styleMap
        self.previousStyles = previousStyles
        self.viewport = viewport
        self.textMeasurer = textMeasurer
        self.limitedQuirksMode = limitedQuirksMode
        self.acc = acc
    }

    /// Drops the job's (and its engines') references to the style maps.
    func releaseInputs() {
        styleMap = [:]
        previousStyles = StyleMapSnapshotView([:])
        template?.styleMap.releaseStorage()
        template = nil
    }

    /// The first engine owns the pass's style map, the others share it. Each
    /// lays out a disjoint subtree, so the in-place width-dependent
    /// resolutions one makes are never read by another. perf fix (flush cost):
    /// the map boxes a style when it is first read (`BoxedStyleMap`), so a
    /// relayout of one subtree boxes that subtree instead of every style of
    /// the document; the engine that lays a subtree out takes the page-wide
    /// fast-path flags over that subtree (`pinPassFlags(forSubtree:)`).
    private var template: CSSLayoutEngine?

    /// `HYDRADOM_INC_MEMO_DEBUG=1`: the engines this job made, for one `[IncMemo]` line of their memo hits per job.
    nonisolated static let memoDebug = ProcessInfo.processInfo.environment["HYDRADOM_INC_MEMO_DEBUG"] == "1"
    var debugEngines: [CSSLayoutEngine] = []
    func reportMemoUse(_ label: String) {
        guard Self.memoDebug else { return }
        let hits = debugEngines.reduce(0) { $0 + $1.memoHits }, misses = debugEngines.reduce(0) { $0 + $1.memoMisses }
        let reused = debugEngines.reduce(0) { $0 + $1.memoReusedNodes }
        var why: [String: Int] = [:]
        for e in debugEngines { for (k, v) in e.memoMissWhy where !k.hasPrefix("_") { why[k, default: 0] += v } }
        let whyText = why.sorted { $0.value > $1.value }.prefix(4).map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        print("[IncMemo] miss-why \(whyText)")
        print("[IncMemo] \(label) engines=\(debugEngines.count) memo=\(memo != nil) hits=\(hits) misses=\(misses) reusedNodes=\(reused) memoDirty=\(memo != nil ? memoDirty.count : -1)")
        debugEngines.removeAll()
    }

    func freshEngine() -> CSSLayoutEngine {
        let engine = CSSLayoutEngine()
        if Self.memoDebug { debugEngines.append(engine) }
        if let t = template {
            engine.beginLayoutPass(styleMap: [:], viewport: viewport, textMeasurer: textMeasurer,
                                   quirksMode: false, limitedQuirksMode: limitedQuirksMode)
            engine.styleMap = t.styleMap
            engine.hasPercentEdges = t.hasPercentEdges
            engine.hasWidthDependentValues = t.hasWidthDependentValues
            engine.hasSkippedContent = t.hasSkippedContent
            if memo != nil {
                engine.memoUse = memo
                if CSSLayoutEngine.memoDirtyEagerLegacy { engine.memoDirty = memoDirty }
                else { engine.setLazyMemoDirty { [unowned self] in self.memoDirty } }
            }
            return engine
        }
        let profT0: UInt64 = GeoProfile.enabled ? TaskClock.now() : 0
        engine.beginLayoutPass(styleMap: styleMap, viewport: viewport, textMeasurer: textMeasurer,
                               quirksMode: false, limitedQuirksMode: limitedQuirksMode, lazyBoxing: true)
        let profT1: UInt64 = GeoProfile.enabled ? TaskClock.now() : 0
        engine.applyViewportOverflowPropagation(root: root)
        if GeoProfile.enabled {
            GeoProfile.shared.add("inc:template.beginLayoutPass", profT1 &- profT0)
            GeoProfile.shared.add("inc:template.viewportOverflow", TaskClock.now() &- profT1)
        }
        if memo != nil {
                engine.memoUse = memo
                if CSSLayoutEngine.memoDirtyEagerLegacy { engine.memoDirty = memoDirty }
                else { engine.setLazyMemoDirty { [unowned self] in self.memoDirty } }
            }
        template = engine
        return engine
    }

    /// Inside an `<svg>` (its geometry pass places it, possibly as
    /// `<foreignObject>` content).
    static func hasSVGAncestor(_ n: HNode) -> Bool {
        var cur = n.parent
        while let p = cur {
            if p.nodeType == .element, (p.tagName ?? "").lowercased() == "svg" { return true }
            cur = p.parent
        }
        return false
    }

    /// Paths (document … node) of the given nodes, by one walk of the tree.
    func paths(of ids: Set<UUID>) -> [UUID: [HNode]] {
        var out: [UUID: [HNode]] = [:]
        guard !ids.isEmpty else { return out }
        // perf fix (flush cost): a known node's path is its ancestor chain (a
        // node outside the document has none, as the walk below finds none).
        if !knownNodes.isEmpty, ids.allSatisfy({ knownNodes[$0] != nil }) {
            for id in ids {
                guard let n = knownNodes[id] else { continue }
                var chain = [n]
                while let p = chain[chain.count - 1].parent { chain.append(p) }
                if chain[chain.count - 1] == root { out[id] = chain.reversed() }
            }
            return out
        }
        var path: [HNode] = []
        var visited = 0
        func walk(_ n: HNode) {
            visited += 1
            if visited > 400_000 || out.count == ids.count { return }
            path.append(n)
            defer { path.removeLast() }
            if ids.contains(n.id) { out[n.id] = path }
            for c in n.flatTreeChildren { walk(c) }
        }
        walk(root)
        return out
    }

    /// `r` without the geometry of the boxes that left the document (`detachedSinceBase`, minus
    /// any a merge laid out again).
    func prunedDetached(_ r: CSSLayoutEngine.LayoutResult) -> CSSLayoutEngine.LayoutResult {
        guard !Self.detachedPruneLegacy, let detached = detachedSinceBase, !detached.isEmpty else { return r }
        var rects = r.rects, fragments = r.fragmentRects, paint = r.inlinePaintBoxes
        var runs = r.runFrames, visual = r.visualRects
        var removed = 0
        for id in detached where !relaidIDs.contains(id) {
            if rects.removeValue(forKey: id) != nil { removed += 1 }
            fragments.removeValue(forKey: id); paint.removeValue(forKey: id)
            runs.removeValue(forKey: id); visual.removeValue(forKey: id)
        }
        guard removed > 0 else { return r }
        return CSSLayoutEngine.LayoutResult(
            rects: rects, maxDepth: r.maxDepth, nodeCount: r.nodeCount,
            fixedNodeIDs: r.fixedNodeIDs, stickyConstraints: r.stickyConstraints,
            fragmentRects: fragments, inlinePaintBoxes: paint,
            runFrames: runs, visualRects: visual, collapsedBorders: r.collapsedBorders,
            trailingStaticCursors: r.trailingStaticCursors)
    }

    func run(styleDirty: Set<UUID>, contentDirty: Set<UUID>, newOutOfFlow: Set<UUID>,
             visualDirty: Bool, maxAttempts: Int) -> CSSLayoutEngine.IncrementalOutcome {
        let dirty = styleDirty.union(contentDirty).union(newOutOfFlow)
        let profPaths: UInt64 = GeoProfile.enabled ? TaskClock.now() : 0
        var runLap = profPaths
        func rlap(_ k: String) { if GeoProfile.enabled { let t = TaskClock.now(); GeoProfile.shared.add("inc:run." + k, t &- runLap); runLap = t } }
        // perf fix (incremental layout fallbacks): a change under an element
        // that generates no box before or after (`display: none`, e.g. a
        // `<style>` / `<script>` a script put in `<head>`) moves no box.
        let found = paths(of: dirty).filter { _, path in
            for a in path.dropLast() where a.nodeType == .element {
                if styleMap[a.id]?.display == CSSDisplay.none, previousStyles[a.id]?.display == CSSDisplay.none {
                    return false
                }
            }
            return true
        }
        if GeoProfile.enabled { GeoProfile.shared.add("inc:paths", TaskClock.now() &- profPaths) }
        if found.isEmpty && !visualDirty {
            // Nothing to lay out — but a removed subtree that moved no box (an empty portal holding
            // a fixed modal) still loses its geometry, or the renderer never removes its views.
            return .done(CSSLayoutEngine.IncrementalRelayout(result: prunedDetached(acc), boundaryLabel: "clean", attempts: 0))
        }
        // Out-of-flow roots: a new absolutely/fixed positioned element, or one
        // that stayed out of flow while its style changed. Its box moves
        // nothing in the flow; it is laid out alone against its containing block.
        var oofRoots: [(node: HNode, path: [HNode], isNew: Bool)] = []
        for (id, path) in found {
            guard let n = path.last, n.nodeType == .element, let now = styleMap[id],
                  CSSLayoutEngine.isOutOfFlow(now), now.display != .none,
                  !CSSLayoutEngine.replacedElements.contains(n.tagName ?? "") else { continue }
            if newOutOfFlow.contains(id) {
                // Only where its parent is rendered: a box inside a
                // `display: none` subtree or a replaced element gets none.
                guard let parent = n.parent, acc.rects[parent.id] != nil,
                      !CSSLayoutEngine.replacedElements.contains(parent.tagName ?? ""),
                      !CSSLayoutEngine.skipTags.contains(parent.tagName ?? "") else { continue }
                oofRoots.append((n, path, true))
            } else if styleDirty.contains(id), let before = previousStyles[id], before.position == now.position,
                      before.display != .none, acc.rects[id] != nil {
                oofRoots.append((n, path, false))
            }
        }
        rlap("oofRoots")
        // A root inside another root is covered by it.
        let allRoots = oofRoots
        oofRoots.removeAll { r in allRoots.contains { o in o.node != r.node && r.path.contains { $0 == o.node } } }
        func covered(_ path: [HNode]) -> Bool {
            oofRoots.contains { r in path.contains { $0 == r.node } }
        }
        var rest = found.filter { !covered($0.value) }
        var labels: [String] = []
        var attempts = 0
        // perf/flush: trailing in-flow children appended to a block (a survey / banner div at the end of `<body>`) are laid
        // out alone at the parent's trailing cursor and the ancestors' auto heights grow (no boundary above `<body>`).
        if !appendedTo.isEmpty, CSSLayoutEngine.appendEnabled {
            for (pid, kids) in appendedTo {
                guard !styleDirty.contains(pid), let ppath = found[pid], let p = ppath.last else { appendWhy = styleDirty.contains(pid) ? "parent-styleDirty" : "parent-not-found"; continue }
                let kidIDs = Set(kids.map(\.id))
                var ok = true
                var covers: [UUID] = []
                for (id, path) in rest {
                    if let idx = path.firstIndex(where: { $0 == p }) {
                        if idx == path.count - 1 || kidIDs.contains(path[idx + 1].id) { covers.append(id) } else { ok = false; break }
                    } else if let last = path.last, ppath.contains(where: { $0 == last }) {
                        ok = false; break   // an ancestor of the parent is dirty too
                    }
                }
                guard ok, !covers.isEmpty else { appendWhy = ok ? "no-covers" : "other-dirty"; continue }
                if placeAppended(p, kids, depth: ppath.count) {
                    for id in covers { rest.removeValue(forKey: id) }
                    labels.append("append(" + CSSLayoutEngine.label(p) + ")")
                } else if CSSLayoutEngine.profileBoundaryReasons {
                    labels.append("append-rejected(" + CSSLayoutEngine.label(p) + ":" + appendWhy + ")")
                }
            }
        }

        // The in-flow part: one boundary above everything else that changed —
        // perf fix (incremental layout fallbacks): or, when no ancestor of
        // their lowest common ancestor can be one (a `<main>` whose children's
        // margins may escape it, `<body>`, `<html>`), one per part below it:
        // the dirty paths split by the LCA's child they pass through, each part
        // placed the same way strictly below the LCA. Disjoint boundaries that
        // each keep their border-box size leave every box outside them as it
        // was, so they can be relaid one by one.
        rlap("append")
        var boundaries: [HNode] = []
        var flexBoundaries = Set<HNodeKey>()
        var reasons: [String] = []
        if !rest.isEmpty {
            let probe = freshEngine()
            var budget = maxAttempts * 4
            var flexBudget = CSSLayoutEngine.flexItemBoundaryAttempts
            // Time budget: a rejected boundary's layout is thrown away, and a news site's nested flex items spent
            // 240-340 ms on 6-7 boundaries where the whole document lays out in ~70 ms (a script's geometry read waits
            // for it). Past half of this document's last full layout, lay out in full.
            let timeBudget = IncrementalLayoutBudget.limitNs(documentID: root.id)
            let placeStart = DispatchTime.now().uptimeNanoseconds
            func overBudget() -> Bool {
                guard attempts > 0, let timeBudget else { return false }
                return DispatchTime.now().uptimeNanoseconds &- placeStart > timeBudget
            }
            func place(_ paths: [[HNode]], floor: Int) -> Bool {
                var lcaPath = paths[0]
                for p in paths.dropFirst() {
                    var k = 0
                    while k < lcaPath.count, k < p.count, lcaPath[k] == p[k] { k += 1 }
                    lcaPath.removeSubrange(k...)
                }
                guard lcaPath.count - 1 > floor else { return false }
                var tries = 0
                for depth in stride(from: lcaPath.count - 1, to: floor, by: -1) {
                    let b = lcaPath[depth]
                    if styleDirty.contains(b.id) { continue }
                    if overBudget() { reasons.append("time-budget"); return false }
                    guard b.nodeType == .element, let s = styleMap[b.id] else { continue }
                    // A replaced element's children are not rendered the same way
                    // on every path: let its container be the boundary.
                    if CSSLayoutEngine.replacedElements.contains(b.tagName ?? "") {
                        if reasons.count < 10 { reasons.append("\(CSSLayoutEngine.label(b)):replaced") }
                        continue
                    }
                    var done = false
                    if CSSLayoutEngine.isOutOfFlow(s) {
                        // An existing positioned box: nothing outside depends on its size.
                        guard acc.rects[b.id] != nil else {
                            if reasons.count < 10 { reasons.append("\(CSSLayoutEngine.label(b)):no-box") }
                            continue
                        }
                        attempts += 1; tries += 1; budget -= 1
                        switch relayoutPositioned(b, depth: depth, isNew: false, engineStyles: probe) {
                        case .success: done = true
                        case .failure(let why): if reasons.count < 10 { reasons.append("\(CSSLayoutEngine.label(b)):\(why.reason)") }
                        }
                    } else if let why = probe.inFlowBoundaryRejection(b, previous: acc, styleMap: styleMap,
                                                                      previousStyles: previousStyles) {
                        // Flex item boundary fix: a flex item whose container's algorithm cannot change, or a block no
                        // ancestor measures intrinsically (see the section at the end).
                        var flexDone = false
                        var why = why
                        if !CSSLayoutEngine.flexItemBoundaryLegacy, flexBudget > 0 {
                            if why == "parent-display" {
                                var ran = false
                                let parentIsGrid = b.parent.flatMap { styleMap[$0.id] }.map {
                                    $0.display == .grid || $0.display == .inlineGrid } ?? false
                                let attempt = parentIsGrid
                                    ? (CSSLayoutEngine.gridItemBoundaryLegacy
                                        ? .failure(RelayoutRejection(reason: "griditem-legacy"))
                                        : relayoutGridItem(b, depth: depth, probe: probe, ran: &ran))
                                    : relayoutFlexItem(b, depth: depth, probe: probe, ran: &ran)
                                switch attempt {
                                case .success: flexDone = true
                                case .failure(let f): why = f.reason
                                }
                                if ran { attempts += 1; flexBudget -= 1 }
                            } else if why == "width-depends-on-content", unobservedBlockCandidate(b, engine: probe) {
                                attempts += 1; flexBudget -= 1
                                // Above a flex / grid item a height change cannot be grown block-wise (`planGrowth`).
                                switch relayoutInFlow(b, depth: depth, allowGrowth: false) {
                                case .success: flexDone = true
                                case .failure(let f): why = "unobserved:" + f.reason
                                }
                            }
                        }
                        if flexDone { boundaries.append(b); flexBoundaries.insert(b.hkey); return true }
                        if reasons.count < 10 { reasons.append("\(CSSLayoutEngine.label(b)):\(why)") }
                        continue
                    } else {
                        attempts += 1; tries += 1; budget -= 1
                        switch relayoutInFlow(b, depth: depth) {
                        case .success: done = true
                        case .failure(let why): if reasons.count < 10 { reasons.append("\(CSSLayoutEngine.label(b)):\(why.reason)") }
                        }
                    }
                    if done { boundaries.append(b); return true }
                    if tries >= maxAttempts || budget <= 0 { return false }
                }
                // No boundary above the LCA: split below it.
                let lcaDepth = lcaPath.count - 1
                var parts: [HNodeKey: [[HNode]]] = [:]
                var order: [HNodeKey] = []
                for p in paths {
                    guard p.count > lcaDepth + 1 else { return false }   // a dirty node is the LCA itself
                    let key = p[lcaDepth + 1].hkey
                    if parts[key] == nil { order.append(key) }
                    parts[key, default: []].append(p)
                }
                guard order.count > 1 else { return false }
                if reasons.count < 10 { reasons.append("split@\(CSSLayoutEngine.label(lcaPath[lcaDepth]))x\(order.count)") }
                for key in order where !place(parts[key] ?? [], floor: lcaDepth) { return false }
                return true
            }
            guard place(Array(rest.values), floor: -1) else {
                if CSSLayoutEngine.chainDebug, let path = rest.values.first { dumpChain(path) }
                var dirtyLabels: [String] = []
                for (_, p) in rest.prefix(4) { if let n = p.last { dirtyLabels.append(CSSLayoutEngine.label(n)) } }
                return .fallback(reasons.joined(separator: ", ") + " dirty=\(rest.count)[" + dirtyLabels.joined(separator: " ") + "]" + (appendWhy.isEmpty ? "" : " append=\(appendWhy)"))
            }
            for b in boundaries {
                labels.append((flexBoundaries.contains(b.hkey) ? "flexitem:" : "") + CSSLayoutEngine.label(b))
            }
            // `HYDRADOM_FLUSH_PROFILE`: why the closer ancestors were not boundaries.
            if CSSLayoutEngine.profileBoundaryReasons, !reasons.isEmpty, !labels.isEmpty {
                labels[labels.count - 1] += "{" + reasons.prefix(5).joined(separator: ",") + "}"
            }
        }
        rlap("inflow")
        // Out-of-flow roots outside the boundary's subtree.
        let probe = template ?? freshEngine()
        rlap("probe")
        for r in oofRoots {
            if r.path.contains(where: { n in boundaries.contains { $0 == n } }) { continue }
            attempts += 1
            switch relayoutPositioned(r.node, depth: r.path.count - 1, isNew: r.isNew, engineStyles: probe) {
            case .success: labels.append(CSSLayoutEngine.label(r.node) + (r.isNew ? "(new)" : "(oof)"))
            case .failure(let why): return .fallback("oof \(CSSLayoutEngine.label(r.node)):\(why.reason)")
            }
        }
        rlap("oofLoop")
        if labels.isEmpty && !visualDirty {
            return .done(CSSLayoutEngine.IncrementalRelayout(result: acc, boundaryLabel: "clean", attempts: 0))
        }
        finish(visualDirty: visualDirty || grew)
        rlap("finish")
        return .done(CSSLayoutEngine.IncrementalRelayout(
            result: acc, boundaryLabel: labels.isEmpty ? "transform-only" : labels.joined(separator: "+"),
            attempts: attempts))
    }

    /// Transformed bounds for the whole document from the merged boxes, and
    /// the fixed-subtree / collapsed-border additions.
    ///
    /// perf fix (flush cost): when no transform changed (`visualDirty` false:
    /// no `transform` / individual-transform / perspective / used `preserve-3d`
    /// change and no mutation inside an inline svg), only the relaid subtrees
    /// can hold new svg geometry or transformed bounds — every other box kept
    /// its rect and its transform — so the svg content and `visualRects` are
    /// recomputed for those subtrees alone (`computeVisualRects(subtree:)` folds
    /// the ancestors' state), and boxes that left the document lose theirs, as
    /// the whole-document walk gives. A walk of the whole document read (and
    /// boxed) every style: the O(document) part of an incremental flush.
    func finish(visualDirty: Bool) {
        let profT0: UInt64 = GeoProfile.enabled ? TaskClock.now() : 0
        var profLap = profT0
        func lap(_ k: String) { if GeoProfile.enabled { let t = TaskClock.now(); GeoProfile.shared.add("inc:finish." + k, t &- profLap); profLap = t } }
        let engine = freshEngine()
        lap("freshEngine")
        // Inline SVG content geometry from the merged svg boxes (and any
        // changed shape attributes), before the transformed bounds.
        var rects = acc.rects, fragments = acc.fragmentRects
        var paintBoxes = acc.inlinePaintBoxes, runFrames = acc.runFrames
        // Boxes that left the document lose their geometry: `merge` clears only what its subtree holds *now*, so a
        // removed child's rects stayed and the renderer's patch (which finds removals by missing rects) never removed
        // its views — a social site's closed modal stayed painted over the feed. `HYDRADOM_LAYOUT_DETACHED_PRUNE_LEGACY=1` =
        // keep them (old behaviour).
        if !Self.detachedPruneLegacy, detachedSinceBase != nil || !relaidRoots.isEmpty {
            if let detached = detachedSinceBase {
                for id in detached where !relaidIDs.contains(id) {
                    rects.removeValue(forKey: id); fragments.removeValue(forKey: id)
                    paintBoxes.removeValue(forKey: id); runFrames.removeValue(forKey: id)
                }
            } else {
                var live = Set<UUID>(minimumCapacity: rects.count)
                var stack = [root]
                while let n = stack.popLast() {
                    live.insert(n.id)
                    stack.append(contentsOf: n.flatTreeChildren)
                    if n.nodeType == .element {
                        for c in PseudoElementStore.shared.flowChildren(of: n) where !n.flatTreeChildren.contains(where: { $0 == c }) {
                            stack.append(c)
                        }
                    }
                }
                for id in Array(rects.keys) where !live.contains(id) {
                    rects.removeValue(forKey: id); fragments.removeValue(forKey: id)
                    paintBoxes.removeValue(forKey: id); runFrames.removeValue(forKey: id)
                }
            }
        }
        lap("prune")
        let subtreesOnly = !visualDirty && !relaidRoots.isEmpty
            && !relaidRoots.contains(where: { Self.hasSVGAncestor($0) })
        for placeRoot in subtreesOnly ? relaidRoots : [root] {
            CSSLayoutEngine.placeSVGContent(root: placeRoot, documentRoot: root,
                                            style: { [styleMap] n in styleMap[n.id] },
                                            rects: &rects, fragmentRects: &fragments,
                                            inlinePaintBoxes: &paintBoxes, runFrames: &runFrames)
        }
        lap("svg")
        engine.results = rects
        if subtreesOnly {
            var visual = acc.visualRects
            if !visual.isEmpty {
                if let detached = detachedSinceBase {
                    // A candidate still in the document sits in a relaid
                    // subtree (it was inserted there): recomputed below.
                    for id in detached { visual.removeValue(forKey: id) }
                } else {
                    var live = Set<UUID>(minimumCapacity: rects.count)
                    var stack = [root]
                    while let n = stack.popLast() { live.insert(n.id); stack.append(contentsOf: n.flatTreeChildren) }
                    visual = visual.filter { live.contains($0.key) }
                }
                for r in relaidRoots {
                    var sub = [r]
                    while let n = sub.popLast() { visual.removeValue(forKey: n.id); sub.append(contentsOf: n.flatTreeChildren) }
                }
            }
            engine.visualRects = visual
            for r in relaidRoots { engine.computeVisualRects(subtree: r) }
        } else {
            engine.visualRects = [:]
            engine.computeVisualRects(root)
        }
        lap(subtreesOnly ? "visual(subtrees)" : "visual(document)")
        var collapsed = acc.collapsedBorders
        for (id, v) in collapsedAdditions { collapsed[id] = v }
        acc = CSSLayoutEngine.LayoutResult(
            rects: rects, maxDepth: acc.maxDepth, nodeCount: laidOut,
            fixedNodeIDs: acc.fixedNodeIDs.union(fixedAdditions), stickyConstraints: acc.stickyConstraints,
            fragmentRects: fragments, inlinePaintBoxes: paintBoxes,
            runFrames: runFrames, visualRects: engine.visualRects, collapsedBorders: collapsed,
            trailingStaticCursors: acc.trailingStaticCursors)
    }

    /// Replaces everything `subtree` owned in `acc` with `engine`'s results,
    /// moved by (dx, dy).
    func merge(_ engine: CSSLayoutEngine, subtree: HNode, dx: CGFloat, dy: CGFloat) {
        let profT0: UInt64 = GeoProfile.enabled ? TaskClock.now() : 0
        defer { if GeoProfile.enabled { GeoProfile.shared.add("inc:merge", TaskClock.now() &- profT0) } }
        func moved(_ r: CGRect) -> CGRect { (dx == 0 && dy == 0) ? r : r.offsetBy(dx: dx, dy: dy) }
        relaidRoots.append(subtree)
        var rects = acc.rects
        var fragments = acc.fragmentRects
        var paintBoxes = acc.inlinePaintBoxes
        var runFrames = acc.runFrames
        var trailing = acc.trailingStaticCursors
        var stack = [subtree]
        var visited = 0
        while let n = stack.popLast() {
            visited += 1
            if visited > 400_000 { break }
            rects.removeValue(forKey: n.id)
            fragments.removeValue(forKey: n.id)
            paintBoxes.removeValue(forKey: n.id)
            runFrames.removeValue(forKey: n.id)
            trailing.removeValue(forKey: n.id)
            stack.append(contentsOf: n.flatTreeChildren)
            if n.nodeType == .element {
                for c in PseudoElementStore.shared.flowChildren(of: n) where !n.flatTreeChildren.contains(where: { $0 == c }) {
                    stack.append(c)
                }
            }
        }
        relaidIDs.formUnion(engine.results.keys)
        for (id, r) in engine.results {
            let m = moved(r)
            // Same sanity rule as a full layout (`CSSLayoutEngine.saneLayoutRect`): saturate, never zero.
            rects[id] = CSSLayoutEngine.saneLayoutRect(m) ?? m
        }
        for (id, list) in engine.fragmentRects { fragments[id] = list.map(moved) }
        for (id, list) in engine.inlinePaintBoxes { paintBoxes[id] = list.map(moved) }
        for (id, r) in engine.runFrames { runFrames[id] = moved(r) }
        // Relative to each container's content box: unmoved by (dx, dy).
        for (id, c) in engine.trailingStaticCursors { trailing[id] = c }
        for (id, v) in engine.collapsedBorders { collapsedAdditions[id] = v }
        laidOut += engine.currentNodeCount
        acc = CSSLayoutEngine.LayoutResult(
            rects: rects, maxDepth: acc.maxDepth, nodeCount: acc.nodeCount,
            fixedNodeIDs: acc.fixedNodeIDs, stickyConstraints: acc.stickyConstraints,
            fragmentRects: fragments, inlinePaintBoxes: paintBoxes, runFrames: runFrames,
            visualRects: acc.visualRects, collapsedBorders: acc.collapsedBorders,
            trailingStaticCursors: trailing)
    }

    /// In-flow boundary `b`: laid out alone with its parent's content width,
    /// accepted when its border box keeps its size and nothing escaped it.
    func relayoutInFlow(_ b: HNode, depth: Int, allowGrowth: Bool = true) -> Result<Void, RelayoutRejection> {
        guard let old = acc.rects[b.id], let parent = b.parent,
              let parentRect = acc.rects[parent.id], let ps = styleMap[parent.id] else {
            return .failure(RelayoutRejection(reason: "no-parent-box"))
        }
        let profT0: UInt64 = GeoProfile.enabled ? TaskClock.now() : 0
        let engine = freshEngine()
        engine.pinPassFlags(forSubtree: b)
        if GeoProfile.enabled { GeoProfile.shared.add("inc:inflow.freshEngine+pin", TaskClock.now() &- profT0) }
        // The parent's content box, as `layoutBlockContainer` hands it down.
        let bl = ps.border.leftWidth ?? ps.border.width, br = ps.border.rightWidth ?? ps.border.width
        let bt = ps.border.topWidth ?? ps.border.width, bb = ps.border.bottomWidth ?? ps.border.width
        let contentWidth = max(0, parentRect.width - bl - br - ps.padding.left - ps.padding.right)
        let contentHeight = max(0, parentRect.height - bt - bb - ps.padding.top - ps.padding.bottom)
        let contentX = parentRect.minX + bl + ps.padding.left
        // Children's percentage heights: the parent's content height when it is definite.
        let definite = ps.height != nil && ps.heightPercent == nil && ps.heightCalcExpr == nil
        // An auto-height parent with `aspect-ratio` offers its ratio height as the
        // percentage base (`definiteContentHeight`), which this shortcut does not
        // rebuild: the full pass lays the child out.
        if !definite, ps.aspectRatio != nil, !CSSLayoutEngine.aspectPercentBaseLegacy {
            return .failure(RelayoutRejection(reason: "aspect-ratio-parent"))
        }
        engine.percentHeightBase = definite ? contentHeight : nil
        let profT1: UInt64 = GeoProfile.enabled ? TaskClock.now() : 0
        _ = engine.layoutNode(b, availableWidth: contentWidth,
                              parentContentOrigin: CGPoint(x: contentX, y: old.minY), depth: depth)
        if GeoProfile.enabled { GeoProfile.shared.add("inc:inflow.layoutNode", TaskClock.now() &- profT1) }
        guard engine.deferredAbsolutes.isEmpty, engine.fixedBoxes.isEmpty, engine.stickyBoxes.isEmpty,
              engine.fixedNodeIDs.isEmpty else { return .failure(RelayoutRejection(reason: "out-of-flow-escapes")) }
        guard let fresh = engine.results[b.id] else { return .failure(RelayoutRejection(reason: "no-fresh-box")) }
        var growth: GrowthPlan?
        let dh = fresh.height - old.height
        if abs(fresh.width - old.width) >= 0.01 || abs(dh) >= 0.01 {
            let sizeReason = "size \(Int(old.width))x\(Int(old.height))->\(Int(fresh.width))x\(Int(fresh.height))"
            // perf fix (flush layout, 1b): a boundary that only changed its height is accepted when everything
            // after it can be moved by the difference (`planGrowth`).
            guard abs(fresh.width - old.width) < 0.01, CSSLayoutEngine.growthEnabled, allowGrowth else {
                return .failure(RelayoutRejection(reason: sizeReason))
            }
            switch planGrowth(b, dh: dh, old: old) {
            case .success(let plan): growth = plan
            case .failure(let why): return .failure(RelayoutRejection(reason: sizeReason + "/" + why.reason))
            }
        }
        engine.centreButtonContents(b)
        engine.placeOutsideListMarkers()
        merge(engine, subtree: b, dx: old.minX - fresh.minX, dy: old.minY - fresh.minY)
        if let growth { applyGrowth(growth, dh: dh) }
        return .success(())
    }

    // MARK: Grow and shift (flush layout, 1b)

    struct GrowthPlan {
        /// Ancestors whose auto height changes by the delta, nearest first.
        var chain: [HNode] = []
        /// Every node whose boxes move down by the delta.
        var moved: [HNode] = []
        /// Sticky constraints whose container, flow box or scroll port moves or grows.
        var stickyUpdates: [UUID: LayoutStickyConstraint] = [:]
        /// Nodes outside `chain` whose trailing cursor grows too (the block an append went into, when its height is fixed).
        var extraCursorNodes: [HNode] = []
    }

    private lazy var documentHasFloat: Bool = styleMap.values.contains { $0.cssFloat != .none }

    private func isWhitespaceText(_ n: HNode) -> Bool {
        isHTMLWhitespaceOnly(n.textContent ?? "")
    }

    var appendWhy = ""

    /// `HYDRADOM_FLUSH_CHAIN_DEBUG=1`: the layout-relevant style of every box on a dirty path, for a fallback.
    func dumpChain(_ path: [HNode]) {
        var out = "[FlushChain]"
        for n in path where n.nodeType == .element {
            guard let s = styleMap[n.id] else { out += "\n  \(CSSLayoutEngine.label(n)) (no style)"; continue }
            func len(_ v: CGFloat?, _ pct: CGFloat?, _ calc: Bool, _ sizing: Any?) -> String {
                if let sizing { return "\(sizing)" }
                if calc { return "calc" }
                if let pct { return "\(Int(pct))%" }
                if let v { return "\(Int(v))px" }
                return "auto"
            }
            let r = acc.rects[n.id].map { "\(Int($0.width))x\(Int($0.height))" } ?? "-"
            out += "\n  \(CSSLayoutEngine.label(n)) \(s.display) pos=\(s.position) w=\(len(s.width, s.widthPercent, s.widthCalcExpr != nil, s.widthSizing))"
                + " h=\(len(s.height, s.heightPercent, s.heightCalcExpr != nil, nil)) minW=\(s.minWidth.map { "\(Int($0))" } ?? "auto")"
                + " flex=\(s.flexGrow)/\(s.flexShrink)/\(s.flexBasis) ov=\(s.overflow)/\(String(describing: s.overflowX)) self=\(s.alignSelf) box=\(r)"
        }
        print(out)
    }

    /// Trailing in-flow block children `kids` of block `p`, appended after everything `p` had: each is laid out alone at
    /// `p`'s trailing cursor (margins zero, so nothing collapses), then the auto heights of `p` and its ancestors grow by
    /// their total height and the boxes after `p` move (`planGrowth`). False (nothing changed) when anything about the
    /// parent, the previous content or a child cannot be placed that way; the caller then falls back as before.
    func placeAppended(_ p: HNode, _ kids: [HNode], depth: Int) -> Bool {
        func no(_ why: String) -> Bool { appendWhy = why; return false }
        guard let ps = styleMap[p.id], let rp = acc.rects[p.id] else { return no("no-parent-box") }
        guard let cursor0 = acc.trailingStaticCursors[p.id] else { return no("no-cursor") }
        switch ps.display {
        case .block, .listItem: break
        default: return no("parent-display")
        }
        guard ps.paddingPercent.isEmpty, !CSSLayoutEngine.replacedElements.contains(p.tagName ?? "") else { return no("parent-kind") }
        switch ps.whiteSpace {
        case .some(.pre), .some(.preWrap), .some(.breakSpaces): return no("pre")
        default: break
        }
        if documentHasFloat { return no("float") }
        // The last in-flow element before the appended ones: its bottom margin must be zero (it would collapse with ours).
        let kidIDs = Set(kids.map(\.id))
        var prevInFlow = false
        for c in PseudoElementStore.shared.flowChildren(of: p).reversed() {
            if kidIDs.contains(c.id) { continue }
            guard c.nodeType == .element, let st = styleMap[c.id] else {
                if c.nodeType == .text, !isWhitespaceText(c) { return no("text-before") }
                continue
            }
            if st.display == .none || CSSLayoutEngine.isOutOfFlow(st) { continue }
            if st.margin.bottom != 0 || !st.marginPercent.isEmpty || st.marginAutoBottom { return no("prev-margin") }
            prevInFlow = true
            break
        }
        guard prevInFlow else { return no("no-previous") }
        let bl = ps.border.leftWidth ?? ps.border.width, br = ps.border.rightWidth ?? ps.border.width
        let bt = ps.border.topWidth ?? ps.border.width, bb = ps.border.bottomWidth ?? ps.border.width
        let contentWidth = max(0, rp.width - bl - br - ps.padding.left - ps.padding.right)
        let contentHeight = max(0, rp.height - bt - bb - ps.padding.top - ps.padding.bottom)
        let contentX = rp.minX + bl + ps.padding.left
        let definite = ps.height != nil && ps.heightPercent == nil && ps.heightCalcExpr == nil
        // Same as `relayoutInFlow`: the ratio base is not rebuilt here.
        if !definite, ps.aspectRatio != nil, !CSSLayoutEngine.aspectPercentBaseLegacy { return no("aspect-ratio-parent") }
        var y = rp.minY + bt + ps.padding.top + cursor0
        var laid: [(engine: CSSLayoutEngine, kid: HNode)] = []
        var total: CGFloat = 0
        for kid in kids {
            switch kid.nodeType {
            case .comment: continue
            case .text:
                if isWhitespaceText(kid) { continue }
                return no("text")
            case .element: break
            default: return no("node")
            }
            guard let st = styleMap[kid.id] else { return no("unstyled") }
            if st.display == .none { continue }
            if CSSLayoutEngine.isOutOfFlow(st) { continue }   // placed by its own positioned layout
            switch st.display {
            case .block, .flex, .grid: break
            default: return no("kid-display")
            }
            guard st.position == .static || st.position == .relative, st.cssFloat == .none, !st.isSkippedContent,
                  !CSSLayoutEngine.replacedElements.contains(kid.tagName ?? "") else { return no("kid-kind") }
            guard st.margin.top == 0, st.margin.bottom == 0, st.marginPercent.isEmpty, !st.marginAutoTop, !st.marginAutoBottom else { return no("kid-margin") }
            let engine = freshEngine()
            let independent = st.display != .block || engine.establishesBlockFormattingContext(kid, style: styleMap[kid.id] ?? st)
            if !independent,
               let why = engine.plainBlockBoundaryRejection(kid, style: st, previous: acc, styleMap: styleMap, previousStyles: previousStyles) {
                return no(why)
            }
            engine.pinPassFlags(forSubtree: kid)
            engine.percentHeightBase = definite ? contentHeight : nil
            _ = engine.layoutNode(kid, availableWidth: contentWidth, parentContentOrigin: CGPoint(x: contentX, y: y), depth: depth)
            guard engine.deferredAbsolutes.isEmpty, engine.fixedBoxes.isEmpty, engine.stickyBoxes.isEmpty,
                  engine.fixedNodeIDs.isEmpty else { return no("escapes") }
            guard let fresh = engine.results[kid.id] else { return no("no-box") }
            guard abs(fresh.minY - y) < 0.01, abs(fresh.minX - contentX) < 0.01 else { return no("origin") }
            engine.centreButtonContents(kid)
            engine.placeOutsideListMarkers()
            laid.append((engine, kid))
            total += fresh.height
            y += fresh.height
        }
        guard !laid.isEmpty else { return no("nothing") }
        var plan: GrowthPlan?
        if abs(total) >= 0.01 {
            guard CSSLayoutEngine.growthEnabled, let lastKid = laid.last?.kid else { return no("growth-off") }
            switch planGrowth(lastKid, dh: total, old: CGRect(x: contentX, y: y - total, width: contentWidth, height: max(total, 1))) {
            case .success(let pl): plan = pl
            case .failure(let why): return no("g:" + why.reason)
            }
        }
        for (engine, kid) in laid { merge(engine, subtree: kid, dx: 0, dy: 0) }
        if var plan {
            plan.extraCursorNodes = [p]
            applyGrowth(plan, dh: total)
        }
        return true
    }

    /// `b` (already relaid alone) came out `dh` taller (or shorter). Nothing outside it may depend on where it
    /// ends except the document-order boxes after it in plain block flow and the auto heights of the block
    /// ancestors; those are translated / resized instead of relaid. Conservative: any float in the document,
    /// sticky box after it, absolute box without insets on both axes, text between blocks, a flex / grid / table
    /// / positioned ancestor, a bounded or content-dependent ancestor height, or an empty block ends in a
    /// rejection (the next boundary up, then the full layout).
    func planGrowth(_ b: HNode, dh: CGFloat, old: CGRect) -> Result<GrowthPlan, RelayoutRejection> {
        func no(_ why: String) -> Result<GrowthPlan, RelayoutRejection> { .failure(RelayoutRejection(reason: why)) }
        if documentHasFloat { return no("g-float") }
        if old.height < 0.5 || old.height + dh < 0.5 { return no("g-empty") }
        var plan = GrowthPlan()
        var x = b
        let store = PseudoElementStore.shared
        while let a = x.parent, a.nodeType == .element {
            guard let sa = styleMap[a.id], let ra = acc.rects[a.id] else { return no("g-nobox") }
            switch sa.display {
            case .block, .listItem: break
            default: return no("g-display(\(CSSLayoutEngine.label(a)))")
            }
            guard sa.position == .static, !sa.establishesFixedContainingBlock, sa.cssFloat == .none,
                  !sa.isSkippedContent, !CSSLayoutEngine.replacedElements.contains(a.tagName ?? ""),
                  sa.paddingPercent.isEmpty else { return no("g-kind(\(CSSLayoutEngine.label(a)))") }
            switch sa.whiteSpace {
            case .some(.pre), .some(.preWrap), .some(.breakSpaces): return no("g-pre")
            default: break
            }
            // Boxes after x in a's flow.
            let flow = store.flowChildren(of: a)
            guard let index = flow.firstIndex(where: { $0 == x }) else { return no("g-notinflow") }
            for n in flow[(index + 1)...] {
                switch n.nodeType {
                case .comment: continue
                case .text:
                    if isWhitespaceText(n) { continue }
                    return no("g-text")
                case .element: break
                default: return no("g-node")
                }
                if let r = collectMoved(n, into: &plan.moved) { return no(r) }
            }
            let heightAuto = sa.height == nil && sa.heightPercent == nil && sa.heightCalcExpr == nil
                && sa.heightSizing == nil && sa.aspectRatio == nil
            if !heightAuto { break }   // a's size is fixed: it absorbs the change
            guard sa.maxHeight == nil, sa.maxHeightPercent == nil, sa.maxHeightCalcExpr == nil,
                  sa.minHeightPercent == nil, sa.minHeightCalcExpr == nil else { return no("g-minmax") }
            if let minH = sa.minHeight, minH > 0 {
                let vert = sa.padding.top + sa.padding.bottom
                    + (sa.border.topWidth ?? sa.border.width) + (sa.border.bottomWidth ?? sa.border.width)
                let minBB = minH + (sa.boxSizing == .borderBox ? 0 : vert)
                if ra.height <= minBB + 0.5 || ra.height + dh <= minBB + 0.5 { return no("g-minheight") }
            }
            plan.chain.append(a)
            x = a
        }
        // The document box is an auto-height block around the root element's margin box (`layoutBlockContainer`
        // with no style): it grows with it. Without this its rect kept the old height after every growth
        // (stream verify: only the document's rect differed). `HYDRADOM_INC_DOC_GROWTH_LEGACY=1` = not grown.
        if !CSSLayoutEngine.docGrowthLegacy, x.nodeType == .element, let d = x.parent, d.nodeType == .document,
           acc.rects[d.id] != nil {   // the walk reached the root element (a fixed-height ancestor stops it lower)
            let flow = store.flowChildren(of: d)
            if let index = flow.firstIndex(where: { $0 == x }),
               flow[(index + 1)...].allSatisfy({ $0.nodeType == .comment || ($0.nodeType == .text && isWhitespaceText($0)) }) {
                plan.chain.append(d)
                if CSSLayoutEngine.docGrowthDebug { print("[IncDocGrowth] document grows by \(dh)") }
            }
        }
        // A sticky box's constraint rectangles hold document coordinates and its container's size.
        if !acc.stickyConstraints.isEmpty {
            let chainIDs = Set(plan.chain.map(\.id)), movedIDs = Set(plan.moved.map(\.id))
            let found = paths(of: Set(acc.stickyConstraints.keys))
            for (id, c) in acc.stickyConstraints {
                guard let path = found[id], path.count >= 2 else { return no("g-sticky-missing") }
                let parent = path[path.count - 2]
                let inChain = chainIDs.contains(parent.id), parentMoved = movedIDs.contains(parent.id)
                let selfMoved = movedIDs.contains(id)
                let portMoved = c.scrollerID.map { chainIDs.contains($0) || movedIDs.contains($0) } ?? false
                if !inChain && !parentMoved && !selfMoved && !portMoved { continue }
                if c.scrollerID != nil { return no("g-sticky-scroller") }
                switch styleMap[parent.id]?.display {
                case .some(.block), .some(.listItem), .some(.flex), .some(.grid): break
                default: return no("g-sticky-parent")
                }
                let new = c.adjusted(flowDY: selfMoved ? dh : 0, containerDY: parentMoved ? dh : 0,
                                     containerGrowth: inChain ? dh : 0, scrollportDY: 0)
                if new.stickyOffset(scroll: .zero) != c.layoutOffset { return no("g-sticky-offset") }
                plan.stickyUpdates[id] = new
            }
        }
        return .success(plan)
    }

    /// Collects `n` and its subtree for translation. Returns a rejection reason when something in it does not
    /// move with the flow.
    private func collectMoved(_ root: HNode, into out: inout [HNode]) -> String? {
        var stack: [(HNode, Bool, Bool)] = [(root, false, false)]   // node, positioned ancestor in region, fixed-CB ancestor in region
        let store = PseudoElementStore.shared
        var visited = 0
        while let (n, insidePositioned, insideFixedCB) = stack.popLast() {
            visited += 1
            if visited > 60_000 { return "g-big" }
            var positioned = insidePositioned, fixedCB = insideFixedCB
            if n.nodeType == .element {
                guard let st = styleMap[n.id] else { out.append(n); continue }
                if st.display == .none { continue }   // no boxes below
                switch st.position {
                case .sticky: return "g-sticky-after"
                case .fixed:
                    if !fixedCB {
                        guard CSSLayoutEngine.hasInsetsOnBothAxes(st) else { return "g-fixed-static" }
                        continue   // placed against the viewport: not moved (nor its subtree)
                    }
                case .absolute:
                    if !positioned {
                        guard CSSLayoutEngine.hasInsetsOnBothAxes(st) else { return "g-abs-static" }
                        continue   // placed against a containing block outside the moved region
                    }
                default: break
                }
                if st.position != .static { positioned = true }
                if st.establishesFixedContainingBlock { positioned = true; fixedCB = true }
            }
            out.append(n)
            for c in store.flowChildren(of: n) { stack.append((c, positioned, fixedCB)) }
            if n.nodeType == .element {
                // flatTree children not in the flow list (e.g. display: contents) are covered by flowChildren
            }
        }
        return nil
    }

    func applyGrowth(_ plan: GrowthPlan, dh: CGFloat) {
        grew = true
        var rects = acc.rects, fragments = acc.fragmentRects, paintBoxes = acc.inlinePaintBoxes
        var runFrames = acc.runFrames, trailing = acc.trailingStaticCursors
        func shift(_ r: CGRect) -> CGRect { r.offsetBy(dx: 0, dy: dh) }
        for n in plan.moved {
            if let r = rects[n.id] { rects[n.id] = shift(r) }
            if let l = fragments[n.id] { fragments[n.id] = l.map(shift) }
            if let l = paintBoxes[n.id] { paintBoxes[n.id] = l.map(shift) }
            if let r = runFrames[n.id] { runFrames[n.id] = shift(r) }
        }
        for a in plan.chain {
            if var r = rects[a.id] { r.size.height += dh; rects[a.id] = r }
            if let c = trailing[a.id] { trailing[a.id] = c + dh }
        }
        for a in plan.extraCursorNodes where !plan.chain.contains(where: { $0 == a }) {
            if let c = trailing[a.id] { trailing[a.id] = c + dh }
        }
        var sticky = acc.stickyConstraints
        for (id, c) in plan.stickyUpdates { sticky[id] = c }
        acc = CSSLayoutEngine.LayoutResult(
            rects: rects, maxDepth: acc.maxDepth, nodeCount: acc.nodeCount,
            fixedNodeIDs: acc.fixedNodeIDs, stickyConstraints: sticky,
            fragmentRects: fragments, inlinePaintBoxes: paintBoxes, runFrames: runFrames,
            visualRects: acc.visualRects, collapsedBorders: acc.collapsedBorders,
            trailingStaticCursors: trailing)
    }

    /// perf fix (incremental layout fallbacks): the static position of a new
    /// out-of-flow `r` whose parent's in-flow content did not change, when `r`
    /// comes after all of it — every later flow child is out of flow, `display:
    /// none` or white space, and (for an inline-level `r`) nothing in flow
    /// shares its inline run. Then `layoutBlockContainer` would put it where
    /// its cursor ended (a run with no line box: shifted by the empty line's
    /// `text-align` offset). Nil when that cannot be read off the last layout.
    func trailingStaticOrigin(of r: HNode, probe: CSSLayoutEngine) -> CGPoint? {
        guard let p = r.parent, p.nodeType == .element, let pr = acc.rects[p.id],
              let pb = probe.styleMap[p.id] else { staticWhy = "no-parent"; return nil }
        let ps = pb.style
        switch ps.display {
        case .block, .listItem: break
        default: staticWhy = "parent-\(ps.display)"; return nil
        }
        let flow0 = PseudoElementStore.shared.flowChildren(of: p)
        func noBox0(_ n: HNode) -> Bool {
            switch n.nodeType {
            case .comment: return true
            case .text:
                if ps.whiteSpace == .pre || ps.whiteSpace == .preWrap || ps.whiteSpace == .breakSpaces { return false }
                return isHTMLWhitespaceOnly(n.textContent ?? "")
            case .element:
                guard let st = probe.styleMap[n.id]?.style else { return false }
                return st.display == .none || CSSLayoutEngine.isOutOfFlow(st)
            default: return false
            }
        }
        if CSSLayoutEngine.isOutOfFlow(ps), ps.paddingPercent.isEmpty,
           !CSSLayoutEngine.replacedElements.contains(p.tagName ?? "") {
            // A positioned block (`layoutPositionedChild`) places its block-level
            // out-of-flow children at its content-box origin wherever they sit;
            // an inline-level one there too when nothing in flow comes before
            // it (the first line's start) and the line is start-aligned.
            let bl = ps.border.leftWidth ?? ps.border.width, br = ps.border.rightWidth ?? ps.border.width
            let bt = ps.border.topWidth ?? ps.border.width
            if isChildInline(r, styleMap: probe.styleMap) {
                guard let index = flow0.firstIndex(where: { $0 == r }),
                      flow0[..<index].allSatisfy(noBox0),
                      probe.emptyLineStaticOffset(pb, contentWidth: max(0, pr.width - bl - br
                        - ps.padding.left - ps.padding.right)) == 0 else {
                    staticWhy = "positioned-parent-inline"; return nil
                }
            }
            return CGPoint(x: pr.minX + bl + ps.padding.left, y: pr.minY + bt + ps.padding.top)
        }
        guard let cursor = acc.trailingStaticCursors[p.id] else { staticWhy = "no-cursor:\(CSSLayoutEngine.label(p)):\(ps.position)"; return nil }
        if CSSLayoutEngine.replacedElements.contains(p.tagName ?? "") || !ps.paddingPercent.isEmpty {
            staticWhy = "parent-kind"; return nil
        }
        let flow = PseudoElementStore.shared.flowChildren(of: p)
        guard let index = flow.firstIndex(where: { $0 == r }) else { staticWhy = "not-in-flow-list"; return nil }
        func outOfFlowOrNone(_ n: HNode) -> Bool {
            guard let st = probe.styleMap[n.id]?.style else { return false }
            return st.display == .none || CSSLayoutEngine.isOutOfFlow(st)
        }
        func noBox(_ n: HNode) -> Bool {
            switch n.nodeType {
            case .comment: return true
            case .text:
                if ps.whiteSpace == .pre || ps.whiteSpace == .preWrap || ps.whiteSpace == .breakSpaces { return false }
                return isHTMLWhitespaceOnly(n.textContent ?? "")
            case .element: return outOfFlowOrNone(n)
            default: return false
            }
        }
        for n in flow[(index + 1)...] where !noBox(n) { staticWhy = "not-trailing"; return nil }
        let inline = isChildInline(r, styleMap: probe.styleMap)
        if inline {
            // Nothing in flow before it in the same inline run.
            var i = index - 1
            while i >= 0 {
                let n = flow[i]
                if n.nodeType == .element, !outOfFlowOrNone(n), !isChildInline(n, styleMap: probe.styleMap) { break }
                if !noBox(n) { staticWhy = "shares-run"; return nil }
                i -= 1
            }
        }
        let bl = ps.border.leftWidth ?? ps.border.width, br = ps.border.rightWidth ?? ps.border.width
        let bt = ps.border.topWidth ?? ps.border.width
        let contentX = pr.minX + bl + ps.padding.left
        let contentWidth = max(0, pr.width - bl - br - ps.padding.left - ps.padding.right)
        let x = contentX + (inline ? probe.emptyLineStaticOffset(pb, contentWidth: contentWidth) : 0)
        return CGPoint(x: x, y: pr.minY + bt + ps.padding.top + cursor)
    }

    /// Absolutely / fixed positioned `r`: laid out against its containing block
    /// (the padding box of the nearest positioned ancestor, the viewport for
    /// the initial one and for `fixed`). An existing box keeps its static
    /// position (read back off its previous box); a new one must be placed by
    /// insets on both axes.
    func relayoutPositioned(_ r: HNode, depth: Int, isNew: Bool,
                            engineStyles probe: CSSLayoutEngine) -> Result<Void, RelayoutRejection> {
        guard let style = probe.styleMap[r.id]?.style else { return .failure(RelayoutRejection(reason: "no-style")) }
        let fixed = style.position == .fixed
        let viewportRect = CGRect(x: 0, y: 0, width: viewport.width, height: viewport.height)
        var cbOrigin = CGPoint.zero
        var cbSize = viewportRect.size
        var cbFrame = viewportRect
        var cur = r.parent
        var inFixedCB = false
        while let a = cur, a.nodeType == .element {
            if let s = probe.styleMap[a.id]?.style,
               fixed ? s.establishesFixedContainingBlock : probe.establishesAbsoluteContainingBlock(s) {
                switch s.display {
                case .block, .listItem, .flex, .inlineBlock, .inlineFlex, .table: break
                default: return .failure(RelayoutRejection(reason: "cb-display"))
                }
                guard let ar = acc.rects[a.id] else { return .failure(RelayoutRejection(reason: "cb-no-box")) }
                let bl = s.border.leftWidth ?? s.border.width, br = s.border.rightWidth ?? s.border.width
                let bt = s.border.topWidth ?? s.border.width, bb = s.border.bottomWidth ?? s.border.width
                cbOrigin = CGPoint(x: ar.minX + bl, y: ar.minY + bt)
                cbSize = CGSize(width: max(0, ar.width - bl - br), height: max(0, ar.height - bt - bb))
                cbFrame = ar
                inFixedCB = fixed
                break
            }
            cur = a.parent
        }
        _ = inFixedCB
        var staticOrigin = cbOrigin
        let old = acc.rects[r.id]
        let autoX = style.left == nil && style.leftPercent == nil && style.right == nil && style.rightPercent == nil
            && style.insetCalc == nil
        let autoY = style.top == nil && style.topPercent == nil && style.bottom == nil && style.bottomPercent == nil
            && style.insetCalc == nil
        if isNew || old == nil {
            if autoX || autoY {
                // perf fix (incremental layout fallbacks): appended after its
                // parent's in-flow content, its static position is the
                // parent's trailing cursor (`LayoutResult.trailingStaticCursors`).
                guard let s = trailingStaticOrigin(of: r, probe: probe) else {
                    return .failure(RelayoutRejection(reason: "static-position(\(staticWhy))"))
                }
                staticOrigin = s
            }
        } else if let old {
            let before = previousStyles[r.id] ?? style
            let box = probe.resolveBoxModel(style: before, availableWidth: cbSize.width)
            staticOrigin = CGPoint(x: old.minX - box.marginLeft, y: old.minY - box.marginTop)
        }
        let profT0: UInt64 = GeoProfile.enabled ? TaskClock.now() : 0
        let engine = freshEngine()
        engine.pinPassFlags(forSubtree: r)
        let profT1: UInt64 = GeoProfile.enabled ? TaskClock.now() : 0
        engine.resolveWidthDependentValues(r, containingWidth: cbSize.width, depth: depth)
        engine.layoutPositionedChild(r, style: engine.styleMap[r.id]?.style ?? style,
                                     containingOrigin: cbOrigin, containingSize: cbSize,
                                     containerFrame: cbFrame, staticOrigin: staticOrigin, depth: depth)
        if GeoProfile.enabled {
            GeoProfile.shared.add("inc:oof.freshEngine+pin", profT1 &- profT0)
            GeoProfile.shared.add("inc:oof.layout", TaskClock.now() &- profT1)
        }
        guard engine.deferredAbsolutes.isEmpty, engine.fixedBoxes.isEmpty, engine.stickyBoxes.isEmpty else {
            return .failure(RelayoutRejection(reason: "out-of-flow-escapes"))
        }
        guard let fresh = engine.results[r.id] else { return .failure(RelayoutRejection(reason: "no-fresh-box")) }
        // The static position is right only while the box is placed there.
        if let old, !isNew {
            if autoX, abs(fresh.minX - old.minX) > 0.01 { return .failure(RelayoutRejection(reason: "static-x")) }
            if autoY, abs(fresh.minY - old.minY) > 0.01 { return .failure(RelayoutRejection(reason: "static-y")) }
        }
        engine.centreButtonContents(r)
        engine.placeOutsideListMarkers()
        merge(engine, subtree: r, dx: 0, dy: 0)
        if fixed && !acc.fixedNodeIDs.contains(r.id) || fixed && isNew {
            var stack = [r]
            while let n = stack.popLast() { fixedAdditions.insert(n.id); stack.append(contentsOf: PseudoElementStore.shared.flowChildren(of: n)) }
        }
        return .success(())
    }
}

// MARK: - Which restyles can move a box

extension CSSLayoutEngine {

    /// True when two computed styles lay out the same (every property layout
    /// reads is equal). A restyled node whose style changed only in paint
    /// properties — colour, background, opacity, visibility, z-index, shadows,
    /// filters, cursor — needs no relayout; `transform` is compared separately
    /// (`visualStyleEqual`): it moves only the transformed bounds.
    nonisolated static func layoutStyleEqual(_ a: ResolvedStyle, _ b: ResolvedStyle,
                                             ignoringContainingBlockFlags: Bool = false) -> Bool {
        guard a.display == b.display, a.computedDisplay == b.computedDisplay,
              a.position == b.position, a.cssFloat == b.cssFloat, a.clear == b.clear,
              a.boxSizing == b.boxSizing, a.isSkippedContent == b.isSkippedContent else { return false }
        guard a.width == b.width, a.height == b.height, a.minWidth == b.minWidth, a.maxWidth == b.maxWidth,
              a.minHeight == b.minHeight, a.maxHeight == b.maxHeight,
              a.widthPercent == b.widthPercent, a.heightPercent == b.heightPercent,
              a.minWidthPercent == b.minWidthPercent, a.maxWidthPercent == b.maxWidthPercent,
              a.minHeightPercent == b.minHeightPercent, a.maxHeightPercent == b.maxHeightPercent,
              a.widthSizing == b.widthSizing, a.minWidthSizing == b.minWidthSizing,
              a.maxWidthSizing == b.maxWidthSizing, a.heightSizing == b.heightSizing,
              a.widthCalcExpr == b.widthCalcExpr, a.heightCalcExpr == b.heightCalcExpr,
              a.minWidthCalcExpr == b.minWidthCalcExpr, a.maxWidthCalcExpr == b.maxWidthCalcExpr,
              a.minHeightCalcExpr == b.minHeightCalcExpr, a.maxHeightCalcExpr == b.maxHeightCalcExpr,
              a.aspectRatio == b.aspectRatio, a.aspectRatioAuto == b.aspectRatioAuto else { return false }
        guard a.padding == b.padding, a.margin == b.margin, a.paddingPercent == b.paddingPercent,
              a.marginPercent == b.marginPercent, a.uaQuirkyMargins == b.uaQuirkyMargins,
              a.marginAutoLeft == b.marginAutoLeft, a.marginAutoRight == b.marginAutoRight,
              a.marginAutoTop == b.marginAutoTop, a.marginAutoBottom == b.marginAutoBottom,
              a.border.topWidth == b.border.topWidth, a.border.rightWidth == b.border.rightWidth,
              a.border.bottomWidth == b.border.bottomWidth, a.border.leftWidth == b.border.leftWidth,
              a.border.width == b.border.width else { return false }
        guard a.overflow == b.overflow, a.overflowX == b.overflowX, a.overflowY == b.overflowY,
              a.top == b.top, a.right == b.right, a.bottom == b.bottom, a.left == b.left,
              a.topPercent == b.topPercent, a.rightPercent == b.rightPercent,
              a.bottomPercent == b.bottomPercent, a.leftPercent == b.leftPercent,
              a.logicalInlineInsets == b.logicalInlineInsets,
              a.insetExtras == b.insetExtras, a.insetCalc == b.insetCalc,
              a.contain == b.contain,
              ignoringContainingBlockFlags || (a.hasTransform == b.hasTransform && a.hasFilter == b.hasFilter
                  && a.willChangeContainingBlock == b.willChangeContainingBlock
                  && a.backdropFilter.isIdentity == b.backdropFilter.isIdentity) else { return false }
        guard a.flexDirection == b.flexDirection, a.flexWrap == b.flexWrap,
              a.justifyContent == b.justifyContent, a.alignItems == b.alignItems,
              a.flexGrow == b.flexGrow, a.flexShrink == b.flexShrink, a.flexBasis == b.flexBasis,
              a.alignSelf == b.alignSelf, a.alignContent == b.alignContent, a.order == b.order,
              a.gap == b.gap, a.rowGap == b.rowGap, a.columnGap == b.columnGap,
              a.rowGapPercent == b.rowGapPercent, a.columnGapPercent == b.columnGapPercent else { return false }
        guard a.gridTemplateColumns == b.gridTemplateColumns, a.gridTemplateRows == b.gridTemplateRows,
              a.gridColumn == b.gridColumn, a.gridRow == b.gridRow, a.gridExtras == b.gridExtras,
              a.justifyItems == b.justifyItems, a.justifySelf == b.justifySelf, a.alignSafety == b.alignSafety,
              a.gridAutoRows == b.gridAutoRows, a.gridAutoColumns == b.gridAutoColumns,
              a.gridAutoFlow == b.gridAutoFlow, a.gridTemplateAreas == b.gridTemplateAreas,
              a.gridAreaName == b.gridAreaName, a.gridColumnsAutoRepeat == b.gridColumnsAutoRepeat,
              a.gridColumnsAutoRepeatTracks == b.gridColumnsAutoRepeatTracks else { return false }
        guard a.fontSize == b.fontSize, a.fontWeight == b.fontWeight, a.fontWeightNumber == b.fontWeightNumber,
              a.fontFamily == b.fontFamily, a.fontStyle == b.fontStyle, a.fontStretch == b.fontStretch,
              a.fontSynthesis == b.fontSynthesis, a.fontSizeAdjust == b.fontSizeAdjust,
              a.fontKerning == b.fontKerning, a.fontVariantCaps == b.fontVariantCaps,
              a.fontVariantLigatures == b.fontVariantLigatures, a.fontVariantNumeric == b.fontVariantNumeric,
              a.fontFeatureSettings == b.fontFeatureSettings, a.monospaceSizeQuirk == b.monospaceSizeQuirk,
              a.lineHeight == b.lineHeight, a.lineHeightMultiplier == b.lineHeightMultiplier,
              a.lineHeightIsNormal == b.lineHeightIsNormal, a.letterSpacing == b.letterSpacing,
              a.wordSpacing == b.wordSpacing, a.whiteSpace == b.whiteSpace, a.textTransform == b.textTransform,
              a.lineClamp == b.lineClamp, a.wordBreak == b.wordBreak, a.overflowWrap == b.overflowWrap,
              a.textAlign == b.textAlign, a.textAlignLogical == b.textAlignLogical,
              a.textAlignWebkitCenter == b.textAlignWebkitCenter, a.textAlignLast == b.textAlignLast,
              a.textIndent == b.textIndent, a.textIndentPercent == b.textIndentPercent,
              a.textIndentHanging == b.textIndentHanging, a.textIndentEachLine == b.textIndentEachLine,
              a.tabSize == b.tabSize, a.tabSizeIsLength == b.tabSizeIsLength,
              a.direction == b.direction, a.unicodeBidi == b.unicodeBidi, a.lineBreak == b.lineBreak,
              a.hyphens == b.hyphens, a.verticalAlign == b.verticalAlign,
              a.verticalAlignLength == b.verticalAlignLength,
              a.verticalAlignPercent == b.verticalAlignPercent else { return false }
        guard a.listStyleType == b.listStyleType, a.listStylePosition == b.listStylePosition,
              a.listStyleImage == b.listStyleImage, a.contentItems == b.contentItems,
              a.beforeContent == b.beforeContent, a.afterContent == b.afterContent,
              a.markerContent == b.markerContent, a.markerFontSize == b.markerFontSize,
              a.counterReset == b.counterReset, a.counterIncrement == b.counterIncrement,
              a.counterSet == b.counterSet, a.quotes == b.quotes,
              a.appearanceNone == b.appearanceNone, a.nativeControlLook == b.nativeControlLook,
              a.borderCollapse == b.borderCollapse, a.borderSpacingX == b.borderSpacingX,
              a.borderSpacingY == b.borderSpacingY, a.tableLayoutFixed == b.tableLayoutFixed,
              a.captionSideBottom == b.captionSideBottom, a.emptyCellsHide == b.emptyCellsHide,
              (a.backgroundImageURL == nil) == (b.backgroundImageURL == nil),
              (a.backgroundLinearGradient == nil) == (b.backgroundLinearGradient == nil) else { return false }
        return pseudoEqual(a.beforePseudo, b.beforePseudo) && pseudoEqual(a.afterPseudo, b.afterPseudo)
            && pseudoEqual(a.markerPseudo, b.markerPseudo)
    }

    /// perf fix (flush layout, 2026-10-15): a style whose only layout-relevant difference is whether the
    /// element establishes the containing block of fixed / absolute descendants (`transform`, `filter`,
    /// `backdrop-filter`, `will-change`; Transforms 1 §3) moves no box unless a positioned descendant
    /// exists. Swiper-style carousels toggle `translate3d(0,0,0)` on every slide. `true` = needs a relayout.
    /// The descendant scan is bounded; past the bound it answers yes.
    nonisolated static func containingBlockFlipNeedsLayout(_ node: HNode, before: ResolvedStyle, now: ResolvedStyle,
                                                          styleMap: [UUID: ResolvedStyle]) -> Bool {
        guard layoutStyleEqual(before, now, ignoringContainingBlockFlags: true) else { return true }
        if before.establishesFixedContainingBlock == now.establishesFixedContainingBlock { return false }
        var stack = Array(node.flatTreeChildren)
        var visited = 0
        while let n = stack.popLast() {
            guard n.nodeType == .element else { continue }
            visited += 1
            if visited > 4000 { return true }
            guard let st = styleMap[n.id] else { return true }   // not styled yet: be safe
            if st.position == .absolute || st.position == .fixed { return true }
            if st.beforePseudo != nil || st.afterPseudo != nil, st.beforePseudo?.style.position == .absolute
                || st.afterPseudo?.style.position == .absolute || st.beforePseudo?.style.position == .fixed
                || st.afterPseudo?.style.position == .fixed { return true }
            stack.append(contentsOf: n.flatTreeChildren)
        }
        return false
    }

    /// `HYDRADOM_FLUSH_PROFILE` diagnostic: which layout properties differ (a likely-suspect list, not exhaustive).
    nonisolated static func layoutStyleDiffLabel(_ a: ResolvedStyle, _ b: ResolvedStyle) -> String {
        var d: [String] = []
        func chk<T: Equatable>(_ n: String, _ x: T, _ y: T) { if x != y { d.append(n) } }
        chk("display", a.display, b.display); chk("position", a.position, b.position)
        chk("width", a.width, b.width); chk("height", a.height, b.height)
        chk("minWidth", a.minWidth, b.minWidth); chk("maxWidth", a.maxWidth, b.maxWidth)
        chk("minHeight", a.minHeight, b.minHeight); chk("maxHeight", a.maxHeight, b.maxHeight)
        chk("widthPercent", a.widthPercent, b.widthPercent); chk("heightPercent", a.heightPercent, b.heightPercent)
        chk("padding", a.padding, b.padding); chk("margin", a.margin, b.margin)
        chk("overflow", a.overflow, b.overflow); chk("top", a.top, b.top); chk("left", a.left, b.left)
        chk("right", a.right, b.right); chk("bottom", a.bottom, b.bottom)
        chk("hasTransform", a.hasTransform, b.hasTransform); chk("hasFilter", a.hasFilter, b.hasFilter)
        chk("willChangeCB", a.willChangeContainingBlock, b.willChangeContainingBlock)
        chk("contain", a.contain, b.contain); chk("flexGrow", a.flexGrow, b.flexGrow)
        chk("flexShrink", a.flexShrink, b.flexShrink); chk("flexBasis", a.flexBasis, b.flexBasis)
        chk("order", a.order, b.order); chk("fontSize", a.fontSize, b.fontSize)
        chk("lineHeight", a.lineHeight, b.lineHeight); chk("cssFloat", a.cssFloat, b.cssFloat)
        chk("isSkipped", a.isSkippedContent, b.isSkippedContent)
        return d.isEmpty ? "other" : d.joined(separator: "+")
    }

    private nonisolated static func pseudoEqual(_ a: PseudoElementStyle?, _ b: PseudoElementStyle?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x?, y?):
            return x === y || (x.content == y.content && x.items == y.items && layoutStyleEqual(x.style, y.style))
        default: return false
        }
    }

    /// The properties that move only the transformed bounds (`visualRects`).
    nonisolated static func visualStyleEqual(_ a: ResolvedStyle, _ b: ResolvedStyle) -> Bool {
        a.transform == b.transform && a.transformOrigin == b.transformOrigin
            && a.transformIsSet == b.transformIsSet
            && a.transformRendering == b.transformRendering
    }
}

// MARK: - Flex items as relayout boundaries (flex item boundary fix)
//
// A forced flush whose dirty boxes sit inside flex items used to fall back to a full layout of the document:
// `inFlowBoundaryRejection` accepts only in-flow blocks of block containers whose width cannot follow their content (a
// social site: every ancestor is a flex item, `parent-display`; boxes below such an item: `width-depends-on-content`).
// Two additions, both exact:
//
//  * A flex item B of container C is relaid alone when C's flex algorithm cannot come out different:
//    B's inputs to it are unchanged — its flex base size and min/max main sizes are either
//    content-independent by style or content-based and verified equal to the old used size in a
//    line that did not flex; its hypothetical cross size is verified, or it is stretched in a line
//    whose size cannot depend on it — no baseline of B is read, and no box above C measures an
//    intrinsic width through it (`intrinsicWidthUnobserved`). B is laid out exactly as C's phase 5
//    and 9 lay it out (`flexLayoutItemForCrossSize` + `flexPlaceItem` at its old border box), with
//    C's percentage-height base when it is known, else with both possible bases (they must agree),
//    and accepted only if it keeps its border box and nothing escaped it.
//  * An in-flow block boundary whose width might follow its content (`width-depends-on-content`) is
//    accepted when no ancestor measures an intrinsic width through it.
// `HYDRADOM_FLEX_ITEM_BOUNDARY_LEGACY=1` = neither (A/B). `HYDRADOM_FLUSH_PROFILE=1` names the rejections
// (`flexitem-<why>`).

extension CSSLayoutEngine {
    nonisolated static let flexItemBoundaryLegacy =
        ProcessInfo.processInfo.environment["HYDRADOM_FLEX_ITEM_BOUNDARY_LEGACY"] == "1"
    /// Layouts a flush may spend on flex-item boundary attempts that fail (beyond `maxAttempts`).
    nonisolated static let flexItemBoundaryAttempts = 6
    /// `HYDRADOM_FLEX_ITEM_DEBUG=1`: one `[FlexItemBoundary]` line per accepted flex item.
    nonisolated static let flexItemDebug = ProcessInfo.processInfo.environment["HYDRADOM_FLEX_ITEM_DEBUG"] == "1"
}

extension IncrementalJob {
    private func scrolls(_ o: CSSOverflow) -> Bool { o == .hidden || o == .scroll || o == .auto }

    private func isScrollContainer(_ s: ResolvedStyle) -> Bool {
        scrolls(s.overflowX ?? s.overflow) || scrolls(s.overflowY ?? s.overflow)
    }

    private func isControlOrReplaced(_ n: HNode, probe: CSSLayoutEngine) -> Bool {
        let tag = n.tagName ?? ""
        if CSSLayoutEngine.replacedElements.contains(tag) { return true }
        if ["button", "fieldset", "legend", "object", "meter", "progress", "marquee"].contains(tag) { return true }
        return probe.usesReplacedSizing(n)
    }

    private func widthIsFixedLength(_ s: ResolvedStyle) -> Bool {
        s.width != nil && s.widthPercent == nil && s.widthCalcExpr == nil && s.widthSizing == nil
            && s.minWidthPercent == nil && s.minWidthCalcExpr == nil && s.minWidthSizing == nil
            && s.maxWidthPercent == nil && s.maxWidthCalcExpr == nil && s.maxWidthSizing == nil
    }

    private func widthIsAuto(_ s: ResolvedStyle) -> Bool {
        s.width == nil && s.widthPercent == nil && s.widthCalcExpr == nil && s.widthSizing == nil
    }

    private func heightIsAuto(_ s: ResolvedStyle) -> Bool {
        s.height == nil && s.heightPercent == nil && s.heightCalcExpr == nil && s.heightSizing == nil
    }

    private func hasInsets(_ s: ResolvedStyle) -> Bool {
        s.left != nil || s.leftPercent != nil || s.right != nil || s.rightPercent != nil
            || s.top != nil || s.topPercent != nil || s.bottom != nil || s.bottomPercent != nil || s.insetCalc != nil
    }

    private func isRowFlex(_ s: ResolvedStyle) -> Bool { s.flexDirection == .row || s.flexDirection == .rowReverse }

    private func edges(_ s: ResolvedStyle) -> (h: CGFloat, v: CGFloat) {
        (s.padding.left + s.padding.right + (s.border.leftWidth ?? s.border.width) + (s.border.rightWidth ?? s.border.width),
         s.padding.top + s.padding.bottom + (s.border.topWidth ?? s.border.width) + (s.border.bottomWidth ?? s.border.width))
    }

    private func depthOf(_ n: HNode) -> Int {
        var d = 0
        var cur = n.parent
        while let p = cur { d += 1; cur = p.parent }
        return d
    }

    /// The in-flow items of flex container `c`, in layout order (nil: a `display: contents` child).
    private func flexItemsOf(_ c: HNode, engine: CSSLayoutEngine) -> [HNode]? {
        let items = orderedFlexChildren(of: c, styleMap: engine.styleMap, reversed: false).filter { n in
            if n.nodeType == .comment { return false }
            if n.nodeType == .text { return !isWhitespaceText(n) }
            guard let st = styleMap[n.id] else { return false }
            return st.display != .none && st.position != .absolute && st.position != .fixed
        }
        if items.contains(where: { $0.nodeType == .element && styleMap[$0.id]?.display == .contents }) { return nil }
        return items
    }

    /// Container `c`'s content box in the previous layout (nil: percentage padding, no box).
    private func contentBox(of c: HNode, style cs: ResolvedStyle) -> (w: CGFloat, h: CGFloat, origin: CGPoint)? {
        guard cs.paddingPercent.isEmpty, let r = acc.rects[c.id] else { return nil }
        let bl = cs.border.leftWidth ?? cs.border.width, br = cs.border.rightWidth ?? cs.border.width
        let bt = cs.border.topWidth ?? cs.border.width, bb = cs.border.bottomWidth ?? cs.border.width
        return (max(0, r.width - bl - br - cs.padding.left - cs.padding.right),
                max(0, r.height - bt - bb - cs.padding.top - cs.padding.bottom),
                CGPoint(x: r.minX + bl + cs.padding.left, y: r.minY + bt + cs.padding.top))
    }

    /// Single-line flex container whose line did not flex in the previous layout (zero free space, or
    /// positive free space and no item grows): every item's used main size was its hypothetical one.
    private func lineDidNotFlex(_ cs: ResolvedStyle, items: [HNode], isRow: Bool, cw: CGFloat, ch: CGFloat) -> Bool {
        guard cs.flexWrap == .nowrap, (isRow ? cs.columnGapPercent : cs.rowGapPercent) == nil else { return false }
        let gap = isRow ? cs.usedColumnGap(percentBase: cw) : cs.usedRowGap(percentBase: nil)
        var sum: CGFloat = 0
        var anyGrow = false
        for n in items {
            guard let r = acc.rects[n.id] else { return false }
            let st = styleMap[n.id]
            if (st?.flexGrow ?? 0) > 0 { anyGrow = true }
            let m = FlexItemUsedMargins.margins(of: n.id) ?? st?.margin ?? CSSEdgeInsets()
            sum += isRow ? r.width + m.left + m.right : r.height + m.top + m.bottom
        }
        sum += gap * CGFloat(max(0, items.count - 1))
        let free = (isRow ? cw : ch) - sum
        return abs(free) < 0.5 || (free > 0 && !anyGrow)
    }

    /// Row flex item `a` whose flex base size is its max-content width: that width is unchanged — the
    /// previous used width was it (a line that did not flex, no binding min / max) and it measures the
    /// same now. Its max-content contribution to anything above is then unchanged too.
    private func rowContentBaseUnchanged(_ a: HNode, engine e: CSSLayoutEngine) -> Bool {
        guard let p = a.parent, p.nodeType == .element, let ps = styleMap[p.id], isRowFlex(ps),
              let ar = acc.rects[a.id], let box = contentBox(of: p, style: ps),
              let items = flexItemsOf(p, engine: e), items.contains(where: { $0 == a }) else { return false }
        if isControlOrReplaced(a, probe: e) { return false }
        guard lineDidNotFlex(ps, items: items, isRow: true, cw: box.w, ch: box.h) else { return false }
        let depth = depthOf(a)
        e.resolveWidthDependentValues(ofChildren: [a], containingWidth: box.w, depth: depth)
        guard let st = e.styleMap[a.id]?.style, st.aspectRatio == nil else { return false }
        let minAuto = st.minWidth == nil && st.minWidthPercent == nil && st.minWidthCalcExpr == nil && st.minWidthSizing == nil
        guard !minAuto || isScrollContainer(st), st.minWidthSizing == nil,
              st.maxWidth == nil, st.maxWidthPercent == nil, st.maxWidthCalcExpr == nil, st.maxWidthSizing == nil else { return false }
        let content = e.flexContentMainSize(a, style: st, isRow: true, contentWidth: box.w, depth: depth - 1)
        let hyp = max(content, minAuto ? 0 : e.resolveMinWidth(style: st, availableWidth: box.w))
        let used = ar.width - (st.boxSizing == .contentBox ? edges(st).h : 0)
        return abs(hyp - used) < 0.01
    }

    /// Whether some box above `start` may measure a min-/max-content width of a subtree holding it
    /// (shrink-to-fit, a content-based flex base size or automatic minimum, fit-content column items,
    /// grid and table sizing, inline-level boxes). A box whose own width is a fixed length cuts the
    /// walk: its contribution is that length, whatever its content. With an engine, a row item whose
    /// base size is its max-content width passes when that width is verified unchanged.
    func intrinsicWidthUnobserved(_ start: HNode, engine: CSSLayoutEngine? = nil) -> Bool {
        intrinsicWidthBlocker(start, engine: engine) == nil
    }

    /// nil when no box above `start` measures an intrinsic width through it, else the step that does.
    func intrinsicWidthBlocker(_ start: HNode, engine: CSSLayoutEngine? = nil) -> String? {
        var a = start
        var steps = 0
        while let p = a.parent, p.nodeType == .element {
            steps += 1
            if steps > 4_000 { return "depth" }
            guard let s = styleMap[a.id], let ps = styleMap[p.id] else { return "no-style" }
            func no(_ w: String) -> String { w + "@" + CSSLayoutEngine.label(a) + " in " + CSSLayoutEngine.label(p) }
            if widthIsFixedLength(s) { return nil }
            if s.position == .absolute || s.position == .fixed || s.cssFloat != .none { return no("oof-float") }
            if s.widthSizing != nil || s.minWidthSizing != nil || s.maxWidthSizing != nil { return no("sizing") }
            if CSSLayoutEngine.replacedElements.contains(p.tagName ?? "") { return no("replaced") }
            switch ps.display {
            case .block, .listItem:
                switch s.display {
                case .block, .listItem, .flex, .grid: break
                default: return no("inline-level")
                }
            case .flex, .inlineFlex:
                if isRowFlex(ps) {
                    var contentBase = false
                    switch s.flexBasis {
                    case .content: contentBase = true
                    case .auto: contentBase = widthIsAuto(s)
                    case .length, .percent: break
                    }
                    let minAuto = s.minWidth == nil && s.minWidthPercent == nil && s.minWidthCalcExpr == nil
                    if minAuto && !isScrollContainer(s) { return no("auto-min") }
                    if contentBase {
                        guard let e = engine, rowContentBaseUnchanged(a, engine: e) else { return no("basis-content") }
                    }
                } else {
                    if ps.flexWrap != .nowrap { return no("column-wrap") }
                    let align = s.alignSelf.resolved(ps.alignItems)
                    let auto = s.marginAutoLeft || s.marginAutoRight
                    if widthIsAuto(s) && (align != .stretch || auto) { return no("fit-content") }
                }
            case .grid where !CSSLayoutEngine.gridItemBoundaryLegacy, .inlineGrid where !CSSLayoutEngine.gridItemBoundaryLegacy:
                guard let e = engine else { return no("parent-grid") }
                if let why = gridParentMeasures(a, in: p, engine: e) { return no(why) }
            default:
                return no("parent-\(ps.display)")
            }
            a = p
        }
        return nil
    }

    /// `width-depends-on-content` block `b` (in a block parent): no ancestor measures an intrinsic width
    /// through it, and its percentage-height base is what `relayoutInFlow` hands it (the parent's fixed
    /// height or none: a percentage / calc() height on the parent can resolve against a flex item's size).
    func unobservedBlockCandidate(_ b: HNode, engine: CSSLayoutEngine) -> Bool {
        guard let s = styleMap[b.id], let p = b.parent, let ps = styleMap[p.id] else { return false }
        if ps.heightPercent != nil || ps.heightCalcExpr != nil || ps.heightSizing != nil { return false }
        if s.heightPercent != nil || s.heightCalcExpr != nil || s.minHeightPercent != nil || s.minHeightCalcExpr != nil
            || s.maxHeightPercent != nil || s.maxHeightCalcExpr != nil { return false }
        guard intrinsicWidthUnobserved(b, engine: engine) else { return false }
        // Grid item boundary fix: a column flexbox above must not estimate a height through it.
        return CSSLayoutEngine.gridItemBoundaryLegacy || heightEstimateBlocker(b) == nil
    }

    /// Whether a baseline of `c` (which comes from its first or last item) can be read above it.
    private func baselineMayBeRead(_ c: HNode) -> Bool {
        var x = c
        var steps = 0
        while let p = x.parent, p.nodeType == .element {
            steps += 1
            if steps > 4_000 { return true }
            guard let xs = styleMap[x.id], let ps = styleMap[p.id] else { return true }
            switch ps.display {
            case .flex, .inlineFlex:
                let a = xs.alignSelf.resolved(ps.alignItems)
                if isRowFlex(ps) && (a == .baseline || a == .lastBaseline) { return true }
            case .grid where !CSSLayoutEngine.gridItemBoundaryLegacy, .inlineGrid where !CSSLayoutEngine.gridItemBoundaryLegacy:
                // A grid reads an item's baseline only for baseline self-alignment (`gridBaselineShims`).
                let a = xs.alignSelf.resolved(ps.alignItems)
                if a == .baseline || a == .lastBaseline || xs.display == .contents { return true }
            case .block, .listItem:
                switch xs.display {
                case .block, .listItem, .flex, .grid, .table: break
                default: return true
                }
            default:
                return true
            }
            x = p
        }
        return false
    }

    /// Flex item `b`: laid out alone at its old border box when its container's algorithm cannot change
    /// (see the section comment). `ran` = a layout was attempted (counts against the attempt budget).
    func relayoutFlexItem(_ b: HNode, depth: Int, probe: CSSLayoutEngine, ran: inout Bool) -> Result<Void, RelayoutRejection> {
        var debugInfo: () -> String = { "" }
        func no(_ w: String) -> Result<Void, RelayoutRejection> {
            if CSSLayoutEngine.flexItemDebug, w.hasPrefix("main") || w == "intrinsic-observed" {
                print("[FlexItemBoundary] reject \(w) \(CSSLayoutEngine.label(b)) " + debugInfo())
            }
            return .failure(RelayoutRejection(reason: "flexitem-" + w))
        }
        guard let c = b.parent, c.nodeType == .element, let cs = styleMap[c.id], let s0 = styleMap[b.id] else { return no("no-style") }
        guard cs.display == .flex || cs.display == .inlineFlex else { return no("parent") }
        guard let old = acc.rects[b.id], let cRect = acc.rects[c.id] else { return no("no-box") }
        switch s0.display {
        case .block, .listItem, .flex, .grid: break
        default: return no("display")
        }
        if isControlOrReplaced(b, probe: probe) || isControlOrReplaced(c, probe: probe) { return no("replaced") }
        guard s0.position == .static || (s0.position == .relative && !hasInsets(s0)) else { return no("position") }
        guard !s0.isSkippedContent, s0.aspectRatio == nil else { return no("style") }
        guard let box = contentBox(of: c, style: cs) else { return no("container-box") }
        if let tag = b.tagName, tag == "html" || tag == "body" { return no("root") }
        let isRow = isRowFlex(cs)
        let wraps = cs.flexWrap != .nowrap
        let align = s0.alignSelf.resolved(cs.alignItems)
        if isRow && (align == .baseline || align == .lastBaseline) { return no("baseline") }
        // C's min/max heights make its percentage base differ from its used content height.
        let cMinMaxH = (cs.minHeight.map { $0 > 0 } ?? false) || cs.minHeightPercent != nil || cs.minHeightCalcExpr != nil
            || cs.maxHeight != nil || cs.maxHeightPercent != nil || cs.maxHeightCalcExpr != nil || cs.heightSizing != nil
        let engine = freshEngine()
        guard let items = flexItemsOf(c, engine: engine) else { return no("contents") }
        guard items.contains(where: { $0 == b }) else { return no("not-item") }
        // A baseline is the first / last text of the whole subtree (`firstTextBearingNode`), which can sit
        // in any item when the first ones hold none (grid item boundary fix: was first / last item only).
        if (!CSSLayoutEngine.gridItemBoundaryLegacy || items.first == b || items.last == b), baselineMayBeRead(c) {
            return no("container-baseline")
        }
        let cw = box.w, ch = box.h, co = box.origin
        let cDepth = depth - 1

        engine.pinPassFlags(forSubtree: b)
        engine.resolveWidthDependentValues(ofChildren: [b], containingWidth: cw, depth: depth)
        guard let s = engine.styleMap[b.id]?.style else { return no("no-style") }
        let (edgeH, edgeV) = edges(s)
        let mainSize = isRow ? old.width - (s.boxSizing == .contentBox ? edgeH : 0)
                             : old.height - (s.boxSizing == .contentBox ? edgeV : 0)
        let crossAuto = isRow ? (s.marginAutoTop || s.marginAutoBottom) : (s.marginAutoLeft || s.marginAutoRight)
        let stretchEligible = align == .stretch && !crossAuto && (isRow ? heightIsAuto(s) : widthIsAuto(s))
        var lineFlat: Bool? = nil
        func didNotFlex() -> Bool {
            if let v = lineFlat { return v }
            let v = lineDidNotFlex(cs, items: items, isRow: isRow, cw: cw, ch: ch)
            lineFlat = v
            return v
        }
        debugInfo = { [self] in
            "row=\(isRow) wrap=\(wraps) basis=\(s.flexBasis) grow=\(s.flexGrow) shrink=\(s.flexShrink) "
                + "w=\(String(describing: s.width))/\(String(describing: s.widthPercent)) h=\(String(describing: s.height))/\(String(describing: s.heightPercent)) "
                + "minW=\(String(describing: s.minWidth)) minH=\(String(describing: s.minHeight)) maxW=\(String(describing: s.maxWidth)) maxH=\(String(describing: s.maxHeight)) "
                + "ov=\(s.overflow) old=\(old) C=\(CSSLayoutEngine.label(c)) cRect=\(cRect) items=\(items.count) flat=\(String(describing: lineFlat)) "
                + "observed: " + (self.intrinsicWidthBlocker(c, engine: engine) ?? "-")
        }

        // Main axis: content-independent inputs, or a hypothetical size verified equal to the old used one
        // (per percentage base, below) in a line that did not flex.
        var verifyMain = false
        if isRow {
            let widthSet = !widthIsAuto(s)
            let minAuto = s.minWidth == nil && s.minWidthPercent == nil && s.minWidthCalcExpr == nil && s.minWidthSizing == nil
            let baseFixed: Bool
            switch s.flexBasis {
            case .length, .percent: baseFixed = true
            case .auto: baseFixed = widthSet && s.widthSizing == nil
            case .content: baseFixed = false
            }
            let minFixed = (!minAuto && s.minWidthSizing == nil) || isScrollContainer(s)
                || (s.flexShrink == 0 && s.flexBasis == .auto && widthSet)
            if baseFixed && minFixed && s.maxWidthSizing == nil {
                verifyMain = false
            } else if s.widthSizing == nil, s.minWidthSizing == nil, s.maxWidthSizing == nil, didNotFlex() {
                verifyMain = true
            } else { return no("main-inputs") }
        } else {
            let heightPx = s.height != nil && s.heightPercent == nil && s.heightCalcExpr == nil && s.heightSizing == nil
            let minAuto = s.minHeight == nil && s.minHeightPercent == nil && s.minHeightCalcExpr == nil
            let baseFixed: Bool
            switch s.flexBasis {
            case .length: baseFixed = true
            case .auto: baseFixed = heightPx
            case .percent, .content: baseFixed = false
            }
            let minFixed = (!minAuto && s.minHeightPercent == nil && s.minHeightCalcExpr == nil)
                || isScrollContainer(s) || (s.flexShrink == 0 && s.flexBasis == .auto && heightPx)
            if baseFixed && minFixed && s.maxHeightPercent == nil && s.maxHeightCalcExpr == nil {
                verifyMain = false
            } else if s.heightCalcExpr == nil, s.heightSizing == nil, s.minHeightPercent == nil, s.minHeightCalcExpr == nil,
                      s.maxHeightPercent == nil, s.maxHeightCalcExpr == nil,
                      !(s.flexBasis == .content && !heightIsAuto(s)), didNotFlex() {
                verifyMain = true
            } else { return no("main-inputs") }
        }
        // Cross axis: a stretched item needs a line whose size cannot depend on it.
        if stretchEligible && wraps { return no("stretch-multiline") }
        var stretchNeedsLineCheck = false
        if stretchEligible && isRow {
            let cHeightPx = cs.height != nil && cs.heightPercent == nil && cs.heightCalcExpr == nil
            if !cHeightPx { stretchNeedsLineCheck = true }
        }
        if stretchNeedsLineCheck {
            // Some other item that is not stretched fills the line: the line is at least its size.
            let lineOuter = old.height + s.margin.top + s.margin.bottom
            let held = items.contains { n in
                guard n != b, n.nodeType == .element, let st = styleMap[n.id], let r = acc.rects[n.id] else { return false }
                let a = st.alignSelf.resolved(cs.alignItems)
                let eligible = a == .stretch && !(st.marginAutoTop || st.marginAutoBottom) && heightIsAuto(st)
                if eligible { return false }
                let m = FlexItemUsedMargins.margins(of: n.id) ?? st.margin
                return abs(r.height + m.top + m.bottom - lineOuter) < 0.01
            }
            if !held { return no("stretch-line") }
        }
        // Intrinsic widths of C seen above it.
        if !widthIsFixedLength(s), !intrinsicWidthUnobserved(c, engine: engine) { return no("intrinsic-observed") }

        // The percentage-height base C hands its items: known, or one of nil / C's content height.
        var bases: [CGFloat?]
        let cHeightPx = cs.height != nil && cs.heightPercent == nil && cs.heightCalcExpr == nil && cs.heightSizing == nil
        let (_, cEdgeV) = edges(cs)
        if cHeightPx && !cMinMaxH {
            bases = [cs.boxSizing == .borderBox ? max(0, cs.height! - cEdgeV) : cs.height!]
        } else if isRow && heightIsAuto(cs) {
            bases = [nil]
        } else if !isRow && heightIsAuto(cs), let pp = c.parent, pp.nodeType == .element, let pps = styleMap[pp.id],
                  pps.display == .block || pps.display == .listItem, cs.position != .absolute, cs.position != .fixed {
            bases = [nil]
        } else {
            // Unknown: C's base reaches B only through B's own percentage heights / flex basis and, in a
            // column, the phase-5 height pin of an auto-height item (`definiteColumnHeight`): every
            // candidate is run and they must agree.
            if s.heightCalcExpr != nil || s.minHeightPercent != nil || s.minHeightCalcExpr != nil
                || s.maxHeightPercent != nil || s.maxHeightCalcExpr != nil { return no("item-height-%") }
            let readsBase = s.heightPercent != nil || (!isRow && { if case .percent = s.flexBasis { return true }; return false }())
            if cMinMaxH && (!isRow || readsBase) { return no("container-minmax") }
            bases = isRow && !readsBase ? [nil] : [nil, ch]
        }

        ran = true
        // The item's content-based main size (§9.2.3 E), when the hypothetical size needs it.
        var natural: CGFloat?
        if verifyMain {
            if isRow {
                natural = engine.flexContentMainSize(b, style: s, isRow: true, contentWidth: cw, depth: cDepth)
            } else if heightIsAuto(s) || s.heightPercent != nil {
                let saved = engine.percentHeightBase
                engine.percentHeightBase = nil
                natural = engine.flexColumnItemContentLayout(b, container: cs, contentWidth: cw, depth: cDepth)?.main
                engine.percentHeightBase = saved
            }
        }
        var first: CSSLayoutEngine?
        var firstSig: [UUID: CGRect] = [:]
        for (vi, base) in bases.enumerated() {
            let e = vi == 0 ? engine : freshEngine()
            if vi > 0 {
                e.pinPassFlags(forSubtree: b)
                e.resolveWidthDependentValues(ofChildren: [b], containingWidth: cw, depth: depth)
            }
            guard let st = e.styleMap[b.id]?.style else { return no("no-style") }
            e.percentHeightBase = base
            e.stretchedCrossOverride = nil
            if verifyMain {
                // §9.2.3 + clamp: the hypothetical main size with this base must be the old used size.
                var hyp0: CGFloat?
                var spec: CGFloat?
                if isRow {
                    spec = e.resolveWidth(style: st, availableWidth: cw)
                    switch st.flexBasis {
                    case .length(let px): hyp0 = px
                    case .percent(let pct): hyp0 = cw * pct
                    case .auto: hyp0 = spec ?? natural
                    case .content: hyp0 = natural
                    }
                } else {
                    spec = e.resolveHeightAgainstCB(style: st)
                    switch st.flexBasis {
                    case .length(let px): hyp0 = px
                    case .percent(let pct): hyp0 = base.map { $0 * pct } ?? natural
                    case .auto: hyp0 = spec ?? natural
                    case .content: hyp0 = natural
                    }
                }
                guard let h0 = hyp0 else { return no("main-unknown") }
                let minAuto = isRow ? (st.minWidth == nil && st.minWidthPercent == nil && st.minWidthCalcExpr == nil)
                                    : (st.minHeight == nil && st.minHeightPercent == nil && st.minHeightCalcExpr == nil)
                var minV: CGFloat = 0
                if !minAuto {
                    minV = isRow ? e.resolveMinWidth(style: st, availableWidth: cw) : e.resolveMinHeightAgainstCB(style: st)
                } else if !isScrollContainer(st) {
                    // Automatic minimum = min(specified size, content size): no effect on a hypothetical size
                    // that is the content size or the specified size; unknown otherwise.
                    let isContent = natural.map { abs($0 - h0) < 0.001 } ?? false
                    let isSpec = spec.map { abs($0 - h0) < 0.001 } ?? false
                    if !isContent && !isSpec { return no("main-automin") }
                }
                let maxV = isRow ? e.resolveMaxWidth(style: st, availableWidth: cw) : e.resolveMaxHeightAgainstCB(style: st)
                let hyp = e.clampDimension(h0, min: minV, max: maxV)
                if abs(hyp - mainSize) >= 0.01 { return no("main-changed") }
            }
            var state = CSSLayoutEngine.FlexLayoutState(
                node: c, availableWidth: cRect.width, parentContentOrigin: .zero, depth: cDepth, crossOverride: nil,
                box: e.resolveBoxModel(style: cs, availableWidth: cRect.width), contentWidth: cw, contentOrigin: co,
                isRow: isRow, wraps: wraps, mainGap: 0, crossGap: 0)
            state.definiteContainerHeight = base
            state.definiteColumnHeight = isRow ? nil : base
            let item = CSSLayoutEngine.FlexItemInfo(node: b, style: st, hypotheticalMainSize: mainSize,
                                                    minMainSize: 0, maxMainSize: .greatestFiniteMagnitude, crossSize: 0)
            item.mainSize = mainSize
            item.effectiveAlign = align
            item.crossMarginAuto = crossAuto
            // Phase 5 (`flexDetermineCrossSizes`): the item at its used main size.
            let avail: CGFloat
            if isRow {
                let edge = st.boxSizing == .contentBox ? edgeH : 0
                avail = item.mainSize + edge + st.margin.left + st.margin.right
            } else {
                avail = e.flexColumnItemLayoutWidth(b, style: st, container: cs, contentWidth: cw, depth: cDepth)
            }
            let size = e.flexLayoutItemForCrossSize(item, availableWidth: avail, s: state, depth: cDepth)
            guard let p5 = e.results[b.id] else { return no("no-fresh-box") }
            if !isRow && !stretchEligible && abs(p5.width - old.width) >= 0.01 { return no("cross-changed") }
            if isRow {
                if stretchEligible {
                    if stretchNeedsLineCheck && p5.height > old.height + 0.01 { return no("cross-grew") }
                } else if abs(p5.height - old.height) >= 0.01 { return no("cross-changed") }
            }
            item.crossSize = isRow ? size.height : size.width
            item.actualCrossSize = isRow ? old.height + st.margin.top + st.margin.bottom
                                         : old.width + st.margin.left + st.margin.right
            if !stretchEligible { item.actualCrossSize = item.crossSize }
            // Phase 9: placed at its old border box.
            e.flexPlaceItem(item, borderBoxOrigin: old.origin, isRow: isRow, contentWidth: cw, contentOrigin: co,
                            container: c, depth: cDepth)
            guard e.deferredAbsolutes.isEmpty, e.fixedBoxes.isEmpty, e.stickyBoxes.isEmpty, e.fixedNodeIDs.isEmpty
            else { return no("out-of-flow-escapes") }
            guard let fresh = e.results[b.id] else { return no("no-fresh-box") }
            if abs(fresh.minX - old.minX) >= 0.01 || abs(fresh.minY - old.minY) >= 0.01
                || abs(fresh.width - old.width) >= 0.01 || abs(fresh.height - old.height) >= 0.01 {
                return no("size \(Int(old.width))x\(Int(old.height))->\(Int(fresh.width))x\(Int(fresh.height))")
            }
            e.centreButtonContents(b)
            e.placeOutsideListMarkers()
            if vi == 0 {
                first = e
                firstSig = e.results
            } else if e.results.count != firstSig.count
                        || e.results.contains(where: { k, v in
                            guard let o = firstSig[k] else { return true }
                            return abs(o.minX - v.minX) >= 0.01 || abs(o.minY - v.minY) >= 0.01
                                || abs(o.width - v.width) >= 0.01 || abs(o.height - v.height) >= 0.01 })
                        || e.fragmentRects != first!.fragmentRects {
                return no("height-base-ambiguous")
            }
        }
        guard let laid = first else { return no("no-result") }
        if CSSLayoutEngine.flexItemDebug {
            print("[FlexItemBoundary] \(CSSLayoutEngine.label(b)) \(old) in \(CSSLayoutEngine.label(c)) \(cRect) row=\(isRow) "
                  + "stretch=\(stretchEligible) verifyMain=\(verifyMain) lineCheck=\(stretchNeedsLineCheck) bases=\(bases) items=\(items.count)")
        }
        merge(laid, subtree: b, dx: 0, dy: 0)
        return .success(())
    }
}

// MARK: - Grid items as relayout boundaries (grid item boundary fix)
//
// A retail site: Swiper writes one slide's width and reads `offsetWidth`; the slides sit in grid items (SUI's
// `sui-grid` page layout, carousel grids), every ancestor rejected as a boundary (`parent-display`,
// `width-depends-on-content` because of a grid ancestor) and each forced flush laid the whole document out again. Now,
// exactly:
//
//  * A grid item B of container C is relaid alone when C's track sizing cannot come out different.
//    The column sizing is re-run as C's layout runs it (C's old content box, every item's grid
//    placement) with B's contributions trapped: if the algorithm asks for one of B's contributions
//    (B spans an intrinsic track, or a flexible track with an intrinsic minimum) B is rejected;
//    otherwise the columns are exactly the old ones (the other items' subtrees did not change) and
//    give B its area. Whether the row sizing reads B is decided the same way (which contributions
//    the algorithm asks for depends only on track kinds, spans and definiteness, never on values);
//    when it does, B must not be stretched in the block axis and its laid-out height must be the old
//    one (its contribution is then the old one). B is laid out as steps 4 and 6 lay it out (its
//    column area at C's content top, moved to its place, a stretched flex / grid B laid out again at
//    its stretched height), once per possible percentage-height base when C's is not known (they
//    must agree), and kept only when its border box is unchanged and nothing escaped it. No
//    baseline of B (or of C, through it) may be read, nothing above C may measure an intrinsic width
//    through C, and no column flexbox above may estimate a height through it.
//  * `intrinsicWidthBlocker` walks through a grid parent whose layout-time column sizing does not
//    read the child's contributions and which stretches it in the inline axis (an in-flow block
//    inside such an item is then a `width-depends-on-content` boundary candidate), and
//    `baselineMayBeRead` lets a grid parent read only baseline-aligned items' baselines.
// `HYDRADOM_GRID_ITEM_BOUNDARY_LEGACY=1` = none of it (A/B). `HYDRADOM_GRID_ITEM_DEBUG=1` prints one
// `[GridItemBoundary]` line per accepted or rejected grid item (with the reason).

extension CSSLayoutEngine {
    nonisolated static let gridItemBoundaryLegacy =
        ProcessInfo.processInfo.environment["HYDRADOM_GRID_ITEM_BOUNDARY_LEGACY"] == "1"
    nonisolated static let gridItemDebug = ProcessInfo.processInfo.environment["HYDRADOM_GRID_ITEM_DEBUG"] == "1"

    /// Which items' contributions (indices into `items`) §12 asks for when sizing `tracks` — a
    /// dry run with stand-in values: what the algorithm asks for depends on the track kinds, the
    /// spans, the constraint and whether `available` is nil, never on the values it gets back.
    func gridContributionQueries(_ tracks: [GridSizingTrack], items: [GridSizingItem], available: CGFloat?,
                                 stretchAuto: Bool) -> Set<Int> {
        var t = tracks
        var asked = Set<Int>()
        gridSizeTracks(&t, items: items, gap: 0, available: available, constraint: .none,
                       stretchAuto: stretchAuto, stretchBasis: nil) { i, _ in
            asked.insert(i)
            return 0
        }
        return asked
    }
}

extension IncrementalJob {
    private func isGrid(_ s: ResolvedStyle) -> Bool { s.display == .grid || s.display == .inlineGrid }

    /// Grid container `g` as its layout builds it from its old content box (nil: no box, % padding,
    /// subgrids). The engine's `percentHeightBase` must be what `g` hands its items.
    private func layoutTimeGrid(_ g: HNode, style gs: ResolvedStyle, engine e: CSSLayoutEngine,
                                definiteHeight: CGFloat?) -> (grid: CSSLayoutEngine.GridBuild, cw: CGFloat,
                                                             origin: CGPoint)? {
        guard let gRect = acc.rects[g.id], let box = contentBox(of: g, style: gs) else { return nil }
        if gs.isColumnSubgrid || gs.isRowSubgrid { return nil }
        let bm = e.resolveBoxModel(style: gs, availableWidth: gRect.width)
        var ignored: [(HNode, ResolvedStyle, CGPoint)] = []
        let grid = e.buildGrid(g, style: gs, box: bm, contentWidth: box.w, definiteHeight: definiteHeight,
                               columnGap: gs.usedColumnGap(percentBase: box.w),
                               rowGap: gs.usedRowGap(percentBase: definiteHeight),
                               staticPosition: box.origin, absoluteChildren: &ignored)
        if grid.items.contains(where: { $0.style.isColumnSubgrid || $0.style.isRowSubgrid }) { return nil }
        return (grid, box.w, box.origin)
    }

    /// Grid parent `p` of `a` (an element child): nil when `p`'s layout reads no intrinsic width of
    /// `a` — its column sizing never asks for `a`'s contributions and it stretches `a` in the inline
    /// axis — else why it may.
    func gridParentMeasures(_ a: HNode, in p: HNode, engine e: CSSLayoutEngine) -> String? {
        guard let s = styleMap[a.id], let ps = styleMap[p.id] else { return "no-style" }
        if s.display == .contents { return "contents" }
        let own = s.justifySelf != .auto
        let justify = own ? s.justifySelf : ps.justifyItems
        let replaced = CSSLayoutEngine.replacedElements.contains(a.tagName ?? "")
        if !((justify == .stretch || justify == .auto) && !s.marginAutoLeft && !s.marginAutoRight && !replaced) {
            return "grid-fit-content"
        }
        if let k = gridColumnQueryCache[a.hkey] { return k }
        let saved = e.percentHeightBase
        defer { e.percentHeightBase = saved }
        e.percentHeightBase = nil
        let why: String?
        if let built = layoutTimeGrid(p, style: ps, engine: e, definiteHeight: nil) {
            let grid = built.grid
            if let i = grid.sizingItems.firstIndex(where: { $0.node == a }) {
                let tracks = e.gridAxisSizingTracks(grid, columns: true, base: built.cw)
                let items = grid.sizingItems.map { CSSLayoutEngine.GridSizingItem(start: $0.placedCol, span: $0.colSpan) }
                let asked = e.gridContributionQueries(tracks, items: items, available: built.cw,
                                                      stretchAuto: ps.justifyContent == .flexStart)
                why = asked.contains(i) ? "grid-track-content" : nil
            } else { why = "grid-not-item" }
        } else { why = "grid-unbuilt" }
        gridColumnQueryCache.updateValue(why, forKey: a.hkey)
        return why
    }

    /// Whether a column flexbox above `start` may take a height *estimate* (`measureIntrinsicSize`)
    /// of a subtree holding it: a content-based flex base size its layout path cannot lay out
    /// (a specified height with `flex-basis: content`, a percentage height against a definite base,
    /// a sizing keyword), or an automatic minimum height (not a scroll container). nil when none.
    func heightEstimateBlocker(_ start: HNode) -> String? {
        var a = start
        var steps = 0
        while let p = a.parent, p.nodeType == .element {
            steps += 1
            if steps > 4_000 { return "depth" }
            guard let s = styleMap[a.id], let ps = styleMap[p.id] else { return "no-style" }
            if (ps.display == .flex || ps.display == .inlineFlex) && !isRowFlex(ps) {
                let minAuto = s.minHeight == nil && s.minHeightPercent == nil && s.minHeightCalcExpr == nil
                if minAuto && !isScrollContainer(s) && !CSSLayoutEngine.replacedElements.contains(a.tagName ?? "") {
                    // The automatic minimum reads the content size from the base-size layout only when the
                    // base is content-based and laid out (auto height, auto / content basis).
                    let laidBase: Bool
                    switch s.flexBasis {
                    case .auto, .content: laidBase = heightIsAuto(s)
                    default: laidBase = false
                    }
                    if !laidBase { return "column-auto-min@" + CSSLayoutEngine.label(a) }
                }
                if case .content = s.flexBasis, !heightIsAuto(s) { return "column-content-basis@" + CSSLayoutEngine.label(a) }
                if s.heightSizing != nil { return "column-sizing@" + CSSLayoutEngine.label(a) }
            }
            a = p
        }
        return nil
    }

    /// A stretched grid item B whose row sizing reads its height: nil when that row's size cannot depend
    /// on it. B spans one `auto` row and fills it (no min/max height, so its old margin box is the row's
    /// size S); some other item A of that row, not stretched and not baseline-aligned, has an old margin
    /// box of exactly S and a minimum contribution of S, so A's contributions dominate B's old ones
    /// (each is at most S: with an indefinite height the row reaches its growth limit, the largest
    /// max-content contribution; with a definite one B's minimum contribution is its height, so the base
    /// size already holds it) and B's new ones (checked ≤ S). §12.5 step 2 then gives the row the same
    /// base size and growth limit, and nothing later reads a single-span item of a non-flexible track.
    func stretchedRowHeld(_ b: HNode, style st: ResolvedStyle, index bi: Int, grid: CSSLayoutEngine.GridBuild,
                          rowTracks: [CSSLayoutEngine.GridSizingTrack], container cs: ResolvedStyle,
                          base: CGFloat?, old: CGRect, laid: CGRect, engine e: CSSLayoutEngine) -> String? {
        let item = grid.items[bi]
        guard item.rowSpan == 1, rowTracks.indices.contains(item.placedRow) else { return "span" }
        let r = item.placedRow
        guard rowTracks[r].minFn == .auto, rowTracks[r].maxFn == .auto else { return "track-kind" }
        let noMinMax = (st.minHeight ?? 0) <= 0 && st.minHeightPercent == nil && st.minHeightCalcExpr == nil
            && st.maxHeight == nil && st.maxHeightPercent == nil && st.maxHeightCalcExpr == nil
        guard noMinMax else { return "b-minmax" }
        if base != nil && st.isScrollContainer { return "b-scroll-definite" }
        let s = old.height + st.margin.top + st.margin.bottom
        let hNew = laid.height + st.margin.top + st.margin.bottom
        if hNew > s + 0.01 { return "grew \(Int(s))->\(Int(hNew))" }
        for (j, a) in grid.items.enumerated() where j != bi && a.rowSpan == 1 && a.placedRow == r {
            let n = a.node
            guard n.nodeType == .element, let ast = e.styleMap[n.id]?.style, let ar = acc.rects[n.id] else { continue }
            let al = ast.alignSelf.resolved(cs.alignItems)
            if al == .baseline || al == .lastBaseline { continue }
            let replaced = CSSLayoutEngine.replacedElements.contains(n.tagName ?? "")
            let autoMargins = ast.marginAutoTop || ast.marginAutoBottom
            let autoHeight = e.resolveHeightAgainstCB(style: ast) == nil && ast.heightSizing == nil
            if !autoMargins && al.unreversed == .stretch && autoHeight && !replaced && ast.aspectRatio == nil { continue }
            let mT = ast.marginAutoTop ? 0 : ast.margin.top, mB = ast.marginAutoBottom ? 0 : ast.margin.bottom
            let outer = ar.height + mT + mB
            guard abs(outer - s) < 0.01 else { continue }
            let minimum = e.gridRowMinimum(n, outerHeight: outer, margins: mT + mB, autoMinimum: true)
            if minimum >= s - 0.01 { return nil }
        }
        return "not-held"
    }

    /// Grid item `b`: laid out alone at its old border box when its container's track sizing cannot
    /// change (see the section comment). `ran` = a layout was attempted.
    func relayoutGridItem(_ b: HNode, depth: Int, probe: CSSLayoutEngine, ran: inout Bool) -> Result<Void, RelayoutRejection> {
        func no(_ w: String) -> Result<Void, RelayoutRejection> {
            if CSSLayoutEngine.gridItemDebug {
                let c = b.parent.map { CSSLayoutEngine.label($0) } ?? "-"
                print("[GridItemBoundary] reject \(w) \(CSSLayoutEngine.label(b)) in \(c)")
            }
            return .failure(RelayoutRejection(reason: "griditem-" + w))
        }
        guard let c = b.parent, c.nodeType == .element, let cs = styleMap[c.id], let s0 = styleMap[b.id] else { return no("no-style") }
        guard isGrid(cs) else { return no("parent") }
        guard let old = acc.rects[b.id], let cRect = acc.rects[c.id] else { return no("no-box") }
        if let tag = b.tagName, tag == "html" || tag == "body" { return no("root") }
        if isControlOrReplaced(b, probe: probe) || isControlOrReplaced(c, probe: probe) { return no("replaced") }
        guard s0.position == .static || (s0.position == .relative && !hasInsets(s0)) else { return no("position") }
        guard cs.position != .relative || !hasInsets(cs) else { return no("container-relative") }
        guard !s0.isSkippedContent, s0.aspectRatio == nil else { return no("style") }
        if s0.isColumnSubgrid || s0.isRowSubgrid || cs.isColumnSubgrid || cs.isRowSubgrid { return no("subgrid") }
        let align = s0.alignSelf.resolved(cs.alignItems)
        if align == .baseline || align == .lastBaseline { return no("baseline") }
        if baselineMayBeRead(c) { return no("container-baseline") }
        guard let box = contentBox(of: c, style: cs) else { return no("container-box") }
        let cw = box.w, ch = box.h, co = box.origin
        let cDepth = depth - 1
        let engine = freshEngine()
        if let why = intrinsicWidthBlocker(c, engine: engine) { return no("intrinsic-observed:" + why) }
        if let why = heightEstimateBlocker(c) { return no("height-estimate:" + why) }

        // The percentage-height base C hands its items (`definiteContentHeight ?? crossOverride`).
        var bases: [CGFloat?]
        let cHeightPx = cs.height != nil && cs.heightPercent == nil && cs.heightCalcExpr == nil && cs.heightSizing == nil
        if cHeightPx {
            let (_, cEdgeV) = edges(cs)
            bases = [cs.boxSizing == .borderBox ? max(0, cs.height! - cEdgeV) : cs.height!]
        } else if heightIsAuto(cs), let pp = c.parent, pp.nodeType == .element, let pps = styleMap[pp.id],
                  pps.display == .block || pps.display == .listItem, cs.position != .absolute, cs.position != .fixed {
            bases = [nil]
        } else {
            let cMinMaxH = (cs.minHeight.map { $0 > 0 } ?? false) || cs.minHeightPercent != nil || cs.minHeightCalcExpr != nil
                || cs.maxHeight != nil || cs.maxHeightPercent != nil || cs.maxHeightCalcExpr != nil
            if !heightIsAuto(cs) && cMinMaxH { return no("container-minmax") }
            bases = [nil, ch]
        }

        var first: CSSLayoutEngine?
        var firstSig: [UUID: CGRect] = [:]
        var rowRead = false, stretched = false
        for (vi, base) in bases.enumerated() {
            let e = vi == 0 ? engine : freshEngine()
            e.percentHeightBase = base
            e.stretchedCrossOverride = nil
            // Which contributions C's sizing reads (a dry build: placement reads no used values).
            guard let dry = layoutTimeGrid(c, style: cs, engine: e, definiteHeight: base) else { return no("grid-unbuilt") }
            guard let bi = dry.grid.items.firstIndex(where: { $0.node == b }),
                  let si = dry.grid.sizingItems.firstIndex(where: { $0.node == b }) else { return no("not-item") }
            // Columns: B's contributions must not be read.
            let colTracks = e.gridAxisSizingTracks(dry.grid, columns: true, base: cw)
            let colItems = dry.grid.sizingItems.map { CSSLayoutEngine.GridSizingItem(start: $0.placedCol, span: $0.colSpan) }
            let colAsked = e.gridContributionQueries(colTracks, items: colItems, available: cw,
                                                     stretchAuto: cs.justifyContent == .flexStart)
            if colAsked.contains(si) { return no("column-content") }
            // Rows: whether B's height is read.
            let rowTracks = e.gridAxisSizingTracks(dry.grid, columns: false, base: base)
            let rowItems = dry.grid.items.map { CSSLayoutEngine.GridSizingItem(start: $0.placedRow, span: $0.rowSpan) }
            rowRead = e.gridContributionQueries(rowTracks, items: rowItems, available: base,
                                                stretchAuto: cs.alignContent == .stretch).contains(bi)
            ran = true
            e.pinPassFlags(forSubtree: b)
            // Steps 1-2 as `layoutGridContainer` runs them.
            e.resolveWidthDependentValues(ofChildren: PseudoElementStore.shared.flowChildren(of: c),
                                          containingWidth: cw, depth: depth)
            guard let built = layoutTimeGrid(c, style: cs, engine: e, definiteHeight: base),
                  built.grid.items.count == dry.grid.items.count,
                  built.grid.items.indices.contains(bi), built.grid.items[bi].node == b else { return no("grid-unbuilt") }
            let grid = built.grid
            guard let st = e.styleMap[b.id]?.style else { return no("no-style") }
            switch st.display {
            case .block, .listItem, .flex, .grid: break
            default: return no("display")
            }
            // Step 3: the columns (exactly the old ones: nothing they read changed).
            let run = CSSLayoutEngine.GridLayoutRun()
            if colAsked.isEmpty {
                e.gridSizeColumns(grid, run: run, style: cs, contentWidth: cw, depth: cDepth)
            } else {
                // The other items are measured, which writes boxes of theirs: on an engine of its own
                // (only B's subtree is merged from `e`), with the pass flags over all of C.
                let m = freshEngine()
                m.percentHeightBase = base
                m.stretchedCrossOverride = nil
                m.pinPassFlags(forSubtree: c)
                m.resolveWidthDependentValues(ofChildren: PseudoElementStore.shared.flowChildren(of: c),
                                              containingWidth: cw, depth: depth)
                m.gridSizeColumns(grid, run: run, style: cs, contentWidth: cw, depth: cDepth)
            }
            // Step 4 for B alone.
            let count = grid.items.count
            run.borderX = [CGFloat](repeating: 0, count: count)
            run.availableWidth = run.borderX
            run.outerHeight = run.borderX
            run.marginTop = run.borderX
            run.marginBottom = run.borderX
            run.marginLeft = run.borderX
            run.marginRight = run.borderX
            // B's percentage base is its grid area's (Grid 2 §6.1, `gridPrepareAreaPercentBases`); a
            // percentage height of B's own is laid out again once the rows are sized, which this
            // shortcut does not do: the full pass lays it out.
            e.gridPrepareAreaPercentBases(grid, run: run)
            if !CSSLayoutEngine.gridAreaPercentLegacy, st.heightPercent != nil || st.heightCalcExpr != nil
                || st.minHeightPercent != nil || st.minHeightCalcExpr != nil
                || st.maxHeightPercent != nil || st.maxHeightCalcExpr != nil {
                return no("grid-area-percent")
            }
            e.gridLayoutOneItemInColumns(grid, index: bi, run: run, style: cs, contentOrigin: co, depth: cDepth)
            guard let laid = e.results[b.id] else { return no("no-fresh-box") }
            // Step 6: B's block-axis placement. Its area is unchanged (columns as before; the rows read
            // nothing of B, or B's unchanged height), so it lands at its old y, stretched to its old height.
            let replaced = CSSLayoutEngine.replacedElements.contains(b.tagName ?? "")
            let autoHeight = e.resolveHeightAgainstCB(style: st) == nil && st.heightSizing == nil
            stretched = !(st.marginAutoTop || st.marginAutoBottom) && st.alignSelf.resolved(cs.alignItems).unreversed == .stretch
                && autoHeight && !replaced && st.aspectRatio == nil
            if rowRead {
                if stretched {
                    if let why = stretchedRowHeld(b, style: st, index: bi, grid: grid, rowTracks: rowTracks,
                                                  container: cs, base: base, old: old, laid: laid, engine: e) {
                        return no("row-content-stretched:" + why)
                    }
                } else if abs(laid.height - old.height) >= 0.01 {
                    return no("row-height \(Int(old.height))->\(Int(laid.height))")
                }
            }
            let rel = e.relativeOffset(style: st, availableWidth: cw, rtl: false)
            let target = CGPoint(x: co.x + run.borderX[bi] + rel.width, y: old.minY)
            let dx = target.x - laid.minX, dy = target.y - laid.minY
            if abs(dx) > 0.001 || abs(dy) > 0.001 { e.offsetSubtree(b, dx: dx, dy: dy) }
            if stretched, var r = e.results[b.id], abs(r.height - old.height) > 0.01 {
                let h = old.height
                if st.display == .flex || st.display == .inlineFlex || st.display == .grid || st.display == .inlineGrid {
                    e.gridRelayoutStretchedContainer(b, frame: CGRect(x: r.minX, y: r.minY, width: r.width, height: h),
                                                     available: run.availableWidth[bi], marginLeft: run.marginLeft[bi],
                                                     marginTop: run.marginTop[bi], depth: cDepth)
                } else {
                    r.size.height = h
                    e.results[b.id] = r
                }
            }
            guard e.deferredAbsolutes.isEmpty, e.fixedBoxes.isEmpty, e.stickyBoxes.isEmpty, e.fixedNodeIDs.isEmpty
            else { return no("out-of-flow-escapes") }
            guard let fresh = e.results[b.id] else { return no("no-fresh-box") }
            if abs(fresh.minX - old.minX) >= 0.01 || abs(fresh.minY - old.minY) >= 0.01
                || abs(fresh.width - old.width) >= 0.01 || abs(fresh.height - old.height) >= 0.01 {
                return no("size \(Int(old.minX)),\(Int(old.minY)) \(Int(old.width))x\(Int(old.height))->\(Int(fresh.minX)),\(Int(fresh.minY)) \(Int(fresh.width))x\(Int(fresh.height))")
            }
            e.centreButtonContents(b)
            e.placeOutsideListMarkers()
            if vi == 0 {
                first = e
                firstSig = e.results
            } else if e.results.count != firstSig.count
                        || e.results.contains(where: { k, v in
                            guard let o = firstSig[k] else { return true }
                            return abs(o.minX - v.minX) >= 0.01 || abs(o.minY - v.minY) >= 0.01
                                || abs(o.width - v.width) >= 0.01 || abs(o.height - v.height) >= 0.01 })
                        || e.fragmentRects != first!.fragmentRects {
                return no("height-base-ambiguous")
            }
        }
        guard let laidOut = first else { return no("no-result") }
        if CSSLayoutEngine.gridItemDebug {
            print("[GridItemBoundary] accept \(CSSLayoutEngine.label(b)) \(old) in \(CSSLayoutEngine.label(c)) \(cRect) "
                  + "rowRead=\(rowRead) stretched=\(stretched) bases=\(bases)")
        }
        merge(laidOut, subtree: b, dx: 0, dy: 0)
        return .success(())
    }
}

// MARK: - Time budget of the in-flow boundary search (2026-12-18)

/// What a full layout of each live document last took, so the incremental relayout stops searching for a boundary once
/// the search costs more than it can save. The result is the same either way (a full layout), only sooner.
/// `HYDRADOM_INC_LAYOUT_BUDGET_LEGACY=1` = no time limit (A/B). The flush log names it: `full(fallback: …, time-budget …)`.
nonisolated enum IncrementalLayoutBudget {
    private static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_INC_LAYOUT_BUDGET_LEGACY"] == "1"
    private static let floorNs: UInt64 = 8_000_000
    private static let costs = Mutex<(ns: [UUID: UInt64], order: [UUID])>(([:], []))

    static func noteFullLayout(documentID: UUID, ns: UInt64) {
        guard !legacy else { return }
        costs.withLock { c in
            if c.ns.updateValue(ns, forKey: documentID) == nil {
                c.order.append(documentID)
                if c.order.count > 32 { c.ns.removeValue(forKey: c.order.removeFirst()) }
            }
        }
    }

    /// nil = no limit (no full layout of this document measured yet, or switched off).
    static func limitNs(documentID: UUID) -> UInt64? {
        guard !legacy, let full = costs.withLock({ $0.ns[documentID] }) else { return nil }
        return max(floorNs, full / 2)
    }
}
