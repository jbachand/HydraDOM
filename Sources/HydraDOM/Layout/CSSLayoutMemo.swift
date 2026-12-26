import Foundation
import CoreGraphics

// MARK: - Subtree reuse in full layouts (retail page, 2026-10-23)
//
// A forced flush whose incremental relayout finds no boundary falls back to a full layout of the document
// (CSSLayoutInvalidation.swift). On a retail site's home page that happened 36 times in 40 s, 4.5 s of layout while the
// page thread waited: Swiper writes one slide's `width`, reads `offsetWidth`, and every ancestor of the slide is a flex
// / grid item whose size can follow its content, so no ancestor can be relaid alone. WebKit relays out only the dirty
// chain and keeps every clean child's layout; this file gives the full layout the same shortcut: `layoutNode` of a box
// whose subtree is unchanged since the previous full layout, called with the same inputs as there, replays that call's
// output (translated) instead of laying the subtree out again.
//
// It is a pure-function cache, validated, not trusted:
//  * Records. At the end of every full layout that records, each node of the
//    document gets a `NodeRecord` (its style, attributes, text, flow-child ids,
//    markers and generated boxes included). The next full layout compares the
//    current tree with them first; a node that differs, and every ancestor of it,
//    is dirty. A clean box's subtree is exactly what it was.
//  * Entries. A box laid out by `layoutNode` that is a block-level formatting
//    context root (flex, grid, flow-root / overflow block, list item…), in flow,
//    with no float active anywhere, and whose call produced nothing that leaves
//    the subtree (no deferred absolute / fixed / sticky box, no table, no subgrid,
//    no percentage resolution claimed for a descendant before the call), records
//    the call's inputs (available width, depth, percentage-height base, the
//    stretch override, the box's own style at entry, pass flags) and, at exit,
//    every per-node output of its subtree (rects, fragments, paint boxes, run
//    frames, baselines, cursors, clearance, width-dependent style resolutions,
//    used flex margins / grid tracks), present or absent.
//  * Reuse. A later `layoutNode` of a clean box with an entry whose inputs are
//    equal writes those outputs back, moved by the difference of the call's
//    content origin, and returns the recorded size. The entries of nested boxes
//    are carried over to the new memo.
// The memo is dropped when the viewport, quirks mode or web-font generation
// changes. `HYDRADOM_LAYOUT_MEMO=0` = off (A/B), `HYDRADOM_LAYOUT_MEMO_VERIFY=1` = every
// layout that reused a subtree is compared with a plain one (`[MemoVerify]`),
// `HYDRADOM_LAYOUT_MEMO_DEBUG=1` = one `[LayoutMemo]` line per full layout.

