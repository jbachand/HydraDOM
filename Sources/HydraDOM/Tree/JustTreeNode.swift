// JustTreeNode.swift — `HNode` on Just's node store (`HYDRADOM_JUST_TREE` builds of the HydraDOM package).
//
// `HNode` is a handle: (the `JustLiveTree` that owns the node, its `JustLiveID`). It declares every member of the
// interface (DOM/HNodeProbe.swift and DOM/HNodeProbe+*.swift) with the same names and meaning as JeffJS's `DOMNode`,
// read through the tree's locked API, so the build worker may read while the JS thread mutates.
//
// LIFETIME RULES
//  * The tree is held `unowned(unsafe)`: copying an HNode is not a retain. **The tree must outlive every HNode taken
//    from it** (a renderer drops its caches before it drops the tree). `HWeakRef` and the interaction statics hold
//    the tree weakly, so they are safe across a dropped tree.
//  * Holding an HNode keeps nothing alive. A node that is gone answers like an empty, parentless comment
//    (`nodeType == .comment`, nil / [] / "" everywhere); writes to it are ignored.
//  * Nodes made by the static factories (`HNode.element(...)` ...) live in `HNode.factoryTree` and stay alive until
//    that tree is dropped or something releases them (`tree.release(_:)`). Nobody in the package calls
//    `tree.releaseDetached()` on its own; it never sweeps a node with a synthetic link (`setParentLink`,
//    `setChildrenLink`, `linkGeneratedBox`). `removeChild` / `replaceChild` keep the removed node alive (held) until
//    released; `clearChildren` and `setTextContent` free what they remove unless something holds it.
//  * Nodes of different trees never link: a mutation across trees is ignored, `==` is false.
//
// SYNTHETIC LINKS: `setParentLink` / `setChildrenLink` / `linkGeneratedBox` are renderer-only links (anonymous table
//  boxes, generated boxes) stored beside the tree (`JustLiveTree.setSyntheticParent/Children`): the real tree,
//  mutation records and the tree's `version` do not change; only the selector epoch moves. Every member below that
//  walks parents or children honours them, as DOMNode did with its stored links.
//
// READ CACHES (2026-12-23): the tree's `embedderStorage` is a `JustTreeReadCache` (JustTreeNode+Selector.swift):
//  the selector matcher's per-node ancestor Bloom filter + language (stamped with `selectorEpoch`) and the
//  `attributes` dictionaries (valid for one tree `attributeVersion`; the filter keeps its last answer), filled and read under the tree's lock. Weak node refs
//  (`HWeakRef`, the interaction state) hold `tree.handle`, never `weak` the tree: a weak reference gives the tree a
//  side table and every retain / release of it (one per member call) then takes the slow path. Switches:
//  `HYDRADOM_JUSTTREE_SELECTOR_CACHE_LEGACY=1`, `HYDRADOM_JUSTTREE_ATTR_CACHE_LEGACY=1`, `HYDRADOM_JUSTTREE_WEAK_TREE_LEGACY=1`.
//
// READ BATCHES (2026-12-23): `withReadBatch { }` holds the tree's lock across a run of reads (`JustLiveTree.withReadBatch`:
//  every member call inside re-enters it; other threads wait for the whole batch, so batches stay one task long). The display-list
//  builder batches each task (text shaping runs `outsideReadBatch`), the cascade each element. `withTreeLock { }` is
//  a plain `tree.withLock` hold for code that takes a lock of its own and then touches the tree (PseudoElementStore
//  takes the tree's lock first, so every thread orders the two locks the same way). DOMNode / HNodeProbe: plain
//  calls. Switches: `HYDRADOM_JUSTTREE_READ_BATCH_LEGACY=1` (all off), `HYDRADOM_JUSTTREE_STYLE_BATCH_LEGACY=1` (cascade only),
//  `HYDRADOM_JUSTTREE_UNBATCHED_TEXT_LEGACY=1` (shaping keeps the hold); Just's `JUST_LIVETREE_HANDOFF=4096` (end-of-batch hand-off, off by default).
//
// DIFFERENCES FROM DOMNode (by design: Just is the browser-accurate tree)
//  * `<template>` children are its contents fragment (`tree.templateContent`), not `children`.
//  * `setAttribute(name:value:)` lowercases on HTML elements only; foreign elements keep the name (DOMNode lowercased
//    always). Lowercase aliases of mixed-case foreign names (`viewbox` -> `viewBox`) are synthesized on read.
//  * `shadowRootInfo` is a snapshot struct `HShadowRootInfo` (same field names as `DOMShadowRootInfo`).
//  * A processing instruction reads as `.comment`, a shadow root as `.documentFragment` (as in DOMNode).

