import Foundation
import CoreGraphics
import Synchronization

// MARK: - Generated content boxes (`::before` / `::after`)

/// CSS Generated Content §2: a `::before` / `::after` rule whose `content` is anything other than `none` makes the
/// origin element generate a **box**. It is a full box — its own `display`, `position`, size, background, border and
/// text — not just a string. Until Wave 18 we kept only the `content` string and drew it as a `UILabel` in the
/// Auto-Layout fallback path, so the far more common `content: ""` decoration box produced nothing at all. a product
/// site paints its entire dark global header with one:
///
///     globalheader-dark.nav:before {
///         content: ""; position: fixed; top: 0; left: 0; right: 0;
///         height: var(--nav); background: #1d1d1f; z-index: 0
///     }
///
/// Without it the nav's own `rgba(29,29,31,.8)` composited over the white canvas
/// (74,74,76) where WebKit composited it over the scrim (29,29,31).
///
/// The generated boxes are synthesised as `HNode`s that live **only in this
/// store**. They are deliberately *not* appended to `origin.children`: the page's
/// own scripts must not see a node they never wrote — React reconciliation,
/// `childNodes.length` and `firstElementChild` would all be wrong. Their `parent`
/// pointer *is* set, because layout and paint both walk upwards for containing
/// blocks and inherited context.
nonisolated final class PseudoElementStore {
    static let shared = PseudoElementStore()

    /// One generated box, keyed by its origin element and which side it is on.
    private struct Key: Hashable {
        let origin: UUID
        let isAfter: Bool
    }

    private var nodes: [Key: HNode] = [:]
    /// `origin.id` -> the two boxes it currently generates, in flow order.
    private var pairs: [UUID: (before: HNode?, after: HNode?)] = [:]
    /// Every synthetic node id, so callers can tell a generated box from a real
    /// element without reading attributes.
    private var generatedIDs: Set<UUID> = []
    private let lock = NSLock()
    /// perf sweep (PerfTrace summary): generated boxes held.
    var perfCount: Int { lock.lock(); defer { lock.unlock() }; return nodes.count }
    /// Lock-free "does this document generate any content at all?". Layout and
    /// paint ask once per element per pass, and the overwhelming majority of
    /// documents answer `false`, so the common case must not take a lock.
    /// An atomic (perf fix, style off the main thread): the cascade that sets it
    /// runs on the cooperative pool while layout/paint read it elsewhere.
    private(set) var hasGeneratedContent: Bool {
        get { hasGeneratedContentFlag.load(ordering: .acquiring) }
        set { hasGeneratedContentFlag.store(newValue, ordering: .releasing) }
    }
    private let hasGeneratedContentFlag = Atomic<Bool>(false)

    /// A tag name no HTML document can contain, so nothing keyed off tag names
    /// (table layout, replaced elements, `skipTags`) mistakes it for content.
    static let tagName = "-rn-pseudo"

    private init() {}

    /// Counters (perf/flush diagnostics, `HYDRADOM_FINAL_VERIFY_MS` / PerfTrace): generated boxes re-created after they
    /// had existed, and generated boxes whose children (the text / image nodes layout keys fragments by) were
    /// replaced by a new set of nodes.
    nonisolated static let identityChurn = Atomic<Int>(0)
    nonisolated static let childIdentityChurn = Atomic<Int>(0)
    private var everMaterialized = Set<Key>()

    /// True when `id` is a generated box rather than a real element. Used by the
    /// DOM walkers that must keep reporting the *document*, not our render tree
    /// (`VisualComparisonEngine`, `getComputedStyle`).
    func isGenerated(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generatedIDs.contains(id)
    }

    /// The generated boxes of `node`, or `(nil, nil)`. Hot path: one lock-free
    /// dictionary read per element per layout pass, so it early-outs on the
    /// empty store that every page without generated content has.
    func boxes(of id: UUID) -> (before: HNode?, after: HNode?) {
        guard hasGeneratedContent else { return (nil, nil) }
        lock.lock(); defer { lock.unlock() }
        return pairs[id] ?? (nil, nil)
    }

    /// Install (or update) the generated boxes of `origin`.
    ///
    /// The `HNode` identity is **stable** across restyles — the incremental
    /// renderer patches views by node id, and a fresh UUID every style pass
    /// would rebuild the box (and lose its layer) on every frame.
    @discardableResult
    func update(origin: HNode,
                before: PseudoElementStyle?,
                after: PseudoElementStyle?) -> (before: HNode?, after: HNode?) {
        // The tree's lock before the store's (Just tree: a display-list build holds the tree's lock while it reads
        // this store; DOMNode: a plain call).
        origin.withTreeLock { updateLocked(origin: origin, before: before, after: after) }
    }

    private func updateLocked(origin: HNode, before: PseudoElementStyle?,
                              after: PseudoElementStyle?) -> (before: HNode?, after: HNode?) {
        lock.lock()
        defer { lock.unlock() }

        func materialize(_ pseudo: PseudoElementStyle?, isAfter: Bool) -> HNode? {
            let key = Key(origin: origin.id, isAfter: isAfter)
            guard let pseudo, pseudo.style.display != .none else {
                if let stale = nodes.removeValue(forKey: key) {
                    generatedIDs.remove(stale.id)
                }
                return nil
            }
            let node: HNode
            if let existing = nodes[key] {
                node = existing
            } else {
                node = HNode.element(
                    tag: Self.tagName,
                    attributes: ["data-rn-pseudo": isAfter ? "after" : "before"],
                    preserveCase: true
                )
                nodes[key] = node
                generatedIDs.insert(node.id)
                // perf/flush diagnostics: identities created after the first resolve of this origin (a box that went
                // away and came back); a layout that predates them has no entry for them.
                if everMaterialized.contains(key) { Self.identityChurn.add(1, ordering: .relaxed) }
                everMaterialized.insert(key)
            }
            node.linkGeneratedBox(to: origin)
            // The content is the box's children so inline layout, line breaking and text measurement all apply
            // unchanged: one text node per string run, one anonymous `img` per `url()`. `content: ""` — by far the
            // common case — gets no children at all.
            Self.syncChildren(of: node, to: pseudo.parts)
            return node
        }

        let b = materialize(before, isAfter: false)
        let a = materialize(after, isAfter: true)
        if b == nil && a == nil {
            pairs.removeValue(forKey: origin.id)
        } else {
            pairs[origin.id] = (b, a)
            hasGeneratedContent = true
        }
        return (b, a)
    }

    /// perf/flush diagnostics: generated boxes that exist now, whose box has a rect in `rects`, but whose text/image
    /// children have neither a rect nor fragments — i.e. a layout that predates their current children (the cascade
    /// replaced them without a relayout covering them). Cheap: one pass over the generated boxes.
    func unlaidOutChildren(rects: [UUID: CGRect], fragments: [UUID: [CGRect]]) -> (count: Int, total: Int) {
        guard hasGeneratedContent else { return (0, 0) }
        lock.lock()
        let boxes = Array(nodes.values)
        lock.unlock()
        var n = 0, total = 0
        for node in boxes {
            guard rects[node.id] != nil else { continue }
            for c in node.children {
                total += 1
                if rects[c.id] == nil && fragments[c.id] == nil { n += 1 }
            }
        }
        return (n, total)
    }

    /// Drop everything. Called when a new document is loaded — the old
    /// document's origin ids never come back, and the nodes hold a strong
    /// reference to text children.
    func reset() {
        lock.lock(); defer { lock.unlock() }
        nodes.removeAll(keepingCapacity: false)
        everMaterialized.removeAll(keepingCapacity: false)
        pairs.removeAll(keepingCapacity: false)
        generatedIDs.removeAll(keepingCapacity: false)
        hasGeneratedContent = false
        needsContentPass = false
        listItemOrdinals.removeAll(keepingCapacity: false)
        replacedOrigins.removeAll(keepingCapacity: false)
        markers.removeAll(keepingCapacity: false)
        markerNodes.removeAll(keepingCapacity: false)
        failedMarkerImages.removeAll(keepingCapacity: false)
        hasListMarkers = false
    }

    /// Lists 3 §3.2: `list-style-image` URLs whose image failed to load (the
    /// renderer stamps `__imageerror` on the marker's anonymous `img`, and
    /// `CSSListMarkerPass` records it here). Their markers are the
    /// `list-style-type` ones from then on (a rebuilt marker box would otherwise
    /// load the image again and flip back).
    private var failedMarkerImages: Set<String> = []
    func markerImageFailed(_ url: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return failedMarkerImages.contains(url)
    }
    func noteMarkerImageFailed(_ url: String) {
        lock.lock(); defer { lock.unlock() }
        failedMarkerImages.insert(url)
    }

    // MARK: `::marker` boxes (Lists 3 §3)

    /// origin (list item) id -> its marker box and whether it is `inside`
    /// (an inline box at the start of the item's first line, spliced into
    /// `flowChildren`) or `outside` (out of flow, placed by layout next to the
    /// first line box — `CSSLayoutEngine.placeOutsideListMarker`).
    private var markers: [UUID: (node: HNode, inside: Bool)] = [:]
    /// The marker node of each origin, kept while the origin lives so its id
    /// is stable across restyles.
    private var markerNodes: [UUID: HNode] = [:]
    /// Set once any list item has been styled, so `CSSListMarkerPass` runs.
    /// Atomic like `hasGeneratedContent`.
    private(set) var hasListMarkers: Bool {
        get { hasListMarkersFlag.load(ordering: .acquiring) }
        set { hasListMarkersFlag.store(newValue, ordering: .releasing) }
    }
    private let hasListMarkersFlag = Atomic<Bool>(false)
    func markHasListMarkers() {
        if !hasListMarkers { hasListMarkers = true }
    }

    /// The `::marker` box of `id`, if it has one.
    func marker(of id: UUID) -> (node: HNode, inside: Bool)? {
        guard hasListMarkers else { return nil }
        lock.lock(); defer { lock.unlock() }
        return markers[id]
    }

    /// Install (or drop, with `pseudo == nil`) the marker box of `origin`.
    @discardableResult
    func updateMarker(origin: HNode, pseudo: PseudoElementStyle?, inside: Bool) -> HNode? {
        origin.withTreeLock { updateMarkerLocked(origin: origin, pseudo: pseudo, inside: inside) }
    }

    private func updateMarkerLocked(origin: HNode, pseudo: PseudoElementStyle?, inside: Bool) -> HNode? {
        lock.lock(); defer { lock.unlock() }
        guard let pseudo else {
            if let stale = markers.removeValue(forKey: origin.id) { generatedIDs.remove(stale.node.id) }
            return nil
        }
        let node: HNode
        if let existing = markerNodes[origin.id] {
            node = existing
        } else {
            node = HNode.element(tag: Self.tagName, attributes: ["data-rn-pseudo": "marker"],
                                   preserveCase: true)
            markerNodes[origin.id] = node
        }
        node.linkGeneratedBox(to: origin)
        Self.syncChildren(of: node, to: pseudo.parts)
        markers[origin.id] = (node, inside)
        generatedIDs.insert(node.id)
        hasGeneratedContent = true
        return node
    }

    /// Every `outside` marker box (its `parent` is the list item).
    func outsideMarkerNodes() -> [HNode] {
        guard hasListMarkers else { return [] }
        lock.lock(); defer { lock.unlock() }
        return markers.values.compactMap { $0.inside ? nil : $0.node }
    }

    /// Drop the markers of every origin not in `keep` (a list item that is no
    /// longer one, or was removed).
    func pruneMarkers(keeping keep: Set<UUID>) {
        lock.lock(); defer { lock.unlock() }
        for (origin, entry) in markers where !keep.contains(origin) {
            markers.removeValue(forKey: origin)
            generatedIDs.remove(entry.node.id)
        }
        if markerNodes.count > markers.count * 2 + 64 {
            markerNodes = markerNodes.filter { keep.contains($0.key) }
        }
    }

    // MARK: counters, quotes, content images

    /// Set once the document uses anything whose value depends on document
    /// order — `counter()`/`counters()`/quote keywords in a `content`, a
    /// `counter-*` property, an `<ol>` — so `CSSGeneratedContentPass` runs
    /// after every style resolution from then on. Pages that use none of it
    /// never pay for the walk. Atomic like `hasGeneratedContent`.
    private(set) var needsContentPass: Bool {
        get { needsContentPassFlag.load(ordering: .acquiring) }
        set { needsContentPassFlag.store(newValue, ordering: .releasing) }
    }
    private let needsContentPassFlag = Atomic<Bool>(false)

    /// Elements replaced by a `content: url(...)` image (Generated Content 3
    /// §1): `flowChildren` hides their children.
    private var replacedOrigins: Set<UUID> = [] {
        // perf fix (async style/layout): `flowChildren` tests emptiness without
        // the lock while a background cascade inserts/removes (was a plain read
        // of the set: undefined behaviour under a concurrent write).
        didSet { hasReplacedOriginsFlag.store(!replacedOrigins.isEmpty, ordering: .releasing) }
    }
    private let hasReplacedOriginsFlag = Atomic<Bool>(false)
    func setReplacedByContent(_ id: UUID, _ replaced: Bool) {
        lock.lock(); defer { lock.unlock() }
        if replaced {
            replacedOrigins.insert(id)
            hasGeneratedContent = true
        } else if !replacedOrigins.isEmpty {
            replacedOrigins.remove(id)
        }
    }
    func markNeedsContentPass() {
        if !needsContentPass { needsContentPass = true }
    }

    /// Lists 3 §4.6: the value of the `list-item` counter on each list item
    /// (`display: list-item` element) after its own reset/increment/set —
    /// `<ol start>`, `reversed`, `<li value>` and author `counter-*` included.
    /// This is the number its marker shows. Filled by the content pass.
    private var listItemOrdinals: [UUID: Int] = [:]
    func listItemOrdinal(of id: UUID) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return listItemOrdinals[id]
    }
    func setListItemOrdinals(_ ordinals: [UUID: Int]) {
        lock.lock(); defer { lock.unlock() }
        listItemOrdinals = ordinals
    }

    /// Publish the generated boxes' styles (and their anonymous images')
    /// under the synthetic nodes' ids, so layout and paint look them up like
    /// a real element's.
    func registerStyles(of origin: HNode, style: ResolvedStyle, into styleMap: inout [UUID: ResolvedStyle],
                        edit: IncrementalStyleEdit? = nil) {
        guard style.beforePseudo != nil || style.afterPseudo != nil else { return }
        let g = boxes(of: origin.id)
        for (box, pseudo) in [(g.before, style.beforePseudo), (g.after, style.afterPseudo)] {
            guard let box, let pseudo else { continue }
            edit?.recordPrevious(box.id, in: styleMap)
            styleMap[box.id] = pseudo.style
            if let imageStyle = pseudo.imageStyle {
                for child in box.children where child.nodeType == .element {
                    edit?.recordPrevious(child.id, in: styleMap)
                    styleMap[child.id] = imageStyle
                }
            }
        }
    }

    /// Make `node`'s children the text runs / images of `parts`, keeping the
    /// existing nodes (and so their ids) whenever they already match.
    private static func syncChildren(of node: HNode, to parts: [PseudoContentPart]) {
        let existing = node.children
        if existing.count == parts.count {
            var same = true
            for (child, part) in zip(existing, parts) {
                switch part {
                case .text(let t):
                    if child.nodeType != .text { same = false }
                    else if child.textContent != t { child.setTextContent(t) }
                case .image(let url):
                    if child.tagName != "img" || child.attributeValue("src") != url { same = false }
                }
                if !same { break }
            }
            if same { return }
        }
        if !existing.isEmpty { PseudoElementStore.childIdentityChurn.add(1, ordering: .relaxed) }
        node.clearChildren()
        for part in parts {
            switch part {
            case .text(let t):
                node.appendChild(HNode.text(t))
            case .image(let url):
                // Generated Content 3 §1: an <image> in `content` is an
                // anonymous replaced inline box at the image's natural size
                // (0x0 until it is known — a `data:` URL is decoded here).
                let size = CSSContentImage.naturalSize(of: url) ?? .zero
                let img = HNode.element(tag: "img", attributes: [
                    "src": url,
                    "__intrinsicwidth": String(Int(size.width.rounded())),
                    "__intrinsicheight": String(Int(size.height.rounded())),
                    "data-rn-pseudo-image": ""
                ])
                node.appendChild(img)
            }
        }
    }

    /// `node.children` with the generated boxes spliced in at the ends, which is
    /// where CSS Generated Content §2 puts them ("as the first/last child").
    /// Returns the untouched array when there is nothing to splice, so the
    /// common case costs one Bool read.
    func flowChildren(of node: HNode) -> [HNode] {
        // Shadow DOM: the flat tree (CSS Scoping 1 §2.1) — a host's shadow tree,
        // a slot's assigned nodes (`DOMNode+Shadow.swift`; plain children until
        // a shadow root exists).
        guard hasGeneratedContent else { return node.flatTreeChildren }
        if hasReplacedOriginsFlag.load(ordering: .acquiring) {
            lock.lock()
            let isReplaced = replacedOrigins.contains(node.id)
            lock.unlock()
            // Generated Content 3 §1: an element whose `content` is an image is
            // replaced by it — its children are not rendered.
            if isReplaced { return [] }
        }
        let g = boxes(of: node.id)
        // Lists 3 §3.1: an `inside` marker is the first inline box of the item, before its `::before`.
        var insideMarker: HNode?
        if hasListMarkers, let m = marker(of: node.id), m.inside { insideMarker = m.node }
        guard g.before != nil || g.after != nil || insideMarker != nil else { return node.flatTreeChildren }
        var out: [HNode] = []
        let children = node.flatTreeChildren
        out.reserveCapacity(children.count + 3)
        if let m = insideMarker { out.append(m) }
        if let b = g.before { out.append(b) }
        out.append(contentsOf: children)
        if let a = g.after { out.append(a) }
        return out
    }
}
