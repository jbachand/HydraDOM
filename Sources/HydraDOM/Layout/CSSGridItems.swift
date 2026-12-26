import Foundation
import CoreGraphics

// MARK: - CSS Grid: per-axis sizing drivers and grid item alignment
//
// `layoutGridContainer` (Layout/CSSGridLayout.swift) sequences these; the §12 algorithm itself is `gridSizeTracks`
// (Layout/CSSGridTrackSizing.swift).
//
//   * `gridSizeColumns`   §12.4-§12.8 in the inline axis, item contributions
//                         from the intrinsic width measurements, §6.6 the
//                         automatic minimum; then `justify-content` (§11.1).
//   * `gridLayoutItemsInColumns`  each item laid out once in its column area
//                         at its used width: stretched, or fit-content under
//                         any other `justify-self` / an `auto` margin (§11.3);
//                         its margin box aligned in the area (Box Align 3 §6.1,
//                         unsafe unless declared `safe`).
//   * `gridSizeRows`      §12 in the block axis from the laid-out heights
//                         (baseline-shimmed, §12.5 step 1), the container's
//                         height, `align-content` (§11.1).
//   * `gridAlignItemsInAreas`  block-axis self-alignment incl. stretch, auto
//                         margins (§11.2), first/last baseline sharing, then
//                         relative offsets (Position 3 §3.1).
//   * `gridIntrinsicContentWidth`  the container's own min-/max-content width
//                         (§12 under a min-/max-content constraint, §5.2).
//
// All of these are out of line: `layoutGridContainer` is on the layout
// recursion path, and only `gridLayoutItemsInColumns` / the stretch relayout
// recurse — their frames hold no `ResolvedStyle`.

extension CSSLayoutEngine {

    /// The used geometry of one grid container's layout, shared by the steps.
    nonisolated final class GridLayoutRun {
        var columns: [CGFloat] = []
        var rows: [CGFloat] = []
        /// Offset of the first track and the distance between tracks beyond
        /// their sizes (gap + distributed space, §11.1).
        var columnLead: CGFloat = 0
        var columnStep: CGFloat = 0
        var rowLead: CGFloat = 0
        var rowStep: CGFloat = 0
        /// Per item (index into `GridBuild.items`).
        var borderX: [CGFloat] = []      // border-box left, relative to the content box
        var availableWidth: [CGFloat] = []
        var outerHeight: [CGFloat] = []  // laid-out margin-box height
        var marginTop: [CGFloat] = []
        var marginBottom: [CGFloat] = []
        var marginLeft: [CGFloat] = []
        var marginRight: [CGFloat] = []
        /// 0 none, 1 first baseline, 2 last baseline (§11.5 / Box Align 3 §9).
        var baselineKind: [UInt8] = []
        var baselineShim: [CGFloat] = []
        /// The percentage-height base each item was laid out against in step 4
        /// (its grid area's height when every spanned row is fixed, else nil).
        var areaPercentBase: [CGFloat?] = []

        func trackStart(_ sizes: [CGFloat], lead: CGFloat, step: CGFloat, _ i: Int) -> CGFloat {
            lead + sizes.prefix(i).reduce(0, +) + step * CGFloat(i)
        }
        func area(_ sizes: [CGFloat], lead: CGFloat, step: CGFloat, start: Int, span: Int) -> (CGFloat, CGFloat) {
            guard !sizes.isEmpty else { return (lead, 0) }
            let s = Swift.min(Swift.max(0, start), sizes.count - 1)
            let e = Swift.min(sizes.count, s + Swift.max(1, span))
            let x = trackStart(sizes, lead: lead, step: step, s)
            let w = sizes[s..<e].reduce(0, +) + step * CGFloat(e - s - 1)
            return (x, w)
        }
        func columnArea(_ start: Int, _ span: Int) -> (CGFloat, CGFloat) {
            area(columns, lead: columnLead, step: columnStep, start: start, span: span)
        }
        func rowArea(_ start: Int, _ span: Int) -> (CGFloat, CGFloat) {
            area(rows, lead: rowLead, step: rowStep, start: start, span: span)
        }
        func rowTops() -> [CGFloat] {
            rows.indices.map { trackStart(rows, lead: rowLead, step: rowStep, $0) }
        }
    }

    // MARK: Tracks of one axis

    /// §11.1 sizing functions of every final track of an axis (a subgridded
    /// axis takes its parent's sizes, handed down as the legacy list).
    func gridAxisSizingTracks(_ grid: GridBuild, columns: Bool, base: CGFloat?) -> [GridSizingTrack] {
        let plan = columns ? grid.columns : grid.rows
        if plan.subgridSizes != nil {
            return (columns ? grid.columnTracks : grid.rowTracks).map { Self.gridSizingTrack(legacy: $0) }
        }
        return (0..<plan.count).map { Self.gridSizingTrack(plan.track($0), base: base) }
    }

