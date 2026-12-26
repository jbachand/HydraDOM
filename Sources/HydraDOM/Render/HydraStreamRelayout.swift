// Stream pages only (HYDRADOM_ENGINE_JUST, as HydraStreamPage.swift): the browser app's Debug build has no stream
// pipeline and failed on this file.
#if canImport(UIKit) && !os(watchOS)
import Foundation
import CoreGraphics
import QuartzCore

// MARK: - Incremental relayout for stream pages (ported from the browser app's forced flush, 2026-12-25)
//
// `HydraStreamPipeline.render()` laid the whole document out on every render (a script's geometry read, a frame): 300-1
// 400 ms on a retail site, with the page thread held meanwhile. the browser app's forced flush
// (`PageEngine.flushLayoutForGeometryRead` -> `relayoutDecision`) lays out only the subtree of the nearest layout
// boundary above what changed (`CSSLayoutEngine.relayoutIncrementally`, Layout/CSSLayoutInvalidation.swift) and keeps
// every other box of the previous layout. This file is that decision, copied from `relayoutDecision` and its gates
// (`rendersNoBox`, `imageBoxIgnoresNewAttributes`, `canvasBoxIgnoresNewAttributes`,
// `layoutTagIgnoresInertAttributeChange`, the child-list record of `publishGeometrySnapshot`), on `HNode`.
//
// The stream's inputs: the mutated nodes are the core's mutation records (`scriptMutated`) that are still in the
// document; the base is the previous render's layout (every render lays out, so its styles are the map before this
// render's in-place restyle: `IncrementalStyleEdit.previous`). The parser adding content, a host-side change with no
// mutation record (a form control's state, a tap), a full cascade, a viewport or web-font change lay out in full.
//
// Switches: `HYDRADOM_INCREMENTAL_LAYOUT_LEGACY=1` = a full layout every render (old); `HYDRADOM_FLUSH_FULL=1`,
// `HYDRADOM_CB_FLIP_LEGACY`, `HYDRADOM_FLUSH_BOXLESS_LEGACY=1`, `HYDRADOM_IMG_DECODE_RELAYOUT_LEGACY=1`, `HYDRADOM_CANVAS_RELAYOUT_LEGACY=1`,
// `HYDRADOM_IMG_INERT_ATTRS_LEGACY=1`, `HYDRADOM_IMG_ABSPOS_STAMP_LEGACY=1` as in the browser. Debug: `HYDRADOM_STREAM_DEBUG=1`
// (the render line's `layout=` carries the mode) or `HYDRADOM_RELAYOUT_DEBUG=1` (one line per decision).