nonisolated final class CSSLayoutMemo: @unchecked Sendable {
    nonisolated static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_LAYOUT_MEMO"] != "0"
    nonisolated static let verify = ProcessInfo.processInfo.environment["HYDRADOM_LAYOUT_MEMO_VERIFY"] == "1"
    nonisolated static let debug = ProcessInfo.processInfo.environment["HYDRADOM_LAYOUT_MEMO_DEBUG"] == "1"
    /// A subtree smaller than this is not worth an entry.
    nonisolated static let minimumNodes = 12

    struct NodeRecord {
        let style: ResolvedStyle?
        let attributes: [String: String]
        let text: String?
        let children: [UUID]
    }

    struct NodeSnapshot {
        let id: UUID
        let rect: CGRect?
        let fragments: [CGRect]?
        let paintBoxes: [CGRect]?
        let runFrame: CGRect?
        let atomicRunBox: (top: CGFloat, height: CGFloat)?
        let lineBaseline: CGFloat?
        let trailingCursor: CGFloat?
        let clearance: CGFloat?
        let floatAvoidanceX: CGFloat?
        let clearanceCut: Bool
        let shrinkToFit: CGFloat?
        /// The engine's style box after the call when its percentages / sizing keywords were resolved in it.
        let resolvedStyle: ResolvedStyle?
        let flexMargins: CSSEdgeInsets?
        let gridTracks: GridUsedTracks.Entry?
    }

    nonisolated static let missDebug = ProcessInfo.processInfo.environment["HYDRADOM_INC_MEMO_DEBUG"] == "1"
    struct Key {
        let availableWidth: CGFloat
        let depth: Int
        let percentHeightBase: CGFloat?
        let stretchedCrossOverride: CGFloat?
        let blocksInInlineAsLines: Bool
        let flags: UInt8
        let entryStyle: ResolvedStyle
        let resolvedAtEntry: Bool
        let shrinkToFit: CGFloat?

        func matches(_ o: Key) -> Bool {
            availableWidth == o.availableWidth && depth == o.depth && percentHeightBase == o.percentHeightBase
                && stretchedCrossOverride == o.stretchedCrossOverride && blocksInInlineAsLines == o.blocksInInlineAsLines
                && flags == o.flags && resolvedAtEntry == o.resolvedAtEntry && shrinkToFit == o.shrinkToFit
                && ResolvedStyle.sameContent(entryStyle, o.entryStyle)
        }
    }

    struct Entry {
        let key: Key
        let origin: CGPoint
        let size: CGSize
        let nodes: [NodeSnapshot]
        let nodeCount: Int
        let maxDepth: Int
    }

    let viewport: CGSize
    let fontGeneration: Int
    let quirks: Bool
    let limitedQuirks: Bool
    var records: [UUID: NodeRecord] = [:]
    var entries: [UUID: Entry] = [:]
    /// Node snapshots held by `entries` (memory cap: `maxSnapshotNodes`).
    var snapshotNodes = 0
    /// ~250 B a snapshot: ≤ ~20 MB per memo. Entries past it are not recorded (the layout still runs).
    nonisolated static let maxSnapshotNodes = Int(ProcessInfo.processInfo.environment["HYDRADOM_LAYOUT_MEMO_MAX_NODES"] ?? "") ?? 80_000

    init(viewport: CGSize, fontGeneration: Int, quirks: Bool, limitedQuirks: Bool) {
        self.viewport = viewport
        self.fontGeneration = fontGeneration
        self.quirks = quirks
        self.limitedQuirks = limitedQuirks
    }

    func compatible(viewport v: CGSize, fontGeneration g: Int, quirks q: Bool, limitedQuirks l: Bool) -> Bool {
        viewport == v && fontGeneration == g && quirks == q && limitedQuirks == l
    }

    /// The layout-relevant children of `n`, as `pinPassFlags` walks them: the flat tree, generated boxes, the marker.
    static func walkChildren(_ n: HNode, store: PseudoElementStore) -> [HNode] {
        var out = store.flowChildren(of: n)
        guard n.nodeType == .element else { return out }
        if let m = store.marker(of: n.id), !m.inside { out.append(m.node) }
        // A shadow host's light children outside its flat tree are not laid out, but a change to them
        // must not slip through either.
        let light = n.children
        if !light.isEmpty, light.count != n.flatTreeChildren.count {
            let have = Set(out.map(\.hkey))
            for c in light where !have.contains(c.hkey) { out.append(c) }
        }
        return out
    }

    /// Ids of nodes whose subtree differs from `records` (the node or a descendant changed); nil = no records.
    func dirtySubtrees(root: HNode, styleMap: [UUID: ResolvedStyle]) -> Set<UUID> {
        var dirty = Set<UUID>()
        let store = PseudoElementStore.shared
        // Iterative post-order: a node is dirty when it differs or a child is dirty.
        var stack: [(HNode, [HNode], Int, Bool)] = []   // node, children, next child, differs so far
        func open(_ n: HNode) -> (HNode, [HNode], Int, Bool) {
            let kids = Self.walkChildren(n, store: store)
            var differs = true
            if let r = records[n.id] {
                differs = false
                let s = styleMap[n.id]
                switch (r.style, s) {
                case (nil, nil): break
                case let (a?, b?): if !ResolvedStyle.sameContent(a, b) { differs = true }
                default: differs = true
                }
                if !differs, r.attributes != n.attributes { differs = true }
                if !differs, n.nodeType == .text || n.nodeType == .comment, r.text != n.textContent { differs = true }
                if !differs {
                    if r.children.count != kids.count { differs = true }
                    else { for (i, k) in kids.enumerated() where r.children[i] != k.id { differs = true; break } }
                }
            }
            return (n, kids, 0, differs)
        }
        stack.append(open(root))
        var visited = 0
        while !stack.isEmpty {
            visited += 1
            if visited > 2_000_000 { return [root.id] }
            let top = stack.count - 1
            let (n, kids, i, differs) = stack[top]
            if i < kids.count {
                stack[top].2 = i + 1
                stack.append(open(kids[i]))
                continue
            }
            stack.removeLast()
            if differs {
                dirty.insert(n.id)
                if !stack.isEmpty { stack[stack.count - 1].3 = true }
            }
        }
        return dirty
    }

    /// Fills `records` for the whole document (end of a recording layout).
    func recordTree(root: HNode, styleMap: [UUID: ResolvedStyle]) {
        let store = PseudoElementStore.shared
        var stack = [root]
        records.reserveCapacity(styleMap.count + 64)
        var visited = 0
        while let n = stack.popLast() {
            visited += 1
            if visited > 2_000_000 { records = [:]; return }
            let kids = Self.walkChildren(n, store: store)
            records[n.id] = NodeRecord(style: styleMap[n.id], attributes: n.attributes,
                                       text: (n.nodeType == .text || n.nodeType == .comment) ? n.textContent : nil,
                                       children: kids.map(\.id))
            stack.append(contentsOf: kids)
        }
    }
}

