import Foundation

// MARK: - In-place incremental restyle (perf fix: flush cost)
//
// A forced layout flush (`PageEngine.flushLayoutForGeometryRead`) restyles a handful of nodes, but
// `resolveIncremental(previousStyleMap:)` returned a *new* map: the first write copied every entry of the old one (~45
// % of the resolve), and the two document-order passes (`CSSGeneratedContentPass`, `CSSListMarkerPass`) walked the
// whole document after every resolve (~27 % + ~11 %).
//
// `StyleResolver.resolveIncremental(root:styleMap:affectedNodeIDs:edit:)`
// updates a map the caller owns in place and logs what it overwrote here, so
// the caller can still read the map as it was before the flush
// (`StyleMapSnapshotView`) without keeping a second copy. With a
// `DocumentOrderPassState`, the document-order passes run only when the flush
// can change their output (see `DocumentOrderPassState`).

/// The previous value of every entry one in-place restyle overwrote (first
/// write wins; `nil` = the entry did not exist), plus what the restyle saw
/// that the document-order passes depend on.
nonisolated public final class IncrementalStyleEdit {
    public private(set) var previous: [UUID: ResolvedStyle?] = [:]
    /// Nil: the document-order passes run after every resolve (as before).
    let documentOrder: DocumentOrderPassState?
    /// The nodes the DOM mutated since the map was current (attribute,
    /// text or child-list changes, restyled or not).
    let mutatedNodes: [HNode]
    /// A restyled element can change counters, quotes or list markers.
    var documentOrderChanged = false
    /// `mutatedNodes` / removals were checked against the pass state (once per edit).
    var mutationsChecked = false
    /// How often the document-order passes ran / were skipped (`HYDRADOM_FLUSH_PROFILE`).
    public internal(set) var documentOrderPassRuns = 0
    public internal(set) var documentOrderPassSkips = 0

    public init(documentOrder: DocumentOrderPassState?, mutatedNodes: [HNode]) {
        self.documentOrder = documentOrder
        self.mutatedNodes = mutatedNodes
    }

    /// Record `map[id]` before it is overwritten.
    @inline(never)
    func recordPrevious(_ id: UUID, in map: [UUID: ResolvedStyle]) {
        guard previous.index(forKey: id) == nil else { return }
        previous.updateValue(map[id], forKey: id)
    }

    /// `node`'s style is about to change from `old` to `new` (the resolver's write).
    @inline(never)
    func noteRestyle(_ node: HNode, old: ResolvedStyle, new: ResolvedStyle) {
        if previous.index(forKey: node.id) == nil { previous.updateValue(old, forKey: node.id) }
        guard let state = documentOrder, !documentOrderChanged else { return }
        if DocumentOrderPassState.isRelevant(node, old) || DocumentOrderPassState.isRelevant(node, new) {
            documentOrderChanged = true
        } else if (old.display == .none) != (new.display == .none) {
            // Style perf fix (2026-09-29, scroll-flush handoff): a `display: none` flip changes the passes' output only
            // when the subtree that starts or stops generating boxes holds an element they read. a product site's
            // lazy-load restyles flip plain `div`s on every scroll step, and each flip re-ran the counter / quote /
            // marker walk over the whole document (28 of 81 ms of style time per scroll). A subtree being revealed is
            // re-resolved (`resolveInPlace`), so its relevant elements are noted there by `isRelevant`; a subtree being
            // hidden was visible, so the last pass saw its relevant elements (`hasRelevant(inSubtreeOf:)`).
            // `HYDRADOM_STYLE_DOCORDER_DISPLAY_LEGACY=1`: every flip runs the passes (A/B).
            if Self.displayFlipLegacy || state.hasRelevant(inSubtreeOf: node, ancestors: &relevantAncestors) {
                documentOrderChanged = true
            }
        }
    }

    nonisolated(unsafe) static var displayFlipLegacy =
        ProcessInfo.processInfo.environment["HYDRADOM_STYLE_DOCORDER_DISPLAY_LEGACY"] == "1"
    /// Inclusive-ancestor set of the pass state's relevant elements, built on the
    /// first `display` flip of this edit (the DOM does not change during it);
    /// dropped whenever the passes run (they rebuild the relevant set).
    var relevantAncestors: Set<HNodeKey>?

    /// `node` gets its first style.
    @inline(never)
    func noteNew(_ node: HNode, new: ResolvedStyle) {
        if previous.index(forKey: node.id) == nil { previous.updateValue(nil, forKey: node.id) }
        guard documentOrder != nil, !documentOrderChanged else { return }
        if DocumentOrderPassState.isRelevant(node, new) { documentOrderChanged = true }
    }
}