    /// Per item: does it span a track with an `auto` minimum, a flexible
    /// track, and the sum of the spanned fixed maxima (nil unless all fixed) —
    /// what §6.6 needs, captured before the tracks start changing.
    func gridMinimumContext(_ tracks: [GridSizingTrack], start: Int, span: Int, gap: CGFloat)
        -> (autoMin: Bool, fixedMax: CGFloat?) {
        let n = tracks.count
        guard n > 0 else { return (false, nil) }
        let s = Swift.min(Swift.max(0, start), n - 1)
        let r = s..<Swift.min(n, s + Swift.max(1, span))
        let spansAuto = r.contains { tracks[$0].minFn == .auto }
        let spansFlex = r.contains { tracks[$0].isFlexible }
        var fixed: CGFloat? = gap * CGFloat(r.count - 1)
        for t in r {
            if case .fixed(let v) = tracks[t].maxFn { fixed = fixed.map { $0 + v } } else { fixed = nil; break }
        }
        // §6.6: only when it spans an `auto` minimum, and a multi-track item
        // only when none of its tracks is flexible.
        return (spansAuto && (r.count == 1 || !spansFlex), fixed)
    }

    // MARK: Columns

    @inline(never)
    func gridSizeColumns(_ grid: GridBuild, run: GridLayoutRun, style: ResolvedStyle,
                         contentWidth: CGFloat, depth: Int) {
        var tracks = gridAxisSizingTracks(grid, columns: true, base: contentWidth)
        let sizing = grid.sizingItems
        let items = sizing.map { GridSizingItem(start: $0.placedCol, span: $0.colSpan) }
        let context = sizing.map { gridMinimumContext(tracks, start: $0.placedCol, span: $0.colSpan,
                                                      gap: grid.columnGap) }
        gridSizeTracks(&tracks, items: items, gap: grid.columnGap, available: contentWidth,
                       constraint: .none, stretchAuto: style.justifyContent == .flexStart,
                       stretchBasis: nil) { i, kind in
            self.gridColumnContribution(sizing[i].node, kind: kind, autoMinimum: context[i].autoMin,
                                        areaFixedMax: context[i].fixedMax, depth: depth)
        }
        run.columns = tracks.map(\.base)

        // §11.1 / Box Align 3 §5: `justify-content` aligns the track set in the
        // content box; distributed space widens the gutters.
        let gap = grid.columnGap
        let n = run.columns.count
        let used = run.columns.reduce(0, +) + gap * CGFloat(Swift.max(0, n - 1))
        let free = Swift.max(0, contentWidth - used)
        var lead: CGFloat = 0, extra: CGFloat = 0
        if free > 0.01, n > 0 {
            switch style.justifyContent {
            case .center: lead = free / 2
            case .flexEnd, .end, .right: lead = free   // Align 3 keywords
            case .spaceBetween: if n > 1 { extra = free / CGFloat(n - 1) }
            case .spaceAround: extra = free / CGFloat(n); lead = extra / 2
            case .spaceEvenly: extra = free / CGFloat(n + 1); lead = extra
            case .flexStart, .start, .left: break
            }
        }
        run.columnLead = lead
        run.columnStep = gap + extra
    }

    /// An item's inline-axis size contribution (Sizing 3 §5.2, Grid 2 §6.6),
    /// outer (margins included; an `auto` margin counts 0).
    @inline(never)
    func gridColumnContribution(_ node: HNode, kind: GridContribution, autoMinimum: Bool,
                                areaFixedMax: CGFloat?, depth: Int) -> CGFloat {
        guard node.nodeType == .element, let boxed = styleMap[node.id] else {
            // An anonymous item (a text run): its content.
            let st = ResolvedStyle()
            switch kind {
            case .maxContent: return measureMaxContentWidth(node, style: st, depth: depth + 1)
            case .minContent: return measureMinContentWidth(node, style: st, depth: depth + 1)
            case .minimum: return autoMinimum ? measureMinContentWidth(node, style: st, depth: depth + 1) : 0
            }
        }
        let st = boxed.style
        let margins = (st.marginAutoLeft ? 0 : st.margin.left) + (st.marginAutoRight ? 0 : st.margin.right)
        let replaced = node.tagName.map { Self.replacedElements.contains($0) } ?? false
        func minContent() -> CGFloat {
            // A replaced box's min-content size is its natural size.
            replaced ? measureMaxContentWidth(node, style: st, depth: depth + 1)
                     : measureMinContentWidth(node, style: st, depth: depth + 1)
        }
        switch kind {
        case .maxContent:
            return measureMaxContentWidth(node, style: st, depth: depth + 1) + margins
        case .minContent:
            return minContent() + margins
        case .minimum:
            let edges = st.padding.left + st.padding.right
                + (st.border.leftWidth ?? st.border.width) + (st.border.rightWidth ?? st.border.width)
            if st.minWidth != nil || st.minWidthPercent != nil || st.minWidthCalcExpr != nil {
                let mw = resolveMinWidth(style: st, availableWidth: 0)
                return (st.boxSizing == .borderBox ? Swift.max(mw, edges) : mw + edges) + margins
            }
            // §6.6 the automatic minimum size: the content-based minimum
            // (specified size suggestion, else the content size suggestion),
            // capped by `max-width`; 0 for a scroll container or when it does
            // not apply.
            guard autoMinimum, !st.isScrollContainer else { return edges + margins }
            var content = minContent()
            let maxW = resolveMaxWidth(style: st, availableWidth: 0)
            if maxW < .greatestFiniteMagnitude {
                content = Swift.min(content, st.boxSizing == .borderBox ? maxW : maxW + edges)
            }
            // …and clamped by the grid area when its tracks all have fixed maxima.
            if let areaFixedMax { content = Swift.min(content, Swift.max(edges, areaFixedMax - margins)) }
            return Swift.max(content, edges) + margins
        }
    }