nonisolated enum HydraStreamRelayout {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_INCREMENTAL_LAYOUT_LEGACY"] == "1"
        if on { print("[HydraRelayout] full layout every render (HYDRADOM_INCREMENTAL_LAYOUT_LEGACY=1)") }
        return on
    }()
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_RELAYOUT_DEBUG"] == "1"
    static let containingBlockFlipLegacy = ProcessInfo.processInfo.environment["HYDRADOM_CB_FLIP_LEGACY"] != nil
    static let flushForceFull = ProcessInfo.processInfo.environment["HYDRADOM_FLUSH_FULL"] != nil
    static let flushBoxlessLegacy = ProcessInfo.processInfo.environment["HYDRADOM_FLUSH_BOXLESS_LEGACY"] == "1"
    static let imageDecodeRelayoutLegacy = ProcessInfo.processInfo.environment["HYDRADOM_IMG_DECODE_RELAYOUT_LEGACY"] == "1"
    static let canvasRelayoutLegacy = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_RELAYOUT_LEGACY"] == "1"
    static let imageInertAttributesLegacy = ProcessInfo.processInfo.environment["HYDRADOM_IMG_INERT_ATTRS_LEGACY"] == "1"
    static let imageAbsposStampLegacy = ProcessInfo.processInfo.environment["HYDRADOM_IMG_ABSPOS_STAMP_LEGACY"] == "1"

    /// No box for this element (it or an ancestor is `display: none`).
    static func rendersNoBox(_ s: ResolvedStyle) -> Bool {
        s.display == .none || s.inDisplayNoneSubtree
    }

    /// Elements an attribute can resize without any computed-style change
    /// (intrinsic sizes, table spans, form control text, list numbering).
    static let layoutAttributeTags: Set<String> = [
        "img", "canvas", "video", "audio", "svg", "input", "textarea", "select", "button", "option",
        "td", "th", "col", "colgroup", "iframe", "object", "embed", "ol", "li", "details", "summary",
        "progress", "meter", "picture", "source", "table"
    ]

    /// Attributes of an `<img>` no layout path reads (besides `data-*` / `aria-*`).
    static let imageLayoutInertAttributes: Set<String> = [
        "class", "id", "style", "title", "loading", "decoding", "fetchpriority", "crossorigin",
        "referrerpolicy", "role", "tabindex", "draggable", "name", "usemap", "ismap", "translate",
        "elementtiming", "nonce", "slot", "part", "is"
    ]

    /// a news site fix: an attribute-sized element whose child list did not change and whose changed attributes are all
    /// ones no layout path reads keeps its box.
    static func layoutTagIgnoresInertAttributeChange(_ n: HNode, old: [String: String], oldChildIDs: [UUID]?) -> Bool {
        let new = n.attributes
        guard new != old, let oldIDs = oldChildIDs, oldIDs == n.children.map(\.id) else { return false }
        func inert(_ k: String) -> Bool {
            k.hasPrefix("data-") || k.hasPrefix("aria-") || imageLayoutInertAttributes.contains(k)
        }
        for (k, v) in new where old[k] != v { guard inert(k) else { return false } }
        for k in old.keys where new[k] == nil { guard inert(k) else { return false } }
        return true
    }

    /// Scroll-flush fix (WebKit `RenderReplaced::setNeedsLayoutIfNeededAfterIntrinsicSizeChange`): a mutated `<img>`
    /// whose box the change cannot move (same attributes, inert ones, or a natural-size stamp on a box CSS sizes on
    /// both axes outside a flex / grid container).
    static func imageBoxIgnoresNewAttributes(_ n: HNode, old: [String: String], styleMap: [UUID: ResolvedStyle]) -> Bool {
        let new = n.attributes
        if new == old { return true }
        let stamps: Set<String> = ["__intrinsicwidth", "__intrinsicheight", CSSLayoutEngine.naturalRatioAttribute, "__currentsrc"]
        func inert(_ k: String) -> Bool {
            !imageInertAttributesLegacy && (k.hasPrefix("data-") || k.hasPrefix("aria-") || imageLayoutInertAttributes.contains(k))
        }
        var stampChanged = false
        for (k, v) in new where old[k] != v {
            if stamps.contains(k) { stampChanged = true } else if !inert(k) { return false }
        }
        for k in old.keys where new[k] == nil {
            if stamps.contains(k) { stampChanged = true } else if !inert(k) { return false }
        }
        if !stampChanged { return true }
        guard let s = styleMap[n.id] else { return false }
        if s.display == .none { return true }
        if !imageAbsposStampLegacy, s.position == .absolute || s.position == .fixed,
           s.width != nil || s.widthPercent != nil || s.widthCalcExpr != nil, s.widthSizing == nil,
           s.height != nil || s.heightPercent != nil || s.heightCalcExpr != nil, s.heightSizing == nil,
           s.minWidthSizing == nil, s.maxWidthSizing == nil {
            return true
        }
        guard s.width != nil, s.widthPercent == nil, s.widthCalcExpr == nil, s.widthSizing == nil,
              s.height != nil, s.heightPercent == nil, s.heightCalcExpr == nil, s.heightSizing == nil,
              s.minWidthSizing == nil, s.maxWidthSizing == nil
        else { return false }
        var parent = n.parent
        while let p = parent, p.nodeType == .element, styleMap[p.id]?.display == .contents { parent = p.parent }
        if let p = parent, let ps = styleMap[p.id] {
            switch ps.display {
            case .flex, .inlineFlex, .grid, .inlineGrid: return false
            default: break
            }
        }
        return true
    }

    /// Per-frame repaint fix: a `<canvas>` whose `width` / `height` did not change keeps its box.
    static func canvasBoxIgnoresNewAttributes(_ n: HNode, old: [String: String]) -> Bool {
        let new = n.attributes
        return new["width"] == old["width"] && new["height"] == old["height"]
    }

    /// Every element's (and the document's) child ids (`PageEngine.snapshotChildLists`).
    static func snapshotChildLists(_ root: HNode) -> [UUID: [UUID]] {
        var out: [UUID: [UUID]] = [:]
        var stack = [root]
        while let n = stack.popLast() {
            out[n.id] = n.children.map(\.id)
            for c in n.children where c.nodeType == .element || c.nodeType == .document { stack.append(c) }
        }
        return out
    }

    /// The flush's record (`publishGeometrySnapshot`'s `structureChangedAt` branch): only these nodes' child lists
    /// (and new subtrees') can differ from the last record.
    static func recordChildLists(_ changed: [HNode], into lists: inout [UUID: [UUID]]) {
        for n in changed {
            lists[n.id] = n.children.map(\.id)
            for c in n.children where c.nodeType == .element && lists[c.id] == nil {
                var sub = [c]
                while let x = sub.popLast() {
                    lists[x.id] = x.children.map(\.id)
                    sub.append(contentsOf: x.children.filter { $0.nodeType == .element })
                }
            }
        }
    }

    /// `CSSLayoutEngine.isInsideInlineSVG` (MainActor there): an `<svg>` ancestor with no `<foreignObject>` between.
    static func isInsideInlineSVG(_ node: HNode) -> Bool {
        var cur = node.parent
        while let p = cur, p.nodeType == .element {
            switch (p.tagName ?? "").lowercased() {
            case "svg": return true
            case "foreignobject": return false
            default: cur = p.parent
            }
        }
        return false
    }

    /// Whether `n` is in `document` (a removed node's own record names no box).
    static func isInDocument(_ n: HNode, _ document: HNode) -> Bool {
        var top = n
        while let p = top.parent { top = p }
        return top == document
    }

    /// `relayoutDecision`'s first half (tree reads: run it inside a read batch): which restyled nodes can move a box,
    /// which child-list changes are in flow.
    struct Prepared {
        var styleDirty = Set<UUID>()
        var visualDirty = false
        var inFlowContent = Set<UUID>()
        var newOutOfFlow = Set<UUID>()
        var appendedTo: [UUID: [HNode]] = [:]
        var detached: Set<UUID>
        var knownNodes: [UUID: HNode]
        var notes: [String] = []
    }

    static func prepare(styleMap: [UUID: ResolvedStyle], baseStyles: StyleMapSnapshotView, affected: Set<UUID>,
                        affectedNodes: [UUID: HNode], dirtyNodes: [HNode], contentDirty: Set<UUID>,
                        childIDLists: [UUID: [UUID]], detachedSinceBase: Set<UUID>,
                        imgAttributesBefore: [UUID: [String: String]], canvasAttributesBefore: [UUID: [String: String]],
                        layoutTagAttributesBefore: [UUID: [String: String]]) -> Prepared {
        var p = Prepared(detached: detachedSinceBase,
                         knownNodes: affectedNodes.merging(dirtyNodes.map { ($0.id, $0) }) { a, _ in a })
        let notes = debug
        for id in affected {
            guard let now = styleMap[id] else { continue }
            let boxlessNow = !flushBoxlessLegacy && rendersNoBox(now)
            guard let before = baseStyles[id] else { if !boxlessNow { p.styleDirty.insert(id) }; continue }
            if boxlessNow && rendersNoBox(before) { continue }
            if !CSSLayoutEngine.layoutStyleEqual(before, now) {
                if !containingBlockFlipLegacy, let node = p.knownNodes[id],
                   !CSSLayoutEngine.containingBlockFlipNeedsLayout(node, before: before, now: now, styleMap: styleMap) {
                    p.visualDirty = true
                    continue
                }
                p.styleDirty.insert(id)
                if notes, p.notes.count < 6, let node = p.knownNodes[id] {
                    p.notes.append("lsd=" + CSSLayoutEngine.label(node) + "[" + CSSLayoutEngine.layoutStyleDiffLabel(before, now) + "]")
                }
            } else if !p.visualDirty, !CSSLayoutEngine.visualStyleEqual(before, now)
                        || before.usedPreserve3D != now.usedPreserve3D { p.visualDirty = true }
        }
        if !p.visualDirty, dirtyNodes.contains(where: isInsideInlineSVG) { p.visualDirty = true }
        for n in dirtyNodes where contentDirty.contains(n.id) {
            if let old = imgAttributesBefore[n.id], imageBoxIgnoresNewAttributes(n, old: old, styleMap: styleMap) { continue }
            if let old = canvasAttributesBefore[n.id], canvasBoxIgnoresNewAttributes(n, old: old) { continue }
            if let old = layoutTagAttributesBefore[n.id],
               layoutTagIgnoresInertAttributeChange(n, old: old, oldChildIDs: childIDLists[n.id]) { continue }
            if !flushBoxlessLegacy, n.nodeType == .element, let ps = styleMap[n.id], rendersNoBox(ps),
               baseStyles[n.id].map(rendersNoBox) ?? true { continue }
            guard n.nodeType == .element, !layoutAttributeTags.contains((n.tagName ?? "").lowercased()),
                  let oldIDs = childIDLists[n.id] else {
                p.inFlowContent.insert(n.id); continue
            }
            let newIDs = n.children.map(\.id)
            let oldSet = Set(oldIDs), newSet = Set(newIDs)
            var inFlow = oldIDs.filter { newSet.contains($0) } != newIDs.filter { oldSet.contains($0) }
            for c in n.children where !oldSet.contains(c.id) {
                if c.nodeType == .comment, !flushBoxlessLegacy { continue }
                guard c.nodeType == .element, let st = styleMap[c.id] else { inFlow = true; continue }
                if st.display == .none { continue }
                if st.position == .absolute || st.position == .fixed { p.newOutOfFlow.insert(c.id) } else { inFlow = true }
            }
            for id in oldIDs where !newSet.contains(id) {
                guard let st = baseStyles[id] else { inFlow = true; continue }
                if st.display != .none && st.position != .absolute && st.position != .fixed { inFlow = true }
            }
            if inFlow { p.inFlowContent.insert(n.id) }
            if inFlow, newIDs.count > oldIDs.count, Array(newIDs.prefix(oldIDs.count)) == oldIDs {
                p.appendedTo[n.id] = Array(n.children.suffix(newIDs.count - oldIDs.count))
            }
            if notes, inFlow, p.notes.count < 6 { p.notes.append("inflow=" + CSSLayoutEngine.label(n)) }
        }
        for id in p.newOutOfFlow { p.styleDirty.remove(id) }
        // What may have left the document since the base: a removed child and its old subtree.
        var reinserted = Set<UUID>()
        for n in dirtyNodes { for c in n.children { reinserted.insert(c.id) } }
        var removedRoots: [UUID] = []
        for n in dirtyNodes {
            guard let oldIDs = childIDLists[n.id] else { continue }
            for id in oldIDs where !reinserted.contains(id) { removedRoots.append(id) }
        }
        while let id = removedRoots.popLast() {
            guard p.detached.insert(id).inserted else { continue }
            for c in childIDLists[id] ?? [] where !reinserted.contains(c) { removedRoots.append(c) }
        }
        return p
    }

    /// `relayoutDecision`'s second half: the boundary relayout (its own sized thread; call it outside a read batch).
    static func relayout(_ p: Prepared, root: HNode, styleMap: [UUID: ResolvedStyle], baseStyles: StyleMapSnapshotView,
                         base: CSSLayoutEngine.LayoutResult, viewport: CSSViewport, textMeasurer: TextMeasurer,
                         memo: CSSLayoutMemo?, memoFontGeneration: Int) -> (result: CSSLayoutEngine.LayoutResult?, mode: String) {
        let outcome = CSSLayoutEngine.relayoutIncrementally(
            root: root, styleMap: styleMap, previousStyles: baseStyles, previous: base,
            styleDirty: p.styleDirty, contentDirty: p.inFlowContent, newOutOfFlow: p.newOutOfFlow,
            visualDirty: p.visualDirty, viewport: viewport, textMeasurer: textMeasurer,
            quirksMode: false, limitedQuirksMode: false,
            knownNodes: p.knownNodes, detachedSinceBase: p.detached, appendedTo: p.appendedTo,
            memo: memo, memoFontGeneration: memoFontGeneration)
        switch outcome {
        case .done(let inc):
            return (inc.result, "incremental(\(inc.boundaryLabel), tries=\(inc.attempts), styleDirty=\(p.styleDirty.count))")
        case .fallback(let why):
            return (nil, "full(fallback: \(why); styleDirty=\(p.styleDirty.count))")
        }
    }
}

