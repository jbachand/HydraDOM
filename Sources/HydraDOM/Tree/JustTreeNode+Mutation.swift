// JustTreeNode+Mutation.swift — renderer-side writes, factories, synthetic links, constants, the process-wide
// interaction state and `HWeakRef`, for `HNode` on the Just tree (see JustTreeNode.swift for the lifetime rules).

import Foundation
import Just

nonisolated extension HNode {

    // MARK: mutation (renderer-side writes: form state, generated nodes, media). Across trees: ignored.

    public func appendChild(_ child: HNode) {
        guard sameTree(child) else { return }
        tree.appendChild(child.lid, to: lid)
    }
    /// Removes `child` if it is a child; the tree keeps it alive (held) until released.
    public func removeChild(_ child: HNode) {
        guard sameTree(child) else { return }
        tree.withLock {
            guard tree.parent(child.lid) == lid else { return }
            tree.remove(child.lid)
        }
    }
    /// Inserts before `before`; appends when `before` is not a child (DOMNode's fallback).
    public func insertChild(_ child: HNode, before: HNode) {
        guard sameTree(child) else { return }
        tree.withLock {
            let ref: JustLiveID? = sameTree(before) && tree.parent(before.lid) == lid ? before.lid : nil
            tree.insert(child.lid, into: lid, before: ref)
        }
    }
    /// Inserts after `after`; appends when `after` is not a child.
    public func insertChild(_ child: HNode, after: HNode) {
        guard sameTree(child) else { return }
        tree.withLock {
            let ref: JustLiveID? = sameTree(after) && tree.parent(after.lid) == lid ? tree.nextSibling(after.lid) : nil
            tree.insert(child.lid, into: lid, before: ref)
        }
    }
    /// Inserts at `index` (clamped to the end).
    public func insertChild(_ child: HNode, at index: Int) {
        guard sameTree(child) else { return }
        tree.withLock {
            let kids = tree.children(lid)
            let ref: JustLiveID? = index >= 0 && index < kids.count ? kids[index] : nil
            tree.insert(child.lid, into: lid, before: ref)
        }
    }
    /// Replaces `old` (a child) by `new`, in order; returns `old` (held), or nil when `old` is not a child.
    @discardableResult public func replaceChild(_ old: HNode, with new: [HNode]) -> HNode? {
        guard sameTree(old) else { return nil }
        return tree.withLock {
            guard tree.parent(old.lid) == lid else { return nil }
            for n in new where sameTree(n) && n.lid != old.lid { tree.insert(n.lid, into: lid, before: old.lid) }
            if !new.contains(old) { tree.remove(old.lid) }
            return old
        }
    }
    /// Removes every child; what nothing holds is freed.
    public func clearChildren() { tree.removeAllChildren(lid, hold: false) }
    /// `setAttribute`: HTML elements lowercase the name, foreign elements keep it.
    public func setAttribute(name: String, value: String) { tree.setAttribute(lid, name, value) }
    public func removeAttribute(name: String) { tree.removeAttribute(lid, name) }
    public func setAttributePreservingCase(name: String, value: String) {
        tree.setAttribute(lid, name, value, preservingCase: true)
    }
    public func removeAttributePreservingCase(name: String) { tree.removeAttribute(lid, name, preservingCase: true) }
    public func setTextContent(_ text: String?) { tree.setTextContent(lid, text ?? "") }
    @discardableResult
    public func attachShadowRoot(mode: String, delegatesFocus: Bool = false, slotAssignment: String = "named",
                                 clonable: Bool = false, serializable: Bool = false, declarative: Bool = false) -> HNode? {
        let options = JustShadowOptions(open: mode == "open", delegatesFocus: delegatesFocus,
                                        manualAssignment: slotAssignment == "manual", clonable: clonable,
                                        serializable: serializable, declarative: declarative)
        return wrap(tree.attachShadow(lid, options))
    }
    public func assignSlottables(_ nodes: [HNode]) { tree.assignSlot(lid, nodes.filter { sameTree($0) }.map(\.lid)) }

    // MARK: synthetic links (renderer-only; the real tree does not change)

    /// Points a synthetic (never inserted) node's parent at `parent` without making it one of `parent`'s children
    /// (layout's anonymous table boxes).
    public func setParentLink(_ parent: HNode?) {
        if let p = parent, !sameTree(p) { return }
        tree.setSyntheticParent(lid, parent?.lid)
    }
    /// Gives a synthetic (never inserted) node `children` as its children without detaching them from their
    /// real parents (layout's anonymous table cells).
    public func setChildrenLink(_ children: [HNode]) {
        tree.setSyntheticChildren(lid, children.filter { sameTree($0) }.map(\.lid))
    }
    /// Points this detached generated box (`::before` / `::after` / `::marker`) at `origin` as its parent without
    /// adding it to `origin`'s children (CSSPseudoElements).
    public func linkGeneratedBox(to origin: HNode) { setParentLink(origin) }

    // MARK: factories (detached nodes in `HNode.factoryTree`, alive until released or the tree is dropped)

    public static func document() -> HNode { let t = factoryTree; return HNode(tree: t, id: t.createDocument()) }
    public static func documentFragment() -> HNode { let t = factoryTree; return HNode(tree: t, id: t.createFragment()) }
    /// DOMNode's rule: the tag is lowercased unless `preserveCase`, whatever the namespace; attribute names are kept.
    public static func element(tag: String, attributes: [String: String] = [:], preserveCase: Bool = false,
                               namespace: String? = nil) -> HNode {
        let t = factoryTree
        return t.withLock {
            let name = preserveCase ? tag : tag.lowercased()
            let id = t.createElement(name, namespaceURI: namespace, preservingCase: true)
            for key in attributes.keys.sorted() { t.setAttribute(id, key, attributes[key]!, preservingCase: true) }
            return HNode(tree: t, id: id)
        }
    }
    public static func text(_ content: String) -> HNode { let t = factoryTree; return HNode(tree: t, id: t.createText(content)) }
    public static func comment(_ content: String) -> HNode { let t = factoryTree; return HNode(tree: t, id: t.createComment(content)) }

    /// The tree the static factories create into. Set it to the page's tree before rendering (nodes of different trees
    /// never link); the default is one process-wide scratch tree.
    public static var factoryTree: JustLiveTree {
        get { HNodeFactoryBox.shared.tree }
        set { HNodeFactoryBox.shared.tree = newValue }
    }

    // MARK: constants and string helpers (no node involved)

    public static let htmlNamespace = "http://www.w3.org/1999/xhtml"
    public static let svgNamespace = "http://www.w3.org/2000/svg"
    public static let mathmlNamespace = "http://www.w3.org/1998/Math/MathML"
    public static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr"
    ]
    public static let inlineElements: Set<String> = [
        "a", "abbr", "b", "bdi", "bdo", "br", "cite", "code", "data",
        "em", "i", "kbd", "mark", "q", "s", "samp", "small", "span",
        "strong", "sub", "sup", "time", "u", "var"
    ]
    public static let blockElements: Set<String> = [
        "address", "article", "aside", "blockquote", "canvas", "details", "dialog",
        "dd", "div", "dl", "dt", "fieldset", "figcaption", "figure",
        "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header",
        "hgroup", "hr", "li", "main", "nav", "noscript", "ol", "p", "pre",
        "section", "table", "tfoot", "ul", "video"
    ]
    public static let tokenListAttributes: Set<String> = [
        "class", "rel", "headers", "sandbox", "itemprop", "ping", "for"
    ]
    @inline(__always)
    public static func isASCIIWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\u{0C}" || scalar == "\r"
    }
    @inline(__always)
    public static func isASCIIWhitespace(_ ch: Character) -> Bool {
        guard let first = ch.unicodeScalars.first else { return false }
        return isASCIIWhitespace(first)
    }
    public static func splitASCIIWhitespace(_ value: String) -> [String] {
        var result: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            if isASCIIWhitespace(scalar) {
                if !current.isEmpty { result.append(String(current)); current = String.UnicodeScalarView() }
            } else {
                current.append(scalar)
            }
        }
        if !current.isEmpty { result.append(String(current)) }
        return result
    }
    public static func orderedTokenSet(_ value: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for token in splitASCIIWhitespace(value) where seen.insert(token).inserted { result.append(token) }
        return result
    }

    // MARK: shadow DOM statics

    /// True once any tree has (or may have) a shadow root.
    public static var anyShadowRoots: Bool { JustLiveTree.anyShadowRoots }
    public static let shadowHostTags: Set<String> = [
        "article", "aside", "blockquote", "body", "div", "footer", "h1", "h2", "h3", "h4", "h5", "h6",
        "header", "main", "nav", "p", "section", "span",
    ]
    /// HTML §4.13.2 "valid custom element name" (DOMNode's ASCII approximation).
    public static func isValidCustomElementName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first >= "a", first <= "z", name.contains("-") else { return false }
        for u in name.unicodeScalars where u >= "A" && u <= "Z" { return false }
        switch name {
        case "annotation-xml", "color-profile", "font-face", "font-face-src", "font-face-uri",
             "font-face-format", "font-face-name", "missing-glyph":
            return false
        default:
            return true
        }
    }

    // MARK: selector epoch

    /// Bumped by every tree write (and synthetic link) anywhere in the process (a cache stamp).
    public static var selectorEpoch: UInt64 { JustLiveTree.globalEpoch }
    public static func bumpSelectorEpoch() { JustLiveTree.bumpGlobalEpoch() }

    // MARK: interaction state the host sets (:hover, :focus, :active, :target, :defined); process-wide

    public static var hoveredNode: HNode? {
        get { HNodeInteractionState.shared.get(\.hovered) }
        set { HNodeInteractionState.shared.set(\.hovered, newValue) }
    }
    public static var focusedNode: HNode? {
        get { HNodeInteractionState.shared.get(\.focused) }
        set { HNodeInteractionState.shared.set(\.focused, newValue) }
    }
    public static var activeNode: HNode? {
        get { HNodeInteractionState.shared.get(\.active) }
        set { HNodeInteractionState.shared.set(\.active, newValue) }
    }
    public static var focusVisible: Bool {
        get { HNodeInteractionState.shared.focusVisible }
        set { HNodeInteractionState.shared.focusVisible = newValue }
    }
    public static var targetFragment: String? {
        get { HNodeInteractionState.shared.targetFragment }
        set { HNodeInteractionState.shared.targetFragment = newValue }
    }
    public static var definedCustomElements: Set<String> {
        get { HNodeInteractionState.shared.definedCustomElements }
        set { HNodeInteractionState.shared.definedCustomElements = newValue }
    }
    public static func resetInteractionState() { HNodeInteractionState.shared.reset() }
}