    // MARK: Items in their column areas

    /// What the inline-axis layout of one item needs, read out of line.
    struct GridInlinePlan {
        var available: CGFloat = 0
        var marginLeft: CGFloat = 0
        var marginRight: CGFloat = 0
        var marginTop: CGFloat = 0
        var marginBottom: CGFloat = 0
        var autoLeft = false
        var autoRight = false
        /// 0 start, 0.5 center, 1 end (after `auto` margins).
        var fraction: CGFloat = 0
        var safe = false
    }

    @inline(never)
    func gridInlinePlan(_ node: HNode, container: ResolvedStyle, areaWidth: CGFloat, depth: Int) -> GridInlinePlan {
        var p = GridInlinePlan()
        p.available = areaWidth
        guard node.nodeType == .element, let boxed = styleMap[node.id] else { return p }
        let st = boxed.style
        p.autoLeft = st.marginAutoLeft
        p.autoRight = st.marginAutoRight
        p.marginLeft = st.marginAutoLeft ? 0 : st.margin.left
        p.marginRight = st.marginAutoRight ? 0 : st.margin.right
        p.marginTop = st.marginAutoTop ? 0 : st.margin.top
        p.marginBottom = st.marginAutoBottom ? 0 : st.margin.bottom
        let own = st.justifySelf != .auto
        let justify = own ? st.justifySelf : container.justifyItems
        p.safe = own ? st.alignSafety.contains(.justifySelf) : container.alignSafety.contains(.justifyItems)
        switch justify {
        case .center: p.fraction = 0.5
        case .end: p.fraction = 1
        default: p.fraction = 0
        }
        let replaced = node.tagName.map { Self.replacedElements.contains($0) } ?? false
        // §11.3: `normal`/`stretch` fills the area unless the width is not
        // `auto`, an inline margin is `auto` (§11.2), or the box is replaced
        // (`normal` = `start` for it); anything else is fit-content.
        let stretch = (justify == .stretch || justify == .auto) && !p.autoLeft && !p.autoRight && !replaced
        if !stretch, !replaced,
           let stf = shrinkToFitMarginBoxWidth(node, style: st, availableWidth: areaWidth, depth: depth + 1) {
            p.available = stf
        }
        return p
    }

    /// Lays every item out once in its column area (provisionally at the
    /// content top) and records its border-box x and margin-box height.
    @inline(never)
    func gridLayoutItemsInColumns(_ grid: GridBuild, run: GridLayoutRun, style: ResolvedStyle,
                                  contentOrigin: CGPoint, depth: Int) {
        let count = grid.items.count
        run.borderX = [CGFloat](repeating: 0, count: count)
        run.availableWidth = run.borderX
        run.outerHeight = run.borderX
        run.marginTop = run.borderX
        run.marginBottom = run.borderX
        run.marginLeft = run.borderX
        run.marginRight = run.borderX
        gridPrepareAreaPercentBases(grid, run: run)
        for i in 0..<count {
            gridLayoutOneItemInColumns(grid, index: i, run: run, style: style,
                                       contentOrigin: contentOrigin, depth: depth)
        }
    }

    /// One item of `gridLayoutItemsInColumns`. On the recursion path: the
    /// setup that touches `GridItemBox` / styles is out of line
    /// (`gridInlineSetup`), so this frame holds a node and a small plan.
    @inline(never)
    func gridLayoutOneItemInColumns(_ grid: GridBuild, index i: Int, run: GridLayoutRun, style: ResolvedStyle,
                                    contentOrigin: CGPoint, depth: Int) {
        let setup = gridInlineSetup(grid, index: i, run: run, style: style, depth: depth)
        let savedBase = percentHeightBase
        if !Self.gridAreaPercentLegacy, i < run.areaPercentBase.count { percentHeightBase = run.areaPercentBase[i] }
        let size = layoutNode(setup.node, availableWidth: setup.plan.available,
                              parentContentOrigin: CGPoint(x: contentOrigin.x + setup.areaX, y: contentOrigin.y),
                              depth: depth + 1)
        percentHeightBase = savedBase
        gridRecordInlinePlacement(setup.node, index: i, run: run, plan: setup.plan, areaX: setup.areaX,
                                  areaWidth: setup.areaWidth, laidOut: size)
    }

    /// Grid 2 §6.1 / §12.1: a grid item's containing block is its grid area,
    /// so its percentage height (and min/max-height) resolves against the
    /// area's height, not the container's (`aspect-pct` a10k2 / a19k2: 45
    /// against WebKit's 22.5). Before the rows are sized the area is definite
    /// only when every row it spans is a fixed size (+ the gaps inside the
    /// span); otherwise the percentage behaves as `auto` while the item
    /// contributes to the rows (WebKit `GridTrackSizingAlgorithm` lays the
    /// item out with no containing-block height), and
    /// `gridRelayoutAreaPercentItems` lays it out again against the sized area.
    /// `HYDRADOM_GRID_AREA_PERCENT_LEGACY=1` = the container's height, no relayout.
    @inline(never)
    func gridPrepareAreaPercentBases(_ grid: GridBuild, run: GridLayoutRun) {
        run.areaPercentBase = [CGFloat?](repeating: nil, count: grid.items.count)
        guard !Self.gridAreaPercentLegacy else { return }
        let tracks = gridAxisSizingTracks(grid, columns: false, base: percentHeightBase)
        let fixed: [CGFloat?] = tracks.map { t in
            if case .fixed(let lo) = t.minFn, case .fixed(let hi) = t.maxFn, hi <= lo { return lo }
            return nil
        }
        for i in grid.items.indices {
            let start = grid.items[i].placedRow, span = Swift.max(1, grid.items[i].rowSpan)
            guard start >= 0, start + span <= fixed.count else { continue }
            var sum: CGFloat = 0
            var definite = true
            for r in start..<(start + span) {
                guard let v = fixed[r] else { definite = false; break }
                sum += v
            }
            if definite { run.areaPercentBase[i] = sum + grid.rowGap * CGFloat(span - 1) }
        }
    }