/// The stream pipeline's layout base and records (page thread only).
nonisolated final class HydraStreamRelayoutState {
    var base: CSSLayoutEngine.LayoutResult?
    var baseViewport: CGSize = .zero
    var baseFontGeneration = -1
    var childIDLists: [UUID: [UUID]] = [:]
    var detachedSinceBase = Set<UUID>()
    /// The parser ran since the base (new content with no mutation record): the next layout is full.
    var parserSinceBase = true
    /// A host-side change with no mutation record (form state, a tap, an edit): the next layout is full.
    var hostSinceBase = false
    /// Host-side changes that name their node (an image decoded into an empty box: its stamps were written first).
    var hostNodes: [UUID: HNode] = [:]
    /// What the in-place restyles' counter / marker passes last saw (`DocumentOrderPassState`).
    let documentOrder = DocumentOrderPassState()
    var documentOrderFontGeneration = -1
    var counts = (incremental: 0, full: 0, fallback: 0, skipped: 0)
    /// What the last relayout under each common ancestor did (`HydraStreamRelayout.outcomeKey`): Swiper and React
    /// rewrite the same parts frame after frame, and a boundary search there that fell back once (or cost more than a
    /// full layout) does so again. `HYDRADOM_RELAYOUT_MEMORY_LEGACY=1` = always search (the browser's behaviour).
    var outcomes: [Int: (ok: Bool, ms: Double, skips: Int)] = [:]
    /// The last full layout's cost (ms), what an incremental relayout has to beat.
    var lastFullMs: Double?
    /// Trailing text lengths at the record (HydraStreamParserRecord.swift; while the parser runs).
    var parserTrailingText: [UUID: Int] = [:]
}