/// `weak var` for an `HNode`: holds the tree's liveness handle and the node by id; nil once either is gone.
/// It keeps `JustLiveTree.handle`, not a `weak` reference to the tree: a weak reference would give the tree a
/// side table and send every retain / release of it (one per HNode member call) down the slow path.
/// `HYDRADOM_JUSTTREE_WEAK_TREE_LEGACY=1` = the old `weak var tree`.
@propertyWrapper
nonisolated public struct HWeakRef {
    private var handle: JustLiveTreeHandle?
    private weak var weakTree: JustLiveTree?
    private var lid: JustLiveID
    public init(wrappedValue: HNode?) {
        handle = nil
        lid = wrappedValue?.lid ?? JustLiveID.none
        store(wrappedValue?.tree)
    }
    private mutating func store(_ t: JustLiveTree?) {
        if HNode.weakTreeLegacy { weakTree = t; handle = nil } else { handle = t?.handle; weakTree = nil }
    }
    /// The node's key without the liveness check (no tree lock: a main-thread scroll frame must not wait for the
    /// page thread); nil when it never held a node. The node may be gone.
    public var unverifiedKey: HNodeKey? { lid.isNone ? nil : lid }
    /// The node without its liveness check (no tree lock): nil once its tree is gone, else the node, which may have
    /// been removed meanwhile (its reads then answer as a removed node's). For main-thread code that only hands the
    /// node on (to the page thread) or compares it, so it never waits for the page thread's hold of the tree.
    public var unverifiedNode: HNode? {
        guard !lid.isNone else { return nil }
        if let h = handle { return h.isAlive ? HNode(tree: h.tree, id: lid) : nil }
        return weakTree.map { HNode(tree: $0, id: lid) }
    }
    public var wrappedValue: HNode? {
        get {
            guard !lid.isNone else { return nil }
            if let h = handle {
                guard h.isAlive, h.tree.isAlive(lid) else { return nil }
                return HNode(tree: h.tree, id: lid)
            }
            guard let t = weakTree, t.isAlive(lid) else { return nil }
            return HNode(tree: t, id: lid)
        }
        set {
            lid = newValue?.lid ?? JustLiveID.none
            store(newValue?.tree)
        }
    }
}