    /// After §12 sized the rows: every item whose own height, min-height or
    /// max-height is a percentage and whose area height differs from the base
    /// it was laid out against in step 4 is laid out again in its area (same
    /// width, same column), and its margin-box height updated for alignment.
    /// The rows are not sized again (WebKit does not either).
    @inline(never)
    func gridRelayoutAreaPercentItems(_ grid: GridBuild, run: GridLayoutRun, contentOrigin: CGPoint, depth: Int) {
        guard !Self.gridAreaPercentLegacy else { return }
        for i in grid.items.indices {
            guard let base = gridAreaPercentRelayoutBase(grid, index: i, run: run) else { continue }
            let node = grid.items[i].node
            let (ax, _) = run.columnArea(grid.items[i].placedCol, grid.items[i].colSpan)
            let origin = CGPoint(x: contentOrigin.x + ax, y: contentOrigin.y)   // step 4's provisional place
            let savedBase = percentHeightBase
            percentHeightBase = base
            _ = layoutNode(node, availableWidth: run.availableWidth[i], parentContentOrigin: origin, depth: depth + 1)
            percentHeightBase = savedBase
            gridNoteAreaPercentRelayout(node, index: i, run: run, base: base)
        }
    }

    /// The area height to lay item `i` out against again, or nil when its
    /// height does not depend on a percentage or the base did not change.
    @inline(never)
    func gridAreaPercentRelayoutBase(_ grid: GridBuild, index i: Int, run: GridLayoutRun) -> CGFloat? {
        let node = grid.items[i].node
        guard node.nodeType == .element, let st = styleMap[node.id]?.style else { return nil }
        let percent = st.heightPercent != nil || st.heightCalcExpr != nil
            || st.minHeightPercent != nil || st.minHeightCalcExpr != nil
            || st.maxHeightPercent != nil || st.maxHeightCalcExpr != nil
        guard percent, st.position != .absolute, st.position != .fixed else { return nil }
        let (_, ah) = run.rowArea(grid.items[i].placedRow, grid.items[i].rowSpan)
        if let old = run.areaPercentBase[i], abs(old - ah) < 0.01 { return nil }
        return ah
    }

    @inline(never)
    func gridNoteAreaPercentRelayout(_ node: HNode, index i: Int, run: GridLayoutRun, base: CGFloat) {
        let before = run.outerHeight[i]
        if let rect = results[node.id] { run.outerHeight[i] = rect.height + run.marginTop[i] + run.marginBottom[i] }
        run.areaPercentBase[i] = base
        if Self.gridAreaPercentDebug {
            print("[GridAreaPercent] \(node.tagName ?? "?")#\(node.attributes["id"] ?? "") area=\(base) outer \(before) -> \(run.outerHeight[i])")
        }
    }

    nonisolated static let gridAreaPercentLegacy =
        ProcessInfo.processInfo.environment["HYDRADOM_GRID_AREA_PERCENT_LEGACY"] == "1"
    nonisolated static let gridAreaPercentDebug =
        ProcessInfo.processInfo.environment["HYDRADOM_GRID_AREA_PERCENT_DEBUG"] == "1"

    struct GridInlineSetup {
        var node: HNode
        var plan: GridInlinePlan
        var areaX: CGFloat
        var areaWidth: CGFloat
    }

    @inline(never)
    func gridInlineSetup(_ grid: GridBuild, index i: Int, run: GridLayoutRun, style: ResolvedStyle,
                         depth: Int) -> GridInlineSetup {
        let node = grid.items[i].node
        let (ax, aw) = run.columnArea(grid.items[i].placedCol, grid.items[i].colSpan)
        let p = gridInlinePlan(node, container: style, areaWidth: aw, depth: depth)
        return GridInlineSetup(node: node, plan: p, areaX: ax, areaWidth: aw)
    }

    @inline(never)
    func gridRecordInlinePlacement(_ node: HNode, index i: Int, run: GridLayoutRun, plan p: GridInlinePlan,
                                   areaX: CGFloat, areaWidth: CGFloat, laidOut: CGSize) {
        run.availableWidth[i] = p.available
        run.marginTop[i] = p.marginTop
        run.marginBottom[i] = p.marginBottom
        run.marginLeft[i] = p.marginLeft
        run.marginRight[i] = p.marginRight
        guard let rect = results[node.id] else {
            run.borderX[i] = areaX
            run.outerHeight[i] = laidOut.height
            return
        }
        run.outerHeight[i] = rect.height + p.marginTop + p.marginBottom
        let outer = rect.width + p.marginLeft + p.marginRight
        let free = areaWidth - outer
        var offset: CGFloat
        if p.autoLeft || p.autoRight {
            // §11.2: auto margins absorb positive free space before alignment.
            let f = Swift.max(0, free)
            offset = p.autoLeft && p.autoRight ? f / 2 : (p.autoLeft ? f : 0)
        } else if p.safe && free < 0 {
            offset = 0
        } else {
            offset = free * p.fraction
        }
        run.borderX[i] = areaX + offset + p.marginLeft
    }