/// What the forced flushes' document-order passes last saw, so a flush can skip
/// them when it cannot change their output. Owned by the caller of one line of
/// in-place restyles (the model's forced flushes); `invalidate()` whenever that
/// map is replaced by a map resolved elsewhere (a refresh) or anything else the
/// passes read changes outside the DOM (web fonts: marker metrics).
///
/// The passes (`CSSGeneratedContentPass`, `CSSListMarkerPass`) compute counter
/// values, quote depth and marker boxes from the elements that are
/// *relevant* (`isRelevant`: a `counter-*` property, a list item or list
/// element, a `::marker`, or a `::before`/`::after` whose content needs
/// document order or which sets counters), in document order, skipping
/// `display: none` subtrees. Every other element passes counters through
/// unchanged. So their output can only change when
///  * a restyled element is relevant before or after, or starts/stops
///    generating a box (`display: none`) — `IncrementalStyleEdit.noteRestyle`;
///  * a mutated element is relevant (its `start`/`value`/`reversed`, an
///    `attr()` in its content, its list of children);
///  * a relevant element left the document.
/// Otherwise the map's entries (and `PseudoElementStore`'s ordinals and marker
/// boxes) are already what the passes would produce.
nonisolated public final class DocumentOrderPassState {
    /// Relevant elements the last full pass saw, plus relevant ones restyled since.
    private var relevant: [HNodeKey: HNode] = [:]
    /// `relevant` covers the map the next edit starts from.
    public private(set) var isValid = false

    public init() {}

    public func invalidate() {
        isValid = false
        relevant.removeAll()
    }

    /// Anything the document-order passes read from this element.
    static func isRelevant(_ node: HNode, _ s: ResolvedStyle) -> Bool {
        if s.counterReset != nil || s.counterIncrement != nil || s.counterSet != nil { return true }
        if s.display == .listItem || s.markerPseudo != nil { return true }
        if let tag = node.tagName, tag == "ol" || tag == "ul" || tag == "menu" || tag == "li" { return true }
        return pseudoIsRelevant(s.beforePseudo) || pseudoIsRelevant(s.afterPseudo)
    }

    private static func pseudoIsRelevant(_ p: PseudoElementStyle?) -> Bool {
        guard let p else { return false }
        return p.needsDocumentOrder || p.style.counterReset != nil || p.style.counterIncrement != nil
            || p.style.counterSet != nil || p.style.display == .listItem
    }

    /// Full pass: start a new record (`note` then adds every relevant element it visits).
    func beginFullPass() {
        relevant.removeAll(keepingCapacity: true)
        isValid = true
    }

    func note(_ node: HNode) {
        relevant[node.hkey] = node
    }

    /// Whether `node` or an element below it is relevant (from what the last
    /// full pass and the restyles since noted). Invalid state: true.
    func hasRelevant(inSubtreeOf node: HNode, ancestors cache: inout Set<HNodeKey>?) -> Bool {
        guard isValid else { return true }
        if relevant[node.hkey] != nil { return true }
        if cache == nil {
            var set = Set<HNodeKey>()
            for (_, n) in relevant {
                var cur = n.parent
                while let c = cur, set.insert(c.hkey).inserted { cur = c.parent }
            }
            cache = set
        }
        return cache?.contains(node.hkey) ?? true
    }

    /// A mutated node is relevant, or a relevant node left the document.
    func mutationsTouchPasses(_ mutated: [HNode], root: HNode) -> Bool {
        for n in mutated where relevant[n.hkey] != nil { return true }
        for (_, n) in relevant {
            var top = n
            while let p = top.parent { top = p }
            if top != root { return true }
        }
        return false
    }
}

/// A style map as it was before an in-place edit: the edited map, with each
/// overwritten entry's previous value. Read-only; keep it only while the map
/// is not edited again.
nonisolated public struct StyleMapSnapshotView {
    public let current: [UUID: ResolvedStyle]
    public let overrides: [UUID: ResolvedStyle?]

    public init(_ map: [UUID: ResolvedStyle]) {
        current = map
        overrides = [:]
    }

    public init(current: [UUID: ResolvedStyle], overrides: [UUID: ResolvedStyle?]) {
        self.current = current
        self.overrides = overrides
    }

    public subscript(id: UUID) -> ResolvedStyle? {
        if !overrides.isEmpty, let i = overrides.index(forKey: id) { return overrides.values[i] }
        return current[id]
    }

}