// MARK: - Verify (`HYDRADOM_LAYOUT_MEMO_VERIFY=1`)

extension CSSLayoutMemo {
    static func compare(root: HNode, memo r: CSSLayoutEngine.LayoutResult, plainRects: [UUID: CGRect],
                        plain p: CSSLayoutEngine, reused: Int) {
        var labels: [UUID: String] = [:]
        var stack = [root]
        let store = PseudoElementStore.shared
        while let n = stack.popLast() {
            labels[n.id] = n.nodeType == .element ? CSSLayoutEngine.label(n) : "#\(n.nodeType)"
            stack.append(contentsOf: walkChildren(n, store: store))
        }
        func near(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) < 0.01 && abs(a.minY - b.minY) < 0.01 && abs(a.width - b.width) < 0.01 && abs(a.height - b.height) < 0.01
        }
        func nearList(_ a: [CGRect]?, _ b: [CGRect]?) -> Bool {
            switch (a, b) {
            case (nil, nil): return true
            case let (x?, y?): return x.count == y.count && zip(x, y).allSatisfy { near($0, $1) }
            default: return false
            }
        }
        var diffs: [String] = []
        // Ids outside the tree are per-engine synthetic boxes (anonymous table parts): not comparable.
        func check(_ what: String, _ ids: Set<UUID>, _ same: (UUID) -> Bool, _ show: (UUID) -> String) {
            for id in ids where labels[id] != nil && !same(id) {
                diffs.append("\(what) \(labels[id] ?? String(id.uuidString.prefix(8))) \(show(id))")
            }
        }
        check("rect", Set(r.rects.keys).union(plainRects.keys), { id in
            switch (r.rects[id], plainRects[id]) {
            case (nil, nil): return true
            case let (a?, b?): return near(a, b)
            default: return false
            }
        }, { id in "memo=\(r.rects[id].map { "\($0)" } ?? "nil") plain=\(plainRects[id].map { "\($0)" } ?? "nil")" })
        check("frags", Set(r.fragmentRects.keys).union(p.lastFragmentRects.keys), { nearList(r.fragmentRects[$0], p.lastFragmentRects[$0]) }, { _ in "" })
        check("paint", Set(r.inlinePaintBoxes.keys).union(p.lastInlinePaintBoxes.keys), { nearList(r.inlinePaintBoxes[$0], p.lastInlinePaintBoxes[$0]) }, { _ in "" })
        check("run", Set(r.runFrames.keys).union(p.lastRunFrames.keys), { id in
            switch (r.runFrames[id], p.lastRunFrames[id]) {
            case (nil, nil): return true
            case let (a?, b?): return near(a, b)
            default: return false
            }
        }, { _ in "" })
        check("cursor", Set(r.trailingStaticCursors.keys).union(p.lastTrailingStaticCursors.keys), { id in
            switch (r.trailingStaticCursors[id], p.lastTrailingStaticCursors[id]) {
            case (nil, nil): return true
            case let (a?, b?): return abs(a - b) < 0.01
            default: return false
            }
        }, { _ in "" })
        check("visual", Set(r.visualRects.keys).union(p.lastVisualRects.keys), { id in
            switch (r.visualRects[id], p.lastVisualRects[id]) {
            case (nil, nil): return true
            case let (a?, b?): return near(a, b)
            default: return false
            }
        }, { _ in "" })
        if r.fixedNodeIDs != p.lastFixedNodeIDs { diffs.append("fixedNodeIDs") }
        if Set(r.stickyConstraints.keys) != Set(p.lastStickyConstraints.keys) { diffs.append("sticky") }
        print("[MemoVerify] reused=\(reused) \(diffs.count) differences" + (diffs.isEmpty ? "" : ": " + diffs.prefix(8).joined(separator: "; ")))
    }
}