// MARK: - Style map pruning

extension HydraStreamRelayout {
    /// `HYDRADOM_STYLE_PRUNE_LEGACY=1`: the stream's style map keeps every element it ever styled (old: a retail site's
    /// React re-renders left 9 000 entries for 4 500 live elements, every one shipped with each frame and snapshot).
    static let pruneShadowLegacy = ProcessInfo.processInfo.environment["HYDRADOM_PRUNE_SHADOW_LEGACY"] == "1"
    static let pruneLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_PRUNE_LEGACY"] == "1"
        if on { print("[HydraRelayout] style map not pruned (HYDRADOM_STYLE_PRUNE_LEGACY=1)") }
        return on
    }()

    /// Drops the entries of elements no longer in the document (`live`: the child-list record a full layout took,
    /// keyed by every element in the document), once the map holds half again as many. The browser's refresh
    /// replaces its map with a full cascade of the live tree; the stream never does after the load.
    static func prune(_ styles: inout [UUID: ResolvedStyle], attributes: inout [UUID: [String: String]],
                      live: [UUID: [UUID]], document: HNode? = nil) {
        guard !pruneLegacy, !live.isEmpty, styles.count > live.count * 3 / 2 else { return }
        let before = styles.count
        // The child-list record covers the light tree only: shadow-tree elements (and the slotted / unslotted light
        // children around them) were dropped, so every shadow root's content lost its style once a page with web
        // components passed the threshold and went unpainted while its boxes kept their sizes (a custom element
        // re-rendering its shadow root after its upgrade; a social site's feed). Elements of the flat tree are kept
        // too. `HYDRADOM_PRUNE_SHADOW_LEGACY=1` = light tree only (old).
        var flat = Set<UUID>()
        if let document, !pruneShadowLegacy {
            document.withReadBatch {
                var stack = [document]
                while let n = stack.popLast() {
                    if n.nodeType == .element { flat.insert(n.id) }
                    stack.append(contentsOf: n.flatTreeChildren)
                    if n.shadowRoot != nil { stack.append(contentsOf: n.children) }   // unslotted light children
                }
            }
        }
        styles = styles.filter { live[$0.key] != nil || flat.contains($0.key) }
        attributes = attributes.filter { live[$0.key] != nil || flat.contains($0.key) }
        if debug || HydraStreamPage.debug { print("[HydraRelayout] style map pruned \(before) -> \(styles.count)") }
    }
}