    // MARK: Rows

    /// §12 in the block axis, then the container's content height and the
    /// `align-content` distribution. Returns the content height.
    @inline(never)
    func gridSizeRows(_ grid: GridBuild, run: GridLayoutRun, style: ResolvedStyle, box: BoxModel,
                      definiteHeight: CGFloat?, crossOverride: CGFloat?) -> CGFloat {
        gridBaselineShims(grid, run: run, style: style)
        var tracks = gridAxisSizingTracks(grid, columns: false, base: definiteHeight)
        let items = grid.items.map { GridSizingItem(start: $0.placedRow, span: $0.rowSpan) }
        let context = grid.items.map { gridMinimumContext(tracks, start: $0.placedRow, span: $0.rowSpan,
                                                          gap: grid.rowGap) }
        // §12.8: an indefinite height stretches `auto` rows into a definite min-height.
        var stretchBasis: CGFloat?
        if definiteHeight == nil {
            var minH = resolveMinHeightAgainstCB(style: style)
            if style.boxSizing == .borderBox, minH > 0 {
                minH = Swift.max(0, minH - (box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom))
            }
            if minH > 0 { stretchBasis = minH }
        }
        let outer = run.outerHeight, shim = run.baselineShim
        let mT = run.marginTop, mB = run.marginBottom
        gridSizeTracks(&tracks, items: items, gap: grid.rowGap, available: definiteHeight,
                       constraint: .none, stretchAuto: style.alignContent == .stretch,
                       stretchBasis: stretchBasis) { i, kind in
            let h = outer[i] + shim[i]
            guard kind == .minimum else { return h }
            return self.gridRowMinimum(grid.items[i].node, outerHeight: h, margins: mT[i] + mB[i],
                                       autoMinimum: context[i].autoMin)
        }
        run.rows = tracks.map(\.base)
        var rowGap = grid.rowGap
        let n = run.rows.count
        let extent = run.rows.reduce(0, +) + rowGap * CGFloat(Swift.max(0, n - 1))
        // §12.1: the rows (or the height a stretching parent gave), then min/max-height.
        let height = gridContainerContentHeight(style: style, box: box, rowsExtent: crossOverride ?? extent)
        // §7.2.1 / Align 3 §8.3: with an indefinite height a percentage row was `auto` and a percentage row-gap 0 while
        // the rows sized the grid; for layout they resolve against the height that produced.
        if definiteHeight == nil {
            gridResolveIndefinitePercentRows(grid, style: style, height: height,
                                             rowHeights: &run.rows, rowGap: &rowGap)
        }
        // §11.1 / Box Align 3 §5: `align-content` (normal/stretch already
        // stretched the `auto` rows in §12.8; otherwise it is `start`).
        let used = run.rows.reduce(0, +) + rowGap * CGFloat(Swift.max(0, n - 1))
        let free = Swift.max(0, height - used)
        var lead: CGFloat = 0, extra: CGFloat = 0
        if free > 0.01, n > 0 {
            switch style.alignContent {
            case .center: lead = free / 2
            case .flexEnd, .end: lead = free
            case .spaceBetween: if n > 1 { extra = free / CGFloat(n - 1) }
            case .spaceAround: extra = free / CGFloat(n); lead = extra / 2
            case .spaceEvenly: extra = free / CGFloat(n + 1); lead = extra
            case .flexStart, .start, .stretch: break
            }
        }
        run.rowLead = lead
        run.rowStep = rowGap + extra
        return height
    }

    /// §6.6 in the block axis: the laid-out height is the content-based
    /// minimum unless `min-height` is set or the item is a scroll container.
    @inline(never)
    func gridRowMinimum(_ node: HNode, outerHeight: CGFloat, margins: CGFloat, autoMinimum: Bool) -> CGFloat {
        guard node.nodeType == .element, let boxed = styleMap[node.id] else {
            return autoMinimum ? outerHeight : 0
        }
        let st = boxed.style
        let edges = st.padding.top + st.padding.bottom
            + (st.border.topWidth ?? st.border.width) + (st.border.bottomWidth ?? st.border.width)
        if st.minHeight != nil || st.minHeightPercent != nil || st.minHeightCalcExpr != nil {
            let mh = resolveMinHeightAgainstCB(style: st)
            return (st.boxSizing == .borderBox ? Swift.max(mh, edges) : mh + edges) + margins
        }
        guard autoMinimum, !st.isScrollContainer else { return edges + margins }
        return outerHeight
    }