// MARK: - Engine side

extension CSSLayoutEngine {

    /// What `memoBeginRecord` captured at a call's entry.
    struct MemoProbe {
        let key: CSSLayoutMemo.Key
        let origin: CGPoint
        let claimSeq: Int
        let counts: [Int]
        let nodeCount: Int
        let maxDepth: Int
        let depthReported: Bool
    }

    var memoActive: Bool { memoUse != nil || memoRecord != nil }
    /// `HYDRADOM_INC_MEMO_DEBUG=1`: why each key missed (field names), summed per incremental job.
    var memoMissWhy: [String: Int] {
        get { memoMissWhyStore }
        set { memoMissWhyStore = newValue }
    }

    nonisolated static let memoTableDisplays: Set<CSSDisplay> = [.table, .inlineTable, .tableRow, .tableRowGroup, .tableCell,
                                                                  .tableCaption, .tableColumn, .tableColumnGroup]

    /// The pass's fast-path flags (`hasPercentEdges`…) are not inputs: they only skip work that is a no-op for the
    /// boxes without the feature, and an incremental engine takes them over its own subtree (`pinPassFlags`).
    private func memoPassFlags() -> UInt8 {
        (quirksMode ? 8 : 0) | (limitedQuirksMode ? 16 : 0)
    }

    private func memoFloatsActive() -> Bool {
        floatContexts.values.contains { !$0.isEmpty }
    }

    private func memoCounts() -> [Int] {
        [deferredAbsolutes.count, fixedBoxes.count, stickyBoxes.count, fixedNodeIDs.count, stickyConstraints.count,
         anonymousTables.count, anonymousRowCells.count, orphanTableMembers.count, tableSizingCache.count,
         tableBaselines.count, gridSubgridContexts.count, collapsedBorders.count, preCollapseStyles.count,
         floatLayoutInProgress.count, splitInlineParts.count, floatContexts.values.reduce(0) { $0 + ($1.isEmpty ? 0 : 1) }]
    }

    /// The box kinds an entry may be made for (cheap checks; the rest is decided at exit).
    private func memoCandidateStyle(_ node: HNode) -> ResolvedStyle? {
        guard let boxed = styleMap[node.id] else { return nil }
        let s = boxed.style
        switch s.display {
        case .block, .listItem, .flex, .grid: break
        default: return nil
        }
        guard s.position == .static || s.position == .relative, s.cssFloat == .none, !s.isSkippedContent else { return nil }
        if let tag = node.tagName {
            if Self.replacedElements.contains(tag) || Self.skipTags.contains(tag) || tag == "html" || tag == "body" { return nil }
        }
        if s.display != .flex && s.display != .grid, !establishesBlockFormattingContext(node, style: s) { return nil }
        if htmlTablePartDisplay(boxed) != nil { return nil }
        return s
    }

    private func memoKey(_ node: HNode, style: ResolvedStyle, availableWidth: CGFloat, depth: Int) -> CSSLayoutMemo.Key {
        CSSLayoutMemo.Key(availableWidth: availableWidth, depth: depth, percentHeightBase: percentHeightBase,
                          stretchedCrossOverride: stretchedCrossOverride,
                          blocksInInlineAsLines: measuringBlocksInInlineAsLines, flags: memoPassFlags(),
                          entryStyle: style, resolvedAtEntry: memoResolvedAtEntry(node.id, style),
                          shrinkToFit: shrinkToFitContentWidth[node.id])
    }