// MARK: - The pipeline's side (HydraStreamPipeline.render calls these)

nonisolated extension HydraStreamRelayout {
    /// One render's relayout inputs, taken before the restyle.
    struct RenderInputs {
        var dirtyNodes: [HNode] = []
        var contentDirty = Set<UUID>()
        /// The in-place restyle's log (`IncrementalStyleEdit`): the base styles are the map with these overrides.
        var edit: IncrementalStyleEdit?
        var imgBefore: [UUID: [String: String]] = [:]
        var canvasBefore: [UUID: [String: String]] = [:]
        var tagBefore: [UUID: [String: String]] = [:]
        /// Nodes the host named (an image decoded into an empty box): relaid without the attribute gates (the
        /// attribute record may already hold the new natural-size stamps, which made the gate keep the empty box).
        var hostIDs = Set<UUID>()
        /// What the parser built since the base was read from the child-list record (HydraStreamParserRecord.swift):
        /// the parser step no longer forces a full layout.
        var parserDiffed = false
    }
    static let hostWritesLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_HOST_WRITES_LEGACY"] == "1"
        if on { print("[HydraRelayout] renderer writes not reported to the relayout (HYDRADOM_HOST_WRITES_LEGACY=1)") }
        return on
    }()
    static let memoryLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_RELAYOUT_MEMORY_LEGACY"] == "1"
        if on { print("[HydraRelayout] every render searches for a boundary (HYDRADOM_RELAYOUT_MEMORY_LEGACY=1)") }
        return on
    }()
    /// A skipped dirty set is searched again after this many skips (the page may have changed around it).
    static let memoryRetryAfter = 8
    /// Where one relayout's changes meet: the lowest common ancestor of its dirty nodes (Swiper's slides share their
    /// wrapper, so each frame's set has the same key), and whether only transforms moved. Tree reads (read batch).
    static func outcomeKey(_ p: Prepared) -> Int {
        var lca: [HNode]?
        for id in p.styleDirty.union(p.inFlowContent).union(p.newOutOfFlow) {
            guard let n = p.knownNodes[id] else { return id.hashValue }
            var chain = [n]
            while let up = chain[chain.count - 1].parent { chain.append(up) }
            chain.reverse()
            if let l = lca {
                var k = 0
                while k < l.count, k < chain.count, l[k] == chain[k] { k += 1 }
                lca = Array(l.prefix(k))
            } else {
                lca = chain
            }
        }
        var h = Hasher()
        h.combine(lca?.last?.id)
        h.combine(lca?.count ?? -1)
        h.combine(p.visualDirty)
        return h.finalize()
    }

    /// `HYDRADOM_STYLE_EDIT_LEGACY=1`: the incremental restyle keeps no edit log (the counter / marker passes walk
    /// the document after every restyle, and the relayout has no base styles: full layouts).
    static let styleEditLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_EDIT_LEGACY"] == "1"
        if on { print("[HydraRelayout] restyles without an edit log (HYDRADOM_STYLE_EDIT_LEGACY=1)") }
        return on
    }()
}