    /// §12.5 step 1 / Box Align 3 §9.3: items that share a first (last)
    /// baseline in a row are shimmed so their baselines line up; the shim
    /// counts in the row's size and is the item's offset from the row top
    /// (from the row bottom for `last baseline`).
    @inline(never)
    func gridBaselineShims(_ grid: GridBuild, run: GridLayoutRun, style: ResolvedStyle) {
        let count = grid.items.count
        run.baselineKind = [UInt8](repeating: 0, count: count)
        run.baselineShim = [CGFloat](repeating: 0, count: count)
        var baseline = [CGFloat](repeating: 0, count: count)
        var firstMax: [Int: CGFloat] = [:], lastMax: [Int: CGFloat] = [:]
        for i in 0..<count where grid.items[i].rowSpan == 1 {
            let node = grid.items[i].node
            guard node.nodeType == .element, let boxed = styleMap[node.id] else { continue }
            let st = boxed.style
            if st.marginAutoTop || st.marginAutoBottom { continue }
            let align = st.alignSelf.resolved(style.alignItems)
            let row = grid.items[i].placedRow
            if align == .baseline {
                // Measured from the margin-box top.
                let b = firstBaselineOffset(node, style: st)
                baseline[i] = b
                run.baselineKind[i] = 1
                firstMax[row] = Swift.max(firstMax[row] ?? 0, b)
            } else if align == .lastBaseline {
                let h = run.outerHeight[i]
                let lb = atomicBaselineOffset(node, style: st, size: CGSize(width: 0, height: h),
                                              availableWidth: run.availableWidth[i])
                // The distance from the baseline to the margin-box bottom.
                baseline[i] = h - lb
                run.baselineKind[i] = 2
                lastMax[row] = Swift.max(lastMax[row] ?? 0, h - lb)
            }
        }
        for i in 0..<count {
            let row = grid.items[i].placedRow
            switch run.baselineKind[i] {
            case 1: run.baselineShim[i] = Swift.max(0, (firstMax[row] ?? 0) - baseline[i])
            case 2: run.baselineShim[i] = Swift.max(0, (lastMax[row] ?? 0) - baseline[i])
            default: break
            }
        }
    }

    // MARK: Alignment in the areas

    /// Block-axis self-alignment and the final position of every item.
    @inline(never)
    func gridAlignItemsInAreas(_ grid: GridBuild, run: GridLayoutRun, style: ResolvedStyle,
                               contentOrigin: CGPoint, contentWidth: CGFloat, depth: Int) {
        for i in grid.items.indices {
            // Everything but the relayout is out of line (recursion path).
            if let r = gridAlignOneItem(grid, index: i, run: run, style: style,
                                        contentOrigin: contentOrigin, contentWidth: contentWidth) {
                gridRelayoutStretchedContainer(r.node, frame: r.frame, available: run.availableWidth[i],
                                               marginLeft: run.marginLeft[i], marginTop: run.marginTop[i],
                                               depth: depth)
            }
        }
    }

    struct GridStretchRelayout {
        var node: HNode
        var frame: CGRect
    }

    /// Moves one item to its final place in its area; returns the frame a
    /// stretched flex/grid container must be laid out again in.
    @inline(never)
    func gridAlignOneItem(_ grid: GridBuild, index i: Int, run: GridLayoutRun, style: ResolvedStyle,
                          contentOrigin: CGPoint, contentWidth: CGFloat) -> GridStretchRelayout? {
        let node = grid.items[i].node
        guard let rect = results[node.id] else { return nil }
        let (ay, ah) = run.rowArea(grid.items[i].placedRow, grid.items[i].rowSpan)
        // A percentage height / min / max resolves against the area here too: a
        // resolvable percentage is not `auto`, so the item is not stretched.
        let savedBase = percentHeightBase
        if !Self.gridAreaPercentLegacy { percentHeightBase = ah }
        let place = gridBlockPlacement(node, index: i, run: run, container: style,
                                       areaY: ay, areaHeight: ah, contentWidth: contentWidth)
        percentHeightBase = savedBase
        let target = CGPoint(x: contentOrigin.x + run.borderX[i] + place.offset.width,
                             y: contentOrigin.y + place.y + place.offset.height)
        let dx = target.x - rect.origin.x, dy = target.y - rect.origin.y
        if abs(dx) > 0.001 || abs(dy) > 0.001 { offsetSubtree(node, dx: dx, dy: dy) }
        let (ax, aw) = run.columnArea(grid.items[i].placedCol, grid.items[i].colSpan)
        gridRecordUsedMargins(node, index: i, run: run,
                              area: CGRect(x: contentOrigin.x + ax, y: contentOrigin.y + ay, width: aw, height: ah),
                              relative: place.offset)
        guard let h = place.stretchedHeight, var r = results[node.id], abs(r.height - h) > 0.01 else { return nil }
        if place.relayout {
            return GridStretchRelayout(node: node, frame: CGRect(x: r.minX, y: r.minY, width: r.width, height: h))
        }
        r.size.height = h
        results[node.id] = r
        return nil
    }

    struct GridBlockPlacement {
        var y: CGFloat = 0
        var stretchedHeight: CGFloat?
        var relayout = false
        /// The relative offset (Position 3 §3.1), applied on top.
        var offset: CGSize = .zero
    }