import Foundation
import Just
import Synchronization

public typealias HNodeKey = JustLiveID

nonisolated public struct HNode: Hashable, Identifiable, @unchecked Sendable {
    public unowned(unsafe) let tree: JustLiveTree
    public let lid: JustLiveID

    @inline(__always) public init(tree: JustLiveTree, id: JustLiveID) { self.tree = tree; self.lid = id }

    public enum NodeType: Sendable, Hashable {
        case document
        case documentFragment
        case element
        case text
        case comment
    }

    public enum QuirksMode: String, Sendable {
        case noQuirks
        case quirks
        case limitedQuirks
    }

    @inline(__always) public static func == (a: HNode, b: HNode) -> Bool { a.lid == b.lid && a.tree === b.tree }
    @inline(__always) public func hash(into h: inout Hasher) { h.combine(lid.raw) }
    /// A hashable identity for dictionaries and sets (unique within one tree).
    @inline(__always) public var hkey: HNodeKey { lid }

    /// Runs `body` as one read batch over this node's tree: the reads inside share one hold of the tree's lock
    /// instead of taking it per call (`JustLiveTree.withReadBatch`). `body` must not block on another thread.
    /// `HYDRADOM_JUSTTREE_READ_BATCH_LEGACY=1`: a plain call (every read locks on its own).
    @inline(__always) public func withReadBatch<T>(_ body: () throws -> T) rethrows -> T {
        if HNode.readBatchLegacy { return try body() }
        return try tree.withReadBatch(body)
    }
    /// Holds the tree's (recursive) lock across `body`, writes included: for code that takes a lock of its own and
    /// then reads or writes the tree (take this first, so every thread orders the two locks the same way).
    @inline(__always) public func withTreeLock<T>(_ body: () throws -> T) rethrows -> T {
        if HNode.readBatchLegacy { return try body() }
        return try tree.withLock(body)
    }
    /// Runs `body` with this thread's hold of the tree's lock given up (`JustLiveTree.outsideReadBatch`): work inside a
    /// batch that does not read the tree (text shaping), so other threads may read meanwhile.
    /// `HYDRADOM_JUSTTREE_UNBATCHED_TEXT_LEGACY=1`: the hold is kept.
    @inline(__always) public func outsideReadBatch<T>(_ body: () throws -> T) rethrows -> T {
        if HNode.unbatchedTextLegacy { return try body() }
        return try tree.outsideReadBatch(body)
    }
    static let unbatchedTextLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_UNBATCHED_TEXT_LEGACY"] == "1"
        if on { print("[JustTree] text shaping keeps the read batch's hold (HYDRADOM_JUSTTREE_UNBATCHED_TEXT_LEGACY=1)") }
        return on
    }()
    static let readBatchLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_READ_BATCH_LEGACY"] == "1"
        HydraConsole.banner(on, on ? "[JustTree] read batches off: every read locks (HYDRADOM_JUSTTREE_READ_BATCH_LEGACY=1)"
                 : "[JustTree] read batches on")
        return on
    }()

    @inline(__always) func wrap(_ id: JustLiveID) -> HNode { HNode(tree: tree, id: id) }
    @_disfavoredOverload @inline(__always) func wrap(_ id: JustLiveID?) -> HNode? { id.map { HNode(tree: tree, id: $0) } }
    @inline(__always) func wrap(_ ids: [JustLiveID]) -> [HNode] { ids.map { HNode(tree: tree, id: $0) } }
    @inline(__always) func sameTree(_ o: HNode) -> Bool { o.tree === tree }

    // MARK: identity and kind

    /// Stable for the node's life; unique in the process (the tree's random instance id + the node id).
    public var id: UUID {
        let p = tree.instanceID, n = lid.raw
        return UUID(uuid: (
            UInt8(truncatingIfNeeded: p >> 56), UInt8(truncatingIfNeeded: p >> 48),
            UInt8(truncatingIfNeeded: p >> 40), UInt8(truncatingIfNeeded: p >> 32),
            UInt8(truncatingIfNeeded: p >> 24), UInt8(truncatingIfNeeded: p >> 16),
            UInt8(truncatingIfNeeded: p >> 8), UInt8(truncatingIfNeeded: p),
            UInt8(truncatingIfNeeded: n >> 56), UInt8(truncatingIfNeeded: n >> 48),
            UInt8(truncatingIfNeeded: n >> 40), UInt8(truncatingIfNeeded: n >> 32),
            UInt8(truncatingIfNeeded: n >> 24), UInt8(truncatingIfNeeded: n >> 16),
            UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)))
    }

    /// False once the node is gone.
    public var isAlive: Bool { tree.isAlive(lid) }

    public var nodeType: NodeType {
        switch tree.nodeType(lid) {
        case .document: return .document
        case .documentFragment, .shadowRoot: return .documentFragment
        case .element: return .element
        case .text: return .text
        case .comment, .processingInstruction, .documentType, .none: return .comment
        }
    }
    /// Element name as the parser gave it (lowercase for HTML; authored case for SVG's `linearGradient` …).
    public var tagName: String? { tree.localName(lid) }
    public var lowercasedTagName: String? { tree.lowercasedLocalName(lid) }
    /// nil = HTML.
    public var namespaceURI: String? {
        guard let ns = tree.namespaceURI(lid), ns != HNode.htmlNamespace else { return nil }
        return ns
    }
    public var isHTMLNamespace: Bool { namespaceURI == nil }
    public var isDocumentType: Bool { tree.nodeType(lid) == .documentType }
    public var doctypeName: String { tree.doctypeName(lid) }
    public var doctypePublicId: String { tree.doctypePublicId(lid) }
    public var doctypeSystemId: String { tree.doctypeSystemId(lid) }
    public var doctype: HNode? { wrap(tree.doctype(lid)) }
    public var quirksMode: QuirksMode {
        switch tree.quirksMode(lid) {
        case .noQuirks: return .noQuirks
        case .quirks: return .quirks
        case .limitedQuirks: return .limitedQuirks
        }
    }
    public var compatMode: String { quirksMode == .quirks ? "BackCompat" : "CSS1Compat" }
    /// Sets a document's quirks mode (a frame's `document.write` re-parse, an `srcdoc` document).
    public func setQuirksMode(_ mode: QuirksMode) {
        switch mode {
        case .noQuirks: tree.setQuirksMode(lid, .noQuirks)
        case .quirks: tree.setQuirksMode(lid, .quirks)
        case .limitedQuirks: tree.setQuirksMode(lid, .limitedQuirks)
        }
    }
    public var isVoid: Bool { tagName.map { HNode.voidElements.contains($0) } ?? false }
    public var isInlineElement: Bool { tagName.map { HNode.inlineElements.contains($0) } ?? false }
    public var isBlockElement: Bool { tagName.map { HNode.blockElements.contains($0) } ?? false }

    // MARK: tree

    /// The parent; a shadow root's parent is its host (the shadow-including parent); a synthetic link wins.
    public var parent: HNode? { wrap(tree.linkedParent(lid)) }
    public var children: [HNode] {
        if HNode.childrenLegacy { return wrap(tree.linkedChildren(lid)) }
        // One lock, one allocation (no intermediate id array); the array is kept per selector epoch
        // (`JustTreeReadCache.children`), so layout's repeated child walks share it.
        let t = tree
        return t.withLock {
            if JustTreeReadCache.childCacheLegacy { return makeChildren() }
            return JustTreeReadCache.of(t).children(lid) { makeChildren() }
        }
    }
    private func makeChildren() -> [HNode] {
        let t = tree
        var out: [HNode] = []
        out.reserveCapacity(t.linkedChildCount(lid))
        t.forEachLinkedChild(lid) { out.append(HNode(tree: t, id: $0)) }
        return out
    }
    /// `HYDRADOM_JUSTTREE_CHILDREN_LEGACY=1`: `children` maps the tree's id array (two allocations per call).
    static let childrenLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_CHILDREN_LEGACY"] == "1"
        if on { print("[JustTree] children: legacy id-array map (HYDRADOM_JUSTTREE_CHILDREN_LEGACY=1)") }
        return on
    }()
    public var childElements: [HNode] {
        tree.withLock {
            if let k = tree.syntheticChildren(lid) { return wrap(k.filter { tree.nodeType($0) == .element }) }
            return wrap(tree.childElements(lid))
        }
    }
    public var firstChildNode: HNode? {
        tree.withLock {
            if let k = tree.syntheticChildren(lid) { return wrap(k.first) }
            return wrap(tree.firstChild(lid))
        }
    }
    public var lastChildNode: HNode? {
        tree.withLock {
            if let k = tree.syntheticChildren(lid) { return wrap(k.last) }
            return wrap(tree.lastChild(lid))
        }
    }
    public func childBefore(_ node: HNode) -> HNode? {
        guard sameTree(node) else { return nil }
        return tree.withLock {
            if let k = tree.syntheticChildren(lid) {
                guard let i = k.firstIndex(of: node.lid), i > 0 else { return nil }
                return wrap(k[i - 1])
            }
            guard tree.parent(node.lid) == lid else { return nil }
            return wrap(tree.previousSibling(node.lid))
        }
    }
    /// (index among all children, index among element children, element-children count); nil without a parent.
    public func siblingPosition() -> (parent: HNode, index: Int, elementIndex: Int, elementCount: Int)? {
        tree.withLock {
            if let sp = tree.syntheticParent(lid) {
                // A synthetic node sits among its parent's children only if that list names it (DOMNode's rule).
                guard let p = sp else { return nil }
                let kids = tree.linkedChildren(p)
                guard let i = kids.firstIndex(of: lid) else { return nil }
                var ei = 0, total = 0
                for (k, c) in kids.enumerated() where tree.nodeType(c) == .element {
                    if k < i { ei += 1 }
                    total += 1
                }
                return (wrap(p), i, ei, total)
            }
            guard let p = tree.parent(lid), let pos = tree.siblingPosition(lid) else { return nil }
            return (wrap(p), pos.index, pos.elementIndex, pos.elementCount)
        }
    }
    public func neighbors(of child: HNode) -> (previous: HNode?, next: HNode?)? {
        guard sameTree(child) else { return nil }
        return tree.withLock {
            if let k = tree.syntheticChildren(lid) {
                guard let i = k.firstIndex(of: child.lid) else { return nil }
                return (i > 0 ? wrap(k[i - 1]) : nil, i + 1 < k.count ? wrap(k[i + 1]) : nil)
            }
            guard tree.parent(child.lid) == lid else { return nil }
            return (wrap(tree.previousSibling(child.lid)), wrap(tree.nextSibling(child.lid)))
        }
    }
    public func sibling(offset: Int) -> HNode? {
        tree.withLock {
            if tree.syntheticParent(lid) == nil { return wrap(tree.sibling(lid, offset: offset)) }
            guard let pos = siblingPosition() else { return nil }
            let kids = pos.parent.children
            let t = pos.index + offset
            return t >= 0 && t < kids.count ? kids[t] : nil
        }
    }
    public func elementSibling(forward: Bool) -> HNode? {
        tree.withLock {
            if tree.syntheticParent(lid) == nil { return wrap(tree.elementSibling(lid, forward: forward)) }
            guard let pos = siblingPosition() else { return nil }
            let kids = pos.parent.children
            let step = forward ? 1 : -1
            var i = pos.index + step
            while i >= 0 && i < kids.count {
                if kids[i].nodeType == .element { return kids[i] }
                i += step
            }
            return nil
        }
    }
    /// Pre-order descendant elements (a snapshot taken first: `body` runs without the tree's lock).
    public func forEachDescendantElement(_ body: (HNode) -> Void) {
        for n in allDescendantElements() { body(n) }
    }
    public func allDescendantElements() -> [HNode] {
        tree.withLock {
            guard let k = tree.syntheticChildren(lid) else { return wrap(tree.descendantElements(lid)) }
            var out: [HNode] = []
            for c in k where tree.nodeType(c) == .element {
                out.append(wrap(c))
                out.append(contentsOf: wrap(tree.descendantElements(c)))
            }
            return out
        }
    }
    /// DOM "node document" for a detached subtree's top (nil = the page document).
    public var nodeDocument: HNode? {
        tree.withLock {
            guard let d = tree.ownerDocument(lid), d != tree.document else { return nil }
            return wrap(d)
        }
    }
    /// The document the node belongs to, as Just reads it (JustDOMAdapter's `justOwnerDocument`; nil for a document).
    public var justOwnerDocument: HNode? {
        tree.withLock {
            if tree.nodeType(lid) == .document || !tree.isAlive(lid) { return nil }
            // Its tree's document first (a node inside a document's tree belongs to it) ...
            if let top = tree.root(lid, composed: true), top != lid, tree.nodeType(top) == .document { return wrap(top) }
            // ... else its node document (the arena records one for every node made for a document).
            return wrap(tree.ownerDocument(lid))
        }
    }

    // MARK: attributes and text

    /// Every attribute plus a lowercase alias for each mixed-case name that has no attribute of its own
    /// (`viewbox` for `viewBox`), as DOMNode stores them. A form control's "value" / "checked" / "selected" answer
    /// its state while `FormControlState` holds an overlay for it (the tree keeps the content attributes Just's DOM
    /// reads); `contentAttributeValue` is the content attribute.
    public var attributes: [String: String] {
        var d = contentAttributes
        if FormControlState.overlayCount.load(ordering: .relaxed) != 0 { FormControlState.shared.applyOverlay(self, to: &d) }
        return d
    }
    private var contentAttributes: [String: String] {
        if JustTreeReadCache.attributesLegacy { return uncachedAttributes }
        return tree.withLock {
            guard tree.nodeType(lid) == .element else { return uncachedAttributes }
            guard tree.attributeCount(lid) > 0 else { return [:] }
            return JustTreeReadCache.of(tree).attributes(lid, tree: tree) { uncachedAttributes }
        }
    }
    private var uncachedAttributes: [String: String] {
        let pairs = tree.attributes(lid)
        var d = [String: String](minimumCapacity: pairs.count)
        for (k, v) in pairs where d[k] == nil { d[k] = v }
        for (k, v) in pairs where HNode.hasASCIIUpper(k) {
            let lower = HNode.asciiLower(k)
            if d[lower] == nil { d[lower] = v }
        }
        return d
    }
    /// The attribute as the renderer reads it: a form control's state for "value" / "checked" / "selected" while
    /// it has an overlay (`FormControlState`), else the content attribute.
    public func attributeValue(_ name: String) -> String? {
        if case .some(let state) = FormControlState.overlay(self, name) { return state }
        return tree.attribute(lid, name, ignoringASCIICase: !HNode.hasASCIIUpper(name))
    }
    public func hasAttributeValue(_ name: String) -> Bool {
        if case .some(let state) = FormControlState.overlay(self, name) { return state != nil }
        return tree.hasAttribute(lid, name, ignoringASCIICase: !HNode.hasASCIIUpper(name))
    }
    /// The content attribute, never the control state (attribute selectors, `:default`).
    public func contentAttributeValue(_ name: String) -> String? {
        tree.attribute(lid, name, ignoringASCIICase: !HNode.hasASCIIUpper(name))
    }
    public var aliasAttributeKeys: Set<String> {
        let names = tree.attributeNames(lid)
        let real = Set(names)
        var out = Set<String>()
        for k in names where HNode.hasASCIIUpper(k) {
            let lower = HNode.asciiLower(k)
            if !real.contains(lower) { out.insert(lower) }
        }
        return out
    }
    public var enumerableAttributes: [String: String] {
        var d: [String: String] = [:]
        for (k, v) in tree.attributes(lid) where d[k] == nil { d[k] = v }
        return d
    }
    public var orderedAttributeNames: [String] { tree.attributeNames(lid) }
    public var orderedAttributes: [(name: String, value: String)] { tree.attributes(lid) }
    public func tokenList(for attribute: String) -> [String] {
        if attribute == "class" { return classNames }
        return HNode.orderedTokenSet(attributeValue(attribute.lowercased()) ?? "")
    }
    public var relList: [String] { tokenList(for: "rel") }
    public var headersList: [String] { tokenList(for: "headers") }
    public var classList: Set<String> { Set(classNames) }
    public var classNames: [String] { tree.classNames(lid) }
    public func hasClass(_ name: String) -> Bool { tree.hasClass(lid, name) }
    public var idAttribute: String? { tree.idAttribute(lid) }
    public var inlineStyle: String? { attributeValue("style") }
    /// Text / comment data (nil for other nodes).
    public var textContent: String? {
        if JustTreeReadCache.textCacheLegacy { return tree.data(lid) }
        return tree.withLock { JustTreeReadCache.of(tree).text(lid, tree: tree) { tree.data(lid) } }
    }
    public var textDescendants: String {
        tree.withLock {
            if let k = tree.syntheticChildren(lid) {
                return k.map { c -> String in
                    if let t = tree.localName(c), HNode.nonVisibleTextTags.contains(t) { return "" }
                    return tree.descendantText(c, skippingElementsNamed: HNode.nonVisibleTextTags)
                }.joined()
            }
            return tree.descendantText(lid, skippingElementsNamed: HNode.nonVisibleTextTags)
        }
    }
    public var rawTextDescendants: String {
        tree.withLock {
            if let k = tree.syntheticChildren(lid) { return k.map { tree.descendantText($0) }.joined() }
            return tree.descendantText(lid)
        }
    }
    /// The `lang` that applies (lowercased), inherited (through a synthetic parent too).
    public var language: String? {
        switch selectorLanguageID(HNode.selectorEpoch) {
        case DOMLanguageTable.none: return nil
        case DOMLanguageTable.unknown: return ""
        case DOMLanguageTable.uncached: return uncachedLanguage()
        case let id: return DOMLanguageTable.shared.tag(id)
        }
    }
    /// HTML "already started" (`<script>`).
    public var scriptAlreadyStarted: Bool {
        get { tree.scriptAlreadyStarted(lid) }
        nonmutating set { tree.setScriptAlreadyStarted(lid, newValue) }
    }
    /// HTML "non-blocking" (`<script>`; true for every other node, DOMNode's default).
    public var scriptNonBlocking: Bool {
        get {
            tree.withLock {
                tree.localName(lid) == "script" && tree.isHTMLElement(lid) ? tree.scriptNonBlocking(lid) : true
            }
        }
        nonmutating set { tree.setScriptNonBlocking(lid, newValue) }
    }

    static let nonVisibleTextTags: Set<String> = ["style", "script", "noscript", "template", "datalist"]

    @inline(__always) static func hasASCIIUpper(_ s: String) -> Bool { s.utf8.contains { $0 >= 0x41 && $0 <= 0x5A } }
    static func asciiLower(_ s: String) -> String {
        String(decoding: s.utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 }, as: UTF8.self)
    }

    // MARK: shadow DOM and the flat tree

    public var shadowRoot: HNode? { wrap(tree.shadowRoot(lid)) }
    public var shadowRootInfo: HShadowRootInfo? {
        tree.withLock {
            guard let i = tree.shadowInfo(lid) else { return nil }
            return HShadowRootInfo(host: wrap(i.host.isNone ? nil : i.host), mode: i.open ? "open" : "closed",
                                   delegatesFocus: i.delegatesFocus,
                                   slotAssignment: i.manualAssignment ? "manual" : "named",
                                   clonable: i.clonable, serializable: i.serializable, declarative: i.declarative)
        }
    }
    public var isShadowRoot: Bool { tree.nodeType(lid) == .shadowRoot }
    public var shadowHost: HNode? { wrap(tree.shadowHost(lid)) }
    /// The shadow root this node's tree belongs to (walking the shadow-including parents, the node excluded).
    public var containingShadowRoot: HNode? {
        guard HNode.anyShadowRoots else { return nil }
        return tree.withLock {
            var cur = tree.linkedParent(lid)
            while let c = cur {
                if tree.nodeType(c) == .shadowRoot { return wrap(c) }
                cur = tree.linkedParent(c)
            }
            return nil
        }
    }
    /// DOM "get the root" (a shadow root stops the walk unless `composed`).
    public func rootNode(composed: Bool) -> HNode {
        tree.withLock {
            var top = lid
            while true {
                if !composed, tree.nodeType(top) == .shadowRoot { return wrap(top) }
                guard let p = tree.linkedParent(top) else { return wrap(top) }
                top = p
            }
        }
    }
    /// The DOM-tree parent (a shadow root has none).
    public var domParent: HNode? {
        tree.withLock {
            if let sp = tree.syntheticParent(lid) { return wrap(sp) }
            return wrap(tree.parent(lid))
        }
    }
    public var isSlotElement: Bool { tree.isSlot(lid) }
    public var slotName: String { attributeValue("name") ?? "" }
    public var slottableName: String { nodeType == .element ? (attributeValue("slot") ?? "") : "" }
    public var isSlottable: Bool {
        switch tree.nodeType(lid) {
        case .element, .text: return true
        default: return false
        }
    }
    public var assignedNodes: [HNode] {
        guard HNode.anyShadowRoots else { return [] }
        return wrap(tree.assignedNodes(lid))
    }
    public var flattenedAssignedNodes: [HNode] {
        tree.withLock {
            guard tree.isSlot(lid) else { return [] }
            let flat = HNode.anyShadowRoots ? tree.assignedNodes(lid, flatten: true) : []
            if !flat.isEmpty || containingShadowRoot != nil { return wrap(flat) }
            // Outside a shadow tree DOMNode answers the slot's own slottable children.
            return children.filter { $0.isSlottable }
        }
    }
    public var assignedSlotNode: HNode? {
        guard HNode.anyShadowRoots else { return nil }
        return wrap(tree.assignedSlot(lid))
    }
    public var flatTreeChildren: [HNode] {
        guard HNode.anyShadowRoots else { return children }
        return tree.withLock {
            if tree.syntheticChildren(lid) != nil { return children }
            return wrap(tree.flatTreeChildren(lid))
        }
    }
    public var flatTreeParent: HNode? {
        guard HNode.anyShadowRoots else { return parent }
        return tree.withLock {
            if let sp = tree.syntheticParent(lid) { return wrap(sp) }
            return wrap(tree.flatTreeParent(lid))
        }
    }
    public var isUnslottedLightChild: Bool {
        guard HNode.anyShadowRoots else { return false }
        return tree.isUnslottedLightChild(lid)
    }

    // MARK: selectors (Just's matcher, with the process-wide interaction state)

    private func syncInteraction() { tree.setInteraction(HNodeInteractionState.shared.snapshot(for: tree)) }

    public func querySelector(_ selector: String) -> HNode? {
        tree.withLock { syncInteraction(); return wrap(tree.querySelector(lid, selector)) }
    }
    public func querySelectorAll(_ selector: String) -> [HNode] {
        tree.withLock { syncInteraction(); return wrap(tree.querySelectorAll(lid, selector)) }
    }
    public func matchesSelector(_ selector: String, scope: HNode? = nil) -> Bool {
        tree.withLock {
            guard tree.nodeType(lid) == .element else { return false }
            syncInteraction()
            let s = scope.flatMap { sameTree($0) ? $0.lid : nil }
            return tree.matches(lid, selector, scope: s) ?? false
        }
    }
    public func closestMatching(_ selector: String) -> HNode? {
        tree.withLock { syncInteraction(); return wrap(tree.closest(lid, selector)) }
    }
}

/// A shadow root's record (a snapshot; field names as `DOMShadowRootInfo`).
nonisolated public struct HShadowRootInfo: Sendable, Equatable {
    public let host: HNode?
    /// "open" or "closed".
    public let mode: String
    public let delegatesFocus: Bool
    /// "named" or "manual".
    public let slotAssignment: String
    public let clonable: Bool
    public let serializable: Bool
    public let declarative: Bool
}