nonisolated extension HNode {
    /// `HYDRADOM_JUSTTREE_WEAK_TREE_LEGACY=1`: `HWeakRef` and the interaction state hold the tree `weak` (side table).
    static let weakTreeLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_WEAK_TREE_LEGACY"] == "1"
        HydraConsole.banner(on, "[JustTree] weak node refs hold \(on ? "the tree weakly (HYDRADOM_JUSTTREE_WEAK_TREE_LEGACY=1)" : "the tree's handle")")
        return on
    }()
}

/// The factories' tree (lock-protected; created on first use).
nonisolated final class HNodeFactoryBox: @unchecked Sendable {
    static let shared = HNodeFactoryBox()
    private let lock = NSLock()
    private var current: JustLiveTree?
    var tree: JustLiveTree {
        get {
            lock.lock(); defer { lock.unlock() }
            if let t = current { return t }
            let t = JustLiveTree()
            current = t
            return t
        }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
}

/// The host-settable selector state (DOMInteractionState's counterpart). Nodes are kept as (weak tree, id).
nonisolated final class HNodeInteractionState: @unchecked Sendable {
    static let shared = HNodeInteractionState()

    /// The tree's handle (see `HWeakRef`), or the tree held weakly with `HYDRADOM_JUSTTREE_WEAK_TREE_LEGACY=1`.
    struct Ref {
        var handle: JustLiveTreeHandle?
        weak var weakTree: JustLiveTree?
        var id: JustLiveID = .none
        init() {}
        init(_ node: HNode?) {
            id = node?.lid ?? JustLiveID.none
            if HNode.weakTreeLegacy { weakTree = node?.tree } else { handle = node?.tree.handle }
        }
        var tree: JustLiveTree? {
            if let h = handle { return h.isAlive ? h.tree : nil }
            return weakTree
        }
        /// True when the slot names a node of `t` (no retain of the slot's tree).
        func isOf(_ t: JustLiveTree) -> Bool {
            if let h = handle { return h === t.handle && h.isAlive }
            return weakTree === t
        }
    }
    struct Slots {
        var hovered = Ref()
        var focused = Ref()
        var active = Ref()
    }

    private let lock = NSLock()
    private var slots = Slots()
    private var _focusVisible = true
    private var _targetFragment: String?
    private var _definedCustomElements: Set<String> = []

    func get(_ key: WritableKeyPath<Slots, Ref>) -> HNode? {
        lock.lock()
        let r = slots[keyPath: key]
        let t = r.tree
        lock.unlock()
        guard let t, !r.id.isNone, t.isAlive(r.id) else { return nil }
        return HNode(tree: t, id: r.id)
    }
    func set(_ key: WritableKeyPath<Slots, Ref>, _ node: HNode?) {
        lock.lock()
        slots[keyPath: key] = Ref(node)
        lock.unlock()
    }
    var focusVisible: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _focusVisible }
        set { lock.lock(); _focusVisible = newValue; lock.unlock() }
    }
    var targetFragment: String? {
        get { lock.lock(); defer { lock.unlock() }; return _targetFragment }
        set { lock.lock(); _targetFragment = newValue; lock.unlock() }
    }
    var definedCustomElements: Set<String> {
        get { lock.lock(); defer { lock.unlock() }; return _definedCustomElements }
        set { lock.lock(); _definedCustomElements = newValue; lock.unlock() }
    }
    func reset() {
        lock.lock()
        slots = Slots()
        _focusVisible = true
        _targetFragment = nil
        _definedCustomElements = []
        lock.unlock()
    }

    /// The state as `tree` should match it: nodes of other trees read as none.
    func snapshot(for tree: JustLiveTree) -> JustLiveInteraction {
        lock.lock(); defer { lock.unlock() }
        func id(_ r: Ref) -> JustLiveID { r.isOf(tree) ? r.id : JustLiveID.none }
        return JustLiveInteraction(hovered: id(slots.hovered), active: id(slots.active), focused: id(slots.focused),
                                   focusVisible: _focusVisible, targetFragment: _targetFragment,
                                   definedCustomElements: _definedCustomElements)
    }
}