    /// Whether the box's own width-dependent values were resolved before the call. Only a box that has some (percentage
    /// padding / margin, intrinsic width keywords: what `resolveWidthDependentValues` rewrites and `pinPassFlags` looks
    /// for) can lay out differently either way, so for any other box the answer is false. A boundary relayout's engine
    /// pins `hasWidthDependentValues` off for a subtree without such values and never claims, while the full pass that
    /// recorded the entry claimed every child: the raw bit then missed on every box of the subtree (incremental memo
    /// fix). `HYDRADOM_INC_MEMO_RESOLVED_LEGACY=1` = raw bit.
    nonisolated static let memoResolvedLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_INC_MEMO_RESOLVED_LEGACY"] == "1"
        if on { print("[LayoutMemo] key keeps the raw resolved-at-entry bit (HYDRADOM_INC_MEMO_RESOLVED_LEGACY=1)") }
        return on
    }()
    private func memoResolvedAtEntry(_ id: UUID, _ s: ResolvedStyle) -> Bool {
        guard widthDependentResolved.contains(id) else { return false }
        if Self.memoResolvedLegacy { return true }
        return !s.paddingPercent.isEmpty || !s.marginPercent.isEmpty
            || s.widthSizing != nil || s.minWidthSizing != nil || s.maxWidthSizing != nil
    }

    /// A reused call's size, or nil (lay it out).
    func memoReuse(_ node: HNode, availableWidth: CGFloat, parentContentOrigin: CGPoint, depth: Int) -> CGSize? {
        guard let memo = memoUse, let entry = memo.entries[node.id], !memoDirty.contains(node.id),
              memo.records[node.id] != nil, !memoFloatsActive(),
              let style = memoCandidateStyle(node) else { return nil }
        let key = memoKey(node, style: style, availableWidth: availableWidth, depth: depth)
        guard key.matches(entry.key) else {
            memoMisses += 1
            if CSSLayoutMemo.missDebug {
                let o = entry.key
                var why: [String] = []
                if key.availableWidth != o.availableWidth { why.append("width") }
                if key.depth != o.depth { why.append("depth \(key.depth)/\(o.depth)") }
                if key.percentHeightBase != o.percentHeightBase { why.append("pctH") }
                if key.stretchedCrossOverride != o.stretchedCrossOverride { why.append("stretch") }
                if key.blocksInInlineAsLines != o.blocksInInlineAsLines { why.append("bil") }
                if key.flags != o.flags { why.append("flags") }
                if key.resolvedAtEntry != o.resolvedAtEntry { why.append(key.resolvedAtEntry ? "resolvedNow" : "resolvedThen") }
                if key.shrinkToFit != o.shrinkToFit { why.append("stf") }
                if !ResolvedStyle.sameContent(key.entryStyle, o.entryStyle) { why.append("style") }
                memoMissWhy[why.joined(separator: "+"), default: 0] += 1
                if key.depth != o.depth, memoMissWhy["_printed", default: 0] < 3 {
                    memoMissWhy["_printed", default: 0] += 1
                    var td = 0, p = node.parent, chain: [String] = []
                    while let q = p { td += 1; if chain.count < 40 { chain.append(CSSLayoutEngine.label(q)) }; p = q.parent }
                    print("[IncMemo] depth-miss \(CSSLayoutEngine.label(node)) now=\(key.depth) then=\(o.depth) tree=\(td) up=\(chain.joined(separator: "<"))")
                }
            }
            return nil
        }
        // No descendant may have had its percentages resolved by an earlier call this pass.
        if hasWidthDependentValues {
            for snap in entry.nodes.dropFirst() where widthDependentResolved.contains(snap.id) { memoMisses += 1; return nil }
        }
        let dx = parentContentOrigin.x - entry.origin.x, dy = parentContentOrigin.y - entry.origin.y
        func mv(_ r: CGRect) -> CGRect { (dx == 0 && dy == 0) ? r : r.offsetBy(dx: dx, dy: dy) }
        for s in entry.nodes {
            let id = s.id
            if let r = s.rect { results[id] = mv(r) } else { results.removeValue(forKey: id) }
            if let f = s.fragments { fragmentRects[id] = f.map(mv) } else { fragmentRects.removeValue(forKey: id) }
            if let p = s.paintBoxes { inlinePaintBoxes[id] = p.map(mv) } else { inlinePaintBoxes.removeValue(forKey: id) }
            if let r = s.runFrame { runFrames[id] = mv(r) } else { runFrames.removeValue(forKey: id) }
            if let a = s.atomicRunBox { atomicRunBox[id] = a } else { atomicRunBox.removeValue(forKey: id) }
            if let b = s.lineBaseline { inlineLineBaselines[id] = b } else { inlineLineBaselines.removeValue(forKey: id) }
            if let t = s.trailingCursor { trailingStaticCursors[id] = t } else { trailingStaticCursors.removeValue(forKey: id) }
            if let c = s.clearance { clearanceByNode[id] = c } else { clearanceByNode.removeValue(forKey: id) }
            if let x = s.floatAvoidanceX { floatAvoidanceX[id] = x } else { floatAvoidanceX.removeValue(forKey: id) }
            if s.clearanceCut { clearanceCutBottom.insert(id) } else { clearanceCutBottom.remove(id) }
            if let w = s.shrinkToFit { shrinkToFitContentWidth[id] = w } else { shrinkToFitContentWidth.removeValue(forKey: id) }
            if let st = s.resolvedStyle, let box = styleMap[id] {
                box.style = st
                if widthDependentResolved.insert(id).inserted { memoNoteClaim(id) }
            }
            if let m = s.flexMargins { FlexItemUsedMargins.record(id, m) }
            if let g = s.gridTracks { GridUsedTracks.record(id, g) }
            if let rec = memoRecord, let e = memo.entries[id], rec.snapshotNodes + e.nodes.count <= CSSLayoutMemo.maxSnapshotNodes {
                rec.entries[id] = e
                rec.snapshotNodes += e.nodes.count
            }
        }
        currentNodeCount += entry.nodeCount
        if entry.maxDepth > currentMaxDepth { currentMaxDepth = entry.maxDepth }
        memoHits += 1
        memoReusedNodes += entry.nodes.count
        return entry.size
    }

    func memoBeginRecord(_ node: HNode, availableWidth: CGFloat, parentContentOrigin: CGPoint, depth: Int) -> MemoProbe? {
        guard let rec = memoRecord, rec.snapshotNodes < CSSLayoutMemo.maxSnapshotNodes, !memoFloatsActive(),
              let style = memoCandidateStyle(node) else { return nil }
        return MemoProbe(key: memoKey(node, style: style, availableWidth: availableWidth, depth: depth),
                         origin: parentContentOrigin, claimSeq: memoClaimCounter, counts: memoCounts(),
                         nodeCount: currentNodeCount, maxDepth: currentMaxDepth, depthReported: depthLimitReported)
    }

    func memoEndRecord(_ probe: MemoProbe, _ node: HNode, size: CGSize) {
        guard let memo = memoRecord, depthLimitReported == probe.depthReported, memoCounts() == probe.counts,
              !memoFloatsActive() else { return }
        let store = PseudoElementStore.shared
        var nodes: [CSSLayoutMemo.NodeSnapshot] = []
        var stack = [node]
        var elements = 0
        while let n = stack.popLast() {
            if nodes.count > 40_000 { return }
            let id = n.id
            if n.nodeType == .element {
                elements += 1
                if n != node {
                    // Resolved before this call (by an earlier call of this pass): a hidden input.
                    if let seq = memoClaimSeq[id], seq < probe.claimSeq { return }
                    if let tag = n.tagName, tag == "table" || tag == "iframe" { return }
                    // Table boxes lay out through per-pass anonymous boxes (synthetic nodes outside the tree).
                    if let st = styleMap[id]?.style,
                       Self.memoTableDisplays.contains(st.display) || (st.computedDisplay?.hasPrefix("table") ?? false)
                        || (st.computedDisplay?.hasPrefix("inline-table") ?? false) { return }
                }
            }
            let resolved = widthDependentResolved.contains(id) ? styleMap[id]?.style : nil
            nodes.append(CSSLayoutMemo.NodeSnapshot(
                id: id, rect: results[id], fragments: fragmentRects[id], paintBoxes: inlinePaintBoxes[id],
                runFrame: runFrames[id], atomicRunBox: atomicRunBox[id], lineBaseline: inlineLineBaselines[id],
                trailingCursor: trailingStaticCursors[id], clearance: clearanceByNode[id],
                floatAvoidanceX: floatAvoidanceX[id], clearanceCut: clearanceCutBottom.contains(id),
                shrinkToFit: shrinkToFitContentWidth[id], resolvedStyle: resolved,
                flexMargins: n.nodeType == .element ? FlexItemUsedMargins.margins(of: id) : nil,
                gridTracks: n.nodeType == .element ? GridUsedTracks.entry(of: id) : nil))
            stack.append(contentsOf: CSSLayoutMemo.walkChildren(n, store: store))
        }
        guard elements >= CSSLayoutMemo.minimumNodes,
              memo.snapshotNodes + nodes.count <= CSSLayoutMemo.maxSnapshotNodes else { return }
        if let old = memo.entries[node.id] { memo.snapshotNodes -= old.nodes.count }
        memo.snapshotNodes += nodes.count
        memo.entries[node.id] = CSSLayoutMemo.Entry(key: probe.key, origin: probe.origin, size: size, nodes: nodes,
                                                    nodeCount: currentNodeCount - probe.nodeCount,
                                                    maxDepth: max(currentMaxDepth, probe.maxDepth))
    }

    /// Called where `widthDependentResolved` gains an id while recording.
    @inline(__always) func memoNoteClaim(_ id: UUID) {
        guard memoRecord != nil else { return }
        memoClaimSeq[id] = memoClaimCounter
        memoClaimCounter += 1
    }
}