    @inline(never)
    func gridBlockPlacement(_ node: HNode, index i: Int, run: GridLayoutRun, container: ResolvedStyle,
                            areaY: CGFloat, areaHeight: CGFloat, contentWidth: CGFloat) -> GridBlockPlacement {
        var p = GridBlockPlacement()
        let mT = run.marginTop[i], mB = run.marginBottom[i]
        let outer = run.outerHeight[i]
        guard node.nodeType == .element, let boxed = styleMap[node.id] else {
            p.y = areaY
            return p
        }
        let st = boxed.style
        p.offset = relativeOffset(style: st, availableWidth: contentWidth, rtl: false)
        let free = areaHeight - outer
        if st.marginAutoTop || st.marginAutoBottom {
            // §11.2: auto margins absorb the free space; no stretch.
            let f = Swift.max(0, free)
            p.y = areaY + mT + (st.marginAutoTop && st.marginAutoBottom ? f / 2 : (st.marginAutoTop ? f : 0))
            return p
        }
        let own = st.alignSelf != .auto
        let safe = own ? st.alignSafety.contains(.alignSelf) : container.alignSafety.contains(.alignItems)
        let align = st.alignSelf.resolved(container.alignItems)
        switch run.baselineKind[i] {
        case 1:
            p.y = areaY + run.baselineShim[i] + mT
            return p
        case 2:
            p.y = areaY + areaHeight - outer - run.baselineShim[i] + mT
            return p
        default: break
        }
        let replaced = node.tagName.map { Self.replacedElements.contains($0) } ?? false
        let autoHeight = resolveHeightAgainstCB(style: st) == nil && st.heightSizing == nil
        switch align.unreversed {
        case .stretch where autoHeight && !replaced && st.aspectRatio == nil:
            // Box Align 3 §6.1: the margin box fills the area, within min/max-height.
            let edges = st.padding.top + st.padding.bottom
                + (st.border.topWidth ?? st.border.width) + (st.border.bottomWidth ?? st.border.width)
            var h = Swift.max(0, areaHeight - mT - mB)
            var minH = resolveMinHeightAgainstCB(style: st)
            var maxH = resolveMaxHeightAgainstCB(style: st)
            if st.boxSizing == .contentBox {
                if minH > 0 { minH += edges }
                if maxH < .greatestFiniteMagnitude { maxH += edges }
            }
            h = clampDimension(h, min: Swift.max(minH, 0), max: maxH)
            p.y = areaY + mT
            p.stretchedHeight = h
            p.relayout = st.display == .flex || st.display == .inlineFlex
                || st.display == .grid || st.display == .inlineGrid
        case .center:
            p.y = areaY + mT + (safe && free < 0 ? 0 : free / 2)
        case .flexEnd:
            p.y = areaY + mT + (safe && free < 0 ? 0 : free)
        default:
            p.y = areaY + mT
        }
        return p
    }

    /// The used margins of an item with an `auto` margin, for the computed
    /// style: WebKit reports the space each one absorbed (the distance from
    /// the margin edge of the area to the border box).
    @inline(never)
    func gridRecordUsedMargins(_ node: HNode, index i: Int, run: GridLayoutRun,
                               area: CGRect, relative: CGSize) {
        guard node.nodeType == .element, let boxed = styleMap[node.id], let rect = results[node.id] else { return }
        let st = boxed.style
        guard st.marginAutoLeft || st.marginAutoRight || st.marginAutoTop || st.marginAutoBottom else { return }
        let r = rect.offsetBy(dx: -relative.width, dy: -relative.height)
        var m = CSSEdgeInsets(top: run.marginTop[i], right: run.marginRight[i],
                              bottom: run.marginBottom[i], left: run.marginLeft[i])
        if st.marginAutoLeft { m.left = r.minX - area.minX }
        if st.marginAutoRight { m.right = area.maxX - r.maxX }
        if st.marginAutoTop { m.top = r.minY - area.minY }
        if st.marginAutoBottom { m.bottom = area.maxY - r.maxY }
        FlexItemUsedMargins.record(node.id, m)
    }

    /// A flex or grid container stretched in the block axis lays its content out again against the now definite height
    /// (Box Align 3 §6.1: a stretched size is definite).
    @inline(never)
    func gridRelayoutStretchedContainer(_ node: HNode, frame: CGRect, available: CGFloat,
                                        marginLeft: CGFloat, marginTop: CGFloat, depth: Int) {
        guard let contentHeight = gridStretchedContentHeight(node, frame: frame, available: available) else { return }
        let origin = CGPoint(x: frame.minX - marginLeft, y: frame.minY - marginTop)
        let savedBase = percentHeightBase
        let savedOverride = stretchedCrossOverride
        percentHeightBase = contentHeight
        stretchedCrossOverride = contentHeight
        let display = styleMap[node.id]?.style.display
        if display == .flex || display == .inlineFlex {
            gridRelayoutFlex(node, available: available, origin: origin, depth: depth + 1)
        } else {
            gridRelayoutGrid(node, available: available, origin: origin, depth: depth + 1)
        }
        stretchedCrossOverride = savedOverride
        percentHeightBase = savedBase
        results[node.id] = frame
    }

    @inline(never)
    func gridStretchedContentHeight(_ node: HNode, frame: CGRect, available: CGFloat) -> CGFloat? {
        guard let boxed = styleMap[node.id] else { return nil }
        let box = resolveBoxModel(style: boxed.style, availableWidth: available)
        return Swift.max(0, frame.height - box.borderTop - box.paddingTop - box.paddingBottom - box.borderBottom)
    }