nonisolated extension HydraStreamPipeline {
    /// A host-side change: one that names its node joins the next relayout's mutated nodes; one that does not
    /// (form state, a tap, an edit: no mutation record) makes the next layout full.
    /// A renderer write (an image's natural-size stamp) on this thread: the tree reports none of them as page
    /// mutations, so the node joins the next relayout's mutated nodes. `HYDRADOM_HOST_WRITES_LEGACY=1` = not told
    /// (a stamp moved no box until the next full layout).
    func hostWrote(_ node: HNode) {
        guard !HydraStreamRelayout.hostWritesLegacy else { return }
        relayout.hostNodes[node.id] = node
    }

    func hostChanged(_ node: HNode?) {
        if let node { relayout.hostNodes[node.id] = node } else { relayout.hostSinceBase = true }
    }

    /// The mutated nodes still in the document, which of them changed content (children, text, a layout-sized element),
    /// and the restyle's edit log (`PageEngine.flushLayoutForGeometryRead`'s inputs). Tree reads: inside a read batch.
    func relayoutInputs(mutated: [UUID: HNode], structural: Set<UUID>) -> HydraStreamRelayout.RenderInputs {
        var r = HydraStreamRelayout.RenderInputs()
        let st = relayout
        document.withReadBatch {
            var seen = Set<UUID>()
            for n in mutated.values where seen.insert(n.id).inserted && HydraStreamRelayout.isInDocument(n, document) {
                r.dirtyNodes.append(n)
            }
            if HydraStreamRelayout.debug, !st.hostNodes.isEmpty {
                let reported = st.hostNodes.keys.filter { mutated[$0] != nil }.count
                print("[HydraRelayout] host nodes \(st.hostNodes.count), \(reported) of them in the mutation records")
            }
            for n in st.hostNodes.values where seen.insert(n.id).inserted && HydraStreamRelayout.isInDocument(n, document) {
                r.dirtyNodes.append(n)
            }
            r.hostIDs = Set(st.hostNodes.keys)
            // Parser steps since the base: their parents join as dirty nodes (HydraStreamParserRecord.swift).
            if st.parserSinceBase, !HydraStreamParserRecord.legacy, st.base != nil, !st.childIDLists.isEmpty,
               HydraStreamParserRecord.version(document) != nil,
               let parents = HydraStreamParserRecord.changedParents(document: document, lists: st.childIDLists,
                                                                    trailingText: st.parserTrailingText) {
                for n in parents where seen.insert(n.id).inserted { r.dirtyNodes.append(n) }
                r.parserDiffed = true
                if HydraStreamRelayout.debug { print("[HydraRelayout] parser built under \(parents.count) parent(s)") }
            }
            for n in r.dirtyNodes {
                let childrenChanged = n.nodeType != .element || structural.contains(n.id)
                    || st.childIDLists[n.id] != n.children.map(\.id)
                if childrenChanged || HydraStreamRelayout.layoutAttributeTags.contains((n.tagName ?? "").lowercased()) {
                    r.contentDirty.insert(n.id)
                }
            }
        }
        if !HydraStreamRelayout.styleEditLegacy {
            let fonts = WebFontRegistry.layoutGenerationNow
            if fonts != st.documentOrderFontGeneration {   // `::marker` bullets are sized from font metrics
                st.documentOrder.invalidate()
                st.documentOrderFontGeneration = fonts
            }
            r.edit = IncrementalStyleEdit(documentOrder: st.documentOrder, mutatedNodes: r.dirtyNodes)
        }
        return r
    }

    /// What the base layout saw of each mutated `<img>`, `<canvas>` and other attribute-sized element (read before
    /// the render moves the attribute record on).
    func relayoutNoteAttributes(_ r: inout HydraStreamRelayout.RenderInputs, lastStyled: [UUID: [String: String]]) {
        guard relayout.base != nil else { return }
        document.withReadBatch {
            for n in r.dirtyNodes where n.nodeType == .element && !r.hostIDs.contains(n.id) {
                guard let old = lastStyled[n.id], let tag = n.tagName?.lowercased() else { continue }
                if tag == "img" { if !HydraStreamRelayout.imageDecodeRelayoutLegacy { r.imgBefore[n.id] = old } }
                else if tag == "canvas" { if !HydraStreamRelayout.canvasRelayoutLegacy { r.canvasBefore[n.id] = old } }
                else if HydraStreamRelayout.layoutAttributeTags.contains(tag), !HydraStreamRelayout.imageInertAttributesLegacy {
                    r.tagBefore[n.id] = old
                }
            }
        }
    }

    /// The incremental relayout, when the base allows one; nil result = lay out in full.
    func relayoutTry(_ r: HydraStreamRelayout.RenderInputs, affected: Set<UUID>, affectedNodes: [UUID: HNode],
                     styles: [UUID: ResolvedStyle], viewport: CSSViewport, size: CGSize, measurer: TextMeasurer,
                     memo: CSSLayoutMemo?) -> (CSSLayoutEngine.LayoutResult?, String) {
        let st = relayout
        guard !HydraStreamRelayout.legacy else { return (nil, "full(legacy)") }
        guard let base = st.base else { return (nil, "full(no base)") }
        guard let edit = r.edit else { return (nil, "full(no edit)") }
        if HydraStreamRelayout.flushForceFull { return (nil, "full(HYDRADOM_FLUSH_FULL)") }
        if st.parserSinceBase, !r.parserDiffed { return (nil, "full(parser)") }
        if st.hostSinceBase { return (nil, "full(host)") }
        if st.baseViewport != size { return (nil, "full(viewport)") }
        let fonts = WebFontRegistry.layoutGenerationNow
        if st.baseFontGeneration != fonts { return (nil, "full(fonts)") }
        let baseStyles = StyleMapSnapshotView(current: styles, overrides: edit.previous)
        // Every entry the restyle rewrote (also descendants re-resolved for an inherited value).
        let restyled = affected.union(edit.previous.keys)
        let p = document.withReadBatch {
            HydraStreamRelayout.prepare(styleMap: styles, baseStyles: baseStyles, affected: restyled,
                                        affectedNodes: affectedNodes, dirtyNodes: r.dirtyNodes, contentDirty: r.contentDirty,
                                        childIDLists: st.childIDLists, detachedSinceBase: st.detachedSinceBase,
                                        imgAttributesBefore: r.imgBefore, canvasAttributesBefore: r.canvasBefore,
                                        layoutTagAttributesBefore: r.tagBefore)
        }
        let key = document.withReadBatch { HydraStreamRelayout.outcomeKey(p) }
        let nothingDirty = p.styleDirty.isEmpty && p.inFlowContent.isEmpty && p.newOutOfFlow.isEmpty
        if !HydraStreamRelayout.memoryLegacy, !nothingDirty, let o = st.outcomes[key], let fullMs = st.lastFullMs,
           !o.ok || o.ms > fullMs, o.skips < HydraStreamRelayout.memoryRetryAfter {
            st.outcomes[key] = (o.ok, o.ms, o.skips + 1)
            st.counts.skipped += 1
            let why = o.ok ? String(format: "slower %.0f > %.0f ms", o.ms, fullMs) : "fell back"
            if HydraStreamRelayout.debug { print("[HydraRelayout] skip: this dirty set \(why) last time") }
            return (nil, "full(known: \(why))")
        }
        let t0 = CACurrentMediaTime()
        let (result, mode) = HydraStreamRelayout.relayout(p, root: document, styleMap: styles, baseStyles: baseStyles,
                                                          base: base, viewport: viewport, textMeasurer: measurer,
                                                          memo: memo, memoFontGeneration: fonts)
        if !HydraStreamRelayout.memoryLegacy, !nothingDirty {
            if st.outcomes.count > 256 { st.outcomes.removeAll() }
            st.outcomes[key] = (result != nil, (CACurrentMediaTime() - t0) * 1000, 0)
        }
        if result == nil { st.counts.fallback += 1 }
        if result != nil {
            st.detachedSinceBase = p.detached
            if !mode.hasPrefix("incremental(clean") { st.detachedSinceBase.removeAll() }
        }
        if HydraStreamRelayout.debug {
            print("[HydraRelayout] \(mode) dirty=\(r.dirtyNodes.count) content=\(r.contentDirty.count) restyled=\(restyled.count)"
                  + (p.notes.isEmpty ? "" : " " + p.notes.joined(separator: " ")))
        }
        return (result, mode)
    }

    /// The new base: the layout this render published, and the child lists it saw.
    func relayoutCommit(_ layout: CSSLayoutEngine.LayoutResult, incremental: Bool, inputs r: HydraStreamRelayout.RenderInputs,
                        affectedNodes: [UUID: HNode], size: CGSize, fontGeneration: Int, parserDone: Bool, fullMs: Double) {
        let st = relayout
        if !incremental { st.lastFullMs = fullMs }
        guard !HydraStreamRelayout.legacy else { return }
        st.base = layout
        st.hostNodes.removeAll()
        if incremental {
            st.counts.incremental += 1
            if r.parserDiffed { st.parserSinceBase = false }
            document.withReadBatch {
                HydraStreamRelayout.recordChildLists(r.dirtyNodes + Array(affectedNodes.values), into: &st.childIDLists)
                if !parserDone, !HydraStreamParserRecord.legacy {
                    HydraStreamParserRecord.recordTrailingText(r.dirtyNodes + Array(affectedNodes.values), into: &st.parserTrailingText)
                }
            }
            return
        }
        st.counts.full += 1
        st.baseViewport = size
        st.baseFontGeneration = fontGeneration
        st.detachedSinceBase.removeAll()
        st.hostSinceBase = false
        // While the parser runs every layout is full: the child-list record is taken once it is done. Not legacy: the
        // record is taken at every full layout, and only a parser step that builds something makes the next one full
        // (HydraStreamParserRecord.swift).
        if parserDone || !HydraStreamParserRecord.legacy {
            st.parserSinceBase = false
            st.childIDLists = document.withReadBatch { HydraStreamRelayout.snapshotChildLists(document) }
            st.parserTrailingText = parserDone ? [:]
                : document.withReadBatch { HydraStreamParserRecord.snapshotTrailingText(document) }
        }
    }
}
#endif