    @inline(never)
    func gridRelayoutFlex(_ node: HNode, available: CGFloat, origin: CGPoint, depth: Int) {
        guard let boxed = styleMap[node.id] else { return }
        _ = layoutFlexContainer(node, style: boxed.style, availableWidth: available,
                                parentContentOrigin: origin, depth: depth)
    }

    @inline(never)
    func gridRelayoutGrid(_ node: HNode, available: CGFloat, origin: CGPoint, depth: Int) {
        guard let boxed = styleMap[node.id] else { return }
        _ = layoutGridContainer(node, style: boxed.style, availableWidth: available,
                                parentContentOrigin: origin, depth: depth)
    }

    /// A grid laid out again at a new origin (`relayoutChildrenWithNewOrigin`, e.g. a flex item grid): it places its
    /// own items.
    @inline(never)
    func gridRelayoutAtNewOrigin(_ node: HNode, frame: CGRect, depth: Int) {
        guard let boxed = styleMap[node.id] else { return }
        let m = boxed.style.margin
        let ml = boxed.style.marginAutoLeft ? 0 : m.left, mr = boxed.style.marginAutoRight ? 0 : m.right
        let mt = boxed.style.marginAutoTop ? 0 : m.top
        _ = layoutGridContainer(node, style: boxed.style, availableWidth: frame.width + ml + mr,
                                parentContentOrigin: CGPoint(x: frame.minX - ml, y: frame.minY - mt),
                                depth: depth)
        results[node.id] = frame
    }

    // MARK: The container's content height at a given width (measurement)

    /// The content height a grid container of content width `contentWidth` gets from its rows (Grid 2 §12 with the real
    /// items, §6.1: white space between items is not an item) — `measureIntrinsicSize`'s grid answer, which a column
    /// flexbox reads as a grid item's content height (Flexbox §9.2.3 E). It used to be a legacy approximation that took
    /// every child node, white space included, for an item and split the width evenly over `min-content` tracks. Items
    /// are measured, not laid out; nothing is written to `results`.
    @inline(never)
    func gridIntrinsicContentHeight(_ node: HNode, style: ResolvedStyle, contentWidth: CGFloat,
                                    depth: Int) -> CGFloat {
        let box = resolveBoxModel(style: style, availableWidth: contentWidth)
        var ignored: [(HNode, ResolvedStyle, CGPoint)] = []
        let grid = buildGrid(node, style: style, box: box, contentWidth: contentWidth, definiteHeight: nil,
                             columnGap: style.usedColumnGap(percentBase: contentWidth),
                             rowGap: style.usedRowGap(percentBase: nil),
                             staticPosition: .zero, absoluteChildren: &ignored)
        let run = GridLayoutRun()
        gridSizeColumns(grid, run: run, style: style, contentWidth: contentWidth, depth: depth)
        var tracks = gridAxisSizingTracks(grid, columns: false, base: nil)
        guard !tracks.isEmpty, !run.columns.isEmpty else { return 0 }
        let items = grid.items
        let heights: [CGFloat] = items.map { item in
            let area = run.columnArea(item.placedCol, item.colSpan).1
            return measureIntrinsicSize(item.node, style: item.style, availableWidth: area, depth: depth + 1).height
        }
        gridSizeTracks(&tracks, items: items.map { GridSizingItem(start: $0.placedRow, span: $0.rowSpan) },
                       gap: grid.rowGap, available: nil, constraint: .none, stretchAuto: false,
                       stretchBasis: nil) { i, _ in heights[i] }
        return tracks.reduce(0) { $0 + $1.base } + grid.rowGap * CGFloat(Swift.max(0, tracks.count - 1))
    }

    // MARK: The container's intrinsic widths (§5.2, Sizing 3 §5)

    /// The grid container's min-content (`maxContent == false`) or
    /// max-content content-box width: its column tracks sized under that
    /// constraint, plus the gaps.
    @inline(never)
    func gridIntrinsicContentWidth(_ node: HNode, style: ResolvedStyle, depth: Int, maxContent: Bool) -> CGFloat {
        let box = resolveBoxModel(style: style, availableWidth: 0)
        var ignored: [(HNode, ResolvedStyle, CGPoint)] = []
        let grid = buildGrid(node, style: style, box: box, contentWidth: 0, definiteHeight: nil,
                             columnGap: style.usedColumnGap(percentBase: nil), rowGap: 0,
                             staticPosition: .zero, absoluteChildren: &ignored)
        var tracks = gridAxisSizingTracks(grid, columns: true, base: nil)
        guard !tracks.isEmpty else { return 0 }
        let sizing = grid.sizingItems
        let items = sizing.map { GridSizingItem(start: $0.placedCol, span: $0.colSpan) }
        let context = sizing.map { gridMinimumContext(tracks, start: $0.placedCol, span: $0.colSpan,
                                                      gap: grid.columnGap) }
        gridSizeTracks(&tracks, items: items, gap: grid.columnGap, available: nil,
                       constraint: maxContent ? .maxContent : .minContent,
                       stretchAuto: false, stretchBasis: nil) { i, kind in
            self.gridColumnContribution(sizing[i].node, kind: kind, autoMinimum: context[i].autoMin,
                                        areaFixedMax: context[i].fixedMax, depth: depth)
        }
        return tracks.reduce(0) { $0 + $1.base } + grid.columnGap * CGFloat(tracks.count - 1)
    }
}
