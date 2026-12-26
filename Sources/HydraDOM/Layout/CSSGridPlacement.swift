import Foundation
import CoreGraphics

// MARK: - CSS Grid: explicit/implicit grid, line names, placement
//
// Grid 2 §7.1 (the explicit grid, incl. the rows/columns `grid-template-areas` adds), §7.2.2 line names and the
// implicit `-start`/`-end` names of areas (§7.3.2), §7.2.3.2 the auto-repeat count, §7.5/§7.6 implicit tracks (both
// sides, `grid-auto-*` cycling), §8.3 line resolution incl. named lines / spans / missing names, §8.3.1 conflict
// handling and §8.5 the auto-placement algorithm.
//
// Everything here runs out of line from `layoutGridContainer`, which is on the
// layout recursion path (Debug stack frames).

extension CSSLayoutEngine {

    /// One axis of a grid (§7.1): explicit tracks and lines, plus the implicit
    /// tracks placement adds before / after them (§7.5).
    struct GridAxisPlan {
        var explicitTracks: [CSSGridTrackSize] = []
        /// Names of the explicit lines: `explicitTracks.count + 1` entries,
        /// explicit line 1 = index 0, area-implied `-start`/`-end` names included.
        var names: [[String]] = [[]]
        /// `grid-auto-rows` / `-columns` (never empty).
        var autoTracks: [CSSGridTrackSize] = [.auto]
        /// Explicit track indices of an `auto-fit` repeat (§7.2.3.3).
        var autoFitRange: Range<Int>?
        /// Implicit tracks before explicit line 1 / after the last explicit line.
        var before = 0
        var after = 0
        /// A subgridded axis (§9): the parent's track sizes (nil = not known
        /// yet, e.g. an `auto` parent row); no implicit tracks.
        var subgridSizes: [CGFloat?]?
        /// No `grid-template-*` / areas and default `grid-auto-*` in this axis.
        var isDefaultImplicit = false
        /// The explicit lines' names as the template wrote them (auto repeat expanded, before any `auto-fit` collapse;
        /// no area-implied `-start`/`-end` names): what the resolved `grid-template-*` lists.
        var authoredNames: [[String]] = [[]]
        /// Explicit track indices (before the collapse) an `auto-fit` repeat
        /// collapsed (§7.2.3.3): serialised as `0px`.
        var collapsedExplicit: [Int] = []

        var explicitCount: Int { explicitTracks.count }
        var count: Int { before + explicitTracks.count + after }

        /// Sizing function of final track `i`: explicit, or `grid-auto-*` cycling
        /// forward after the explicit grid and backward before it (§7.6).
        func track(_ i: Int) -> CSSGridTrackSize {
            let k = i - before
            if k >= 0 && k < explicitTracks.count { return explicitTracks[k] }
            let n = autoTracks.count
            if k >= explicitTracks.count { return autoTracks[(k - explicitTracks.count) % n] }
            let d = -k
            return autoTracks[(n - d % n) % n]
        }

        /// Names of final line `i` (implicit lines carry none).
        func lineNames(_ i: Int) -> [String] {
            let k = i - before
            return k >= 0 && k < names.count ? names[k] : []
        }
    }

    // MARK: Explicit grid

    /// The explicit grid in one axis (§7.1): the template (auto repeat expanded
    /// for `available` / `maxSize` / `minSize`, §7.2.3.2), widened to the
    /// `grid-template-areas` count, with the areas' implicit line names.
    @inline(never)
    func gridAxisPlan(_ style: ResolvedStyle, columns: Bool, available: CGFloat?,
                      minSize: CGFloat, maxSize: CGFloat?, gap: CGFloat) -> GridAxisPlan {
        let f = style.gridFields
        var plan = GridAxisPlan()
        if let auto = columns ? f.autoColumns : f.autoRows, !auto.isEmpty { plan.autoTracks = auto }
        let template = columns ? f.columns : f.rows
        if let template, !template.isSubgrid {
            let count = gridAutoRepeatCount(template, available: available, minSize: minSize,
                                            maxSize: maxSize, gap: gap)
            let e = template.expanded(repeatCount: count)
            plan.explicitTracks = e.tracks
            plan.names = e.names
            plan.authoredNames = e.names
            if template.autoRepeat == .autoFit { plan.autoFitRange = e.repeatRange }
        } else if template == nil {
            // A style that never went through the grid grammar (legacy fields only).
            let legacy = columns ? style.gridTemplateColumns : style.gridTemplateRows
            plan.explicitTracks = legacy.map(Self.gridTrackSize(fromLegacy:))
            plan.names = Array(repeating: [], count: legacy.count + 1)
        }
        // §7.3: the areas widen the explicit grid; the extra tracks are sized by grid-auto-*.
        let areas = style.gridTemplateAreas
        let areaCount = columns ? (areas.first?.count ?? 0) : areas.count
        var extra = 0
        while plan.explicitTracks.count < areaCount {
            plan.explicitTracks.append(plan.autoTracks[extra % plan.autoTracks.count])
            plan.names.append([])
            extra += 1
        }
        while plan.authoredNames.count < plan.explicitTracks.count + 1 { plan.authoredNames.append([]) }
        // §7.3.2 implicitly-assigned line names.
        if !areas.isEmpty {
            for (name, r) in gridAreaRects(areas) {
                let (s, e) = columns ? (r.col, r.col + r.colSpan) : (r.row, r.row + r.rowSpan)
                if !plan.names[s].contains(name + "-start") { plan.names[s].append(name + "-start") }
                if !plan.names[e].contains(name + "-end") { plan.names[e].append(name + "-end") }
            }
        }
        plan.isDefaultImplicit = plan.explicitTracks.isEmpty
            && (columns ? f.autoColumns : f.autoRows) == nil
            && (columns ? style.gridAutoColumns : style.gridAutoRows).isEmpty
        if !plan.isDefaultImplicit, (columns ? f.autoColumns : f.autoRows) == nil {
            let legacy = columns ? style.gridAutoColumns : style.gridAutoRows
            if !legacy.isEmpty { plan.autoTracks = legacy.map(Self.gridTrackSize(fromLegacy:)) }
        }
        return plan
    }

    static func gridTrackSize(fromLegacy t: CSSGridTrack) -> CSSGridTrackSize {
        switch t {
        case .fixed(let px): return .fixed(px)
        case .fractional(let f): return CSSGridTrackSize(min: .auto, max: .flex(f))
        case .auto: return .auto
        case .contentSized: return CSSGridTrackSize(min: .maxContent, max: .maxContent)
        case .minmax(let lo, let hi):
            let maxB: CSSGridBreadth
            switch hi {
            case .fixed(let px): maxB = .length(px)
            case .fractional(let f): maxB = .flex(f)
            case .auto: maxB = .auto
            }
            return CSSGridTrackSize(min: .length(lo), max: maxB, isMinmax: true)
        }
    }

    /// §7.2.3.2: with a definite size (or max size) the largest repetition count
    /// that does not overflow the content box (each track at its max sizing
    /// function when definite, else its min); with only a definite min size the
    /// smallest count that reaches it; otherwise one repetition.
    func gridAutoRepeatCount(_ t: CSSGridTemplate, available: CGFloat?, minSize: CGFloat,
                             maxSize: CGFloat?, gap: CGFloat) -> Int {
        guard t.autoRepeat != .none, !t.repeatTracks.isEmpty else { return 1 }
        let basis = available ?? maxSize
        func size(_ ts: CSSGridTrackSize) -> CGFloat {
            if ts.max.isFixed, let v = ts.max.px(base: basis) {
                // A max below the min is floored at the min (§11.4).
                return Swift.max(v, ts.min.px(base: basis) ?? 0)
            }
            return ts.min.px(base: basis) ?? 0
        }
        let other = t.tracks.reduce(CGFloat(0)) { $0 + size($1) }
        let rep = t.repeatTracks.reduce(CGFloat(0)) { $0 + size($1) }
        let per = rep + gap * CGFloat(t.repeatTracks.count)
        guard per > 0.001 else { return 1 }
        // total(n) = other + n·rep + gap·(fixed + n·L − 1)
        let fixedPart = other + gap * CGFloat(t.tracks.count - 1)
        let cap = Swift.max(1, 1000 / t.repeatTracks.count)
        if let limit = basis {
            let n = Int(floor((limit - fixedPart) / per + 1e-6))
            return Swift.min(cap, Swift.max(1, n))
        }
        if minSize > 0 {
            let n = Int(ceil((minSize - fixedPart) / per - 1e-6))
            return Swift.min(cap, Swift.max(1, n))
        }
        return 1
    }

    // MARK: Line resolution (§8.3)

    /// A definite `<grid-line>` as a line index relative to explicit line 1
    /// (0-based; negative = implicit lines before the explicit grid); nil for
    /// `auto` and spans.
    func gridLineIndex(_ line: CSSGridLine, isStart: Bool, plan: GridAxisPlan) -> Int? {
        let e = plan.explicitCount
        switch line {
        case .auto, .span: return nil
        case .line(let n, nil): return n > 0 ? n - 1 : e + 1 + n
        case .line(let n, let name?): return gridNamedLine(name, nth: n, plan: plan)
        case .name(let id):
            // `<name>-start` / `<name>-end` first (an area's edges), else the first `<name>` line.
            let suffixed = id + (isStart ? "-start" : "-end")
            if let i = plan.names.firstIndex(where: { $0.contains(suffixed) }) { return i }
            return gridNamedLine(id, nth: 1, plan: plan)
        }
    }

    /// The `nth` line named `name` (negative: from the end). Missing lines are
    /// implicit lines past the explicit grid, all of which carry every name.
    func gridNamedLine(_ name: String, nth: Int, plan: GridAxisPlan) -> Int {
        var count = 0
        if nth > 0 {
            for i in plan.names.indices where plan.names[i].contains(name) {
                count += 1
                if count == nth { return i }
            }
            return plan.explicitCount + (nth - count)
        }
        for i in plan.names.indices.reversed() where plan.names[i].contains(name) {
            count += 1
            if count == -nth { return i }
        }
        return -((-nth) - count)
    }

    /// `span n <name>` from `line`: the nth line named `name` in that direction;
    /// implicit lines on that side of the explicit grid all carry the name.
    func gridSpanSearch(from line: Int, forward: Bool, name: String, n: Int, plan: GridAxisPlan) -> Int {
        let e = plan.explicitCount
        var count = 0
        if forward {
            var i = Swift.max(line + 1, 0)
            while i <= e {
                if plan.names[i].contains(name) {
                    count += 1
                    if count == n { return i }
                }
                i += 1
            }
            return Swift.max(line, e) + (n - count)
        }
        var i = Swift.min(line - 1, e)
        while i >= 0 {
            if plan.names[i].contains(name) {
                count += 1
                if count == n { return i }
            }
            i -= 1
        }
        return Swift.min(line, 0) - (n - count)
    }

    /// One axis of an item's placement (§8.3 + §8.3.1): a definite start line
    /// (relative to explicit line 1) and span, or `start == nil` for auto with a span.
    func gridResolveAxis(start s: CSSGridLine, end e: CSSGridLine, plan: GridAxisPlan) -> (start: Int?, span: Int) {
        let limit = 1000
        func clampLine(_ v: Int) -> Int { Swift.min(limit, Swift.max(-limit, v)) }
        let a = gridLineIndex(s, isStart: true, plan: plan).map(clampLine)
        let b = gridLineIndex(e, isStart: false, plan: plan).map(clampLine)
        switch (a, b) {
        case let (a?, b?):
            // Start after end: swap; start == end: the end line is dropped.
            if a == b { return (a, 1) }
            return (Swift.min(a, b), abs(b - a))
        case let (a?, nil):
            if case .span(let n, let name) = e {
                guard let name else { return (a, Swift.min(n, limit)) }
                let end = clampLine(gridSpanSearch(from: a, forward: true, name: name, n: n, plan: plan))
                return (a, Swift.max(1, end - a))
            }
            return (a, 1)
        case let (nil, b?):
            if case .span(let n, let name) = s {
                guard let name else { return (b - Swift.min(n, limit), Swift.min(n, limit)) }
                let start = clampLine(gridSpanSearch(from: b, forward: false, name: name, n: n, plan: plan))
                return (start, Swift.max(1, b - start))
            }
            return (b - 1, 1)
        case (nil, nil):
            // Two spans: the end one is dropped. An auto position with a named
            // span spans one track.
            if case .span(let n, let name) = s { return (nil, name == nil ? Swift.min(n, limit) : 1) }
            if case .span(let n, let name) = e { return (nil, name == nil ? Swift.min(n, limit) : 1) }
            return (nil, 1)
        }
    }

    // MARK: Auto-placement (§8.5)

    private struct GridCell: Hashable { let g: Int; let f: Int }

    /// The grid item placement algorithm. On entry each item's
    /// `colStart`/`rowStart` is a definite line relative to explicit line 1 or
    /// nil; on exit `placedCol`/`placedRow` are final track indices and the
    /// plans know their implicit tracks. `F` is the axis auto-placement walks
    /// along (columns for `row` flow), `G` the one that grows.
    @inline(never)
    func gridAutoPlace(_ items: inout [GridItemBox], columns: inout GridAxisPlan,
                       rows: inout GridAxisPlan, flow: CSSGridAutoFlow) {
        let columnFlow = flow == .column || flow == .columnDense
        let dense = flow == .rowDense || flow == .columnDense
        let n = items.count
        var fS = [Int?](repeating: nil, count: n), fN = [Int](repeating: 1, count: n)
        var gS = [Int?](repeating: nil, count: n), gN = [Int](repeating: 1, count: n)
        var fPlan = columnFlow ? rows : columns
        var gPlan = columnFlow ? columns : rows
        for i in 0..<n {
            let it = items[i]
            if columnFlow {
                fS[i] = it.rowStart; fN[i] = it.rowSpan; gS[i] = it.colStart; gN[i] = it.colSpan
            } else {
                fS[i] = it.colStart; fN[i] = it.colSpan; gS[i] = it.rowStart; gN[i] = it.rowSpan
            }
        }
        // §9: a subgridded axis has exactly its span of tracks; placements are clamped into it.
        func clampSubgrid(_ s: inout [Int?], _ span: inout [Int], _ plan: GridAxisPlan) {
            guard plan.subgridSizes != nil else { return }
            let e = Swift.max(1, plan.explicitCount)
            for i in 0..<n {
                span[i] = Swift.min(span[i], e)
                if let v = s[i] {
                    let c = Swift.min(Swift.max(0, v), e - 1)
                    s[i] = c
                    span[i] = Swift.max(1, Swift.min(span[i], e - c))
                }
            }
        }
        clampSubgrid(&fS, &fN, fPlan)
        clampSubgrid(&gS, &gN, gPlan)

        // Step 0: the F extent — explicit tracks, definite F placements, and the
        // widest auto-positioned F span.
        var fMin = 0, fMax = fPlan.explicitCount
        var gMin = 0, gMax = gPlan.explicitCount
        for i in 0..<n {
            if let s = fS[i] { fMin = Swift.min(fMin, s); fMax = Swift.max(fMax, s + fN[i]) }
            if let s = gS[i] { gMin = Swift.min(gMin, s); gMax = Swift.max(gMax, s + gN[i]) }
        }
        for i in 0..<n where fS[i] == nil && fN[i] > fMax - fMin { fMax = fMin + fN[i] }
        let fOff = -fMin, gOff = -gMin
        var fCount = fMax - fMin
        let fixedF = fPlan.subgridSizes != nil

        var occupied = Set<GridCell>()
        func fits(_ g: Int, _ f: Int, _ gn: Int, _ fn: Int) -> Bool {
            for a in g..<(g + gn) { for b in f..<(f + fn) where occupied.contains(GridCell(g: a, f: b)) { return false } }
            return true
        }
        func occupy(_ g: Int, _ f: Int, _ gn: Int, _ fn: Int) {
            for a in g..<(g + gn) { for b in f..<(f + fn) { occupied.insert(GridCell(g: a, f: b)) } }
        }
        var pf = [Int](repeating: 0, count: n), pg = [Int](repeating: 0, count: n)

        // Step 1: items with a definite position in both axes.
        for i in 0..<n {
            guard let f = fS[i], let g = gS[i] else { continue }
            pf[i] = f + fOff; pg[i] = g + gOff
            occupy(pg[i], pf[i], gN[i], fN[i])
        }
        // Step 2: items locked to a G track (definite G, auto F), in order-modified
        // document order; sparse never goes back before an item this step placed in that track.
        var laneCursor: [Int: Int] = [:]
        for i in 0..<n where gS[i] != nil && fS[i] == nil {
            let g = gS[i]! + gOff
            var f = dense ? 0 : (laneCursor[g] ?? 0)
            while !fits(g, f, gN[i], fN[i]) {
                f += 1
                if fixedF && f + fN[i] > fCount { f = Swift.max(0, fCount - fN[i]); break }
            }
            pf[i] = f; pg[i] = g
            fCount = Swift.max(fCount, f + fN[i])
            laneCursor[g] = f + fN[i]
            occupy(g, f, gN[i], fN[i])
        }
        // Steps 3-4: everything else, with the auto-placement cursor.
        var cg = 0, cf = 0
        for i in 0..<n where gS[i] == nil {
            if let fs = fS[i] {
                let f = fs + fOff
                if dense { cg = 0 } else if f < cf { cg += 1 }
                cf = f
                while !fits(cg, f, gN[i], fN[i]) { cg += 1 }
            } else {
                if dense { cg = 0; cf = 0 }
                var placed = false
                while !placed {
                    while cf + fN[i] <= fCount {
                        if fits(cg, cf, gN[i], fN[i]) { placed = true; break }
                        cf += 1
                    }
                    if !placed { cg += 1; cf = 0 }
                }
            }
            pf[i] = cf; pg[i] = cg
            occupy(cg, cf, gN[i], fN[i])
        }

        var gCount = gMax - gMin
        for i in 0..<n { gCount = Swift.max(gCount, pg[i] + gN[i]) }
        fPlan.before = fOff
        fPlan.after = Swift.max(0, fCount - fOff - fPlan.explicitCount)
        gPlan.before = gOff
        gPlan.after = Swift.max(0, gCount - gOff - gPlan.explicitCount)
        if gPlan.subgridSizes != nil {
            // A subgridded growing axis cannot grow: fold overflow back in.
            let e = Swift.max(1, gPlan.explicitCount)
            for i in 0..<n {
                pg[i] = Swift.min(pg[i] - gPlan.before, e - 1)
                gN[i] = Swift.max(1, Swift.min(gN[i], e - pg[i]))
            }
            gPlan.before = 0; gPlan.after = 0
        }
        if fPlan.subgridSizes != nil { fPlan.before = 0; fPlan.after = 0 }

        for i in 0..<n {
            if columnFlow {
                items[i].placedRow = pf[i]; items[i].rowSpan = fN[i]
                items[i].placedCol = pg[i]; items[i].colSpan = gN[i]
            } else {
                items[i].placedCol = pf[i]; items[i].colSpan = fN[i]
                items[i].placedRow = pg[i]; items[i].rowSpan = gN[i]
            }
        }
        if columnFlow { rows = fPlan; columns = gPlan } else { columns = fPlan; rows = gPlan }
    }
}

// MARK: - The grid of one container

extension CSSLayoutEngine {

    /// A container's grid, ready for track sizing. A class so
    /// `layoutGridContainer`'s frame holds one pointer.
    nonisolated final class GridBuild {
        var items: [GridItemBox] = []
        /// What the column sizing measures: the items, plus the items of
        /// column subgrids at their parent columns (§9).
        var sizingItems: [GridItemBox] = []
        var columns = GridAxisPlan()
        var rows = GridAxisPlan()
        /// Final track lists (explicit + implicit), percentages resolved where
        /// the container size is definite.
        var columnTracks: [CSSGridTrack] = []
        var rowTracks: [CSSGridTrack] = []
        /// The used gaps: the container's own, or a subgrid's parent's when
        /// the subgrid's is `normal` (§9).
        var columnGap: CGFloat = 0
        var rowGap: CGFloat = 0
    }

    /// §7-§8: the explicit grid of both axes, every in-flow item's placement
    /// and the implicit tracks that placement adds.
    @inline(never)
    func buildGrid(_ node: HNode, style: ResolvedStyle, box: BoxModel, contentWidth: CGFloat,
                   definiteHeight: CGFloat?, columnGap: CGFloat, rowGap: CGFloat,
                   staticPosition: CGPoint,
                   absoluteChildren: inout [(HNode, ResolvedStyle, CGPoint)]) -> GridBuild {
        let g = GridBuild()
        g.columnGap = columnGap
        g.rowGap = rowGap
        // The row axis' auto-repeat count reads min-/max-height (§7.2.3.2).
        let verticalEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        var minH = resolveMinHeightAgainstCB(style: style)
        var maxH = resolveMaxHeightAgainstCB(style: style)
        if style.boxSizing == .borderBox {
            if minH > 0 { minH = Swift.max(0, minH - verticalEdge) }
            if maxH < CGFloat.greatestFiniteMagnitude { maxH = Swift.max(0, maxH - verticalEdge) }
        }
        // §9: a subgridded axis takes its parent's tracks, line names and (when
        // its own gap is `normal`) gap.
        let context = style.isColumnSubgrid || style.isRowSubgrid ? gridSubgridContexts[node.id] : nil
        let f = style.gridFields
        if style.isColumnSubgrid, let c = context?.columns {
            g.columns = gridSubgridPlan(c, own: f.columns)
            if style.columnGap == nil, style.columnGapPercent == nil, style.gap == 0 { g.columnGap = c.parentGap }
        } else {
            g.columns = gridAxisPlan(style, columns: true, available: contentWidth,
                                     minSize: 0, maxSize: nil, gap: columnGap)
        }
        if style.isRowSubgrid, let r = context?.rows {
            g.rows = gridSubgridPlan(r, own: f.rows)
            if style.rowGap == nil, style.rowGapPercent == nil, style.gap == 0 { g.rowGap = r.parentGap }
        } else {
            g.rows = gridAxisPlan(style, columns: false, available: definiteHeight, minSize: minH,
                                  maxSize: maxH < CGFloat.greatestFiniteMagnitude ? maxH : nil, gap: rowGap)
        }
        var items = collectGridItems(node, style: style, columns: g.columns, rows: g.rows,
                                     staticPosition: staticPosition, absoluteChildren: &absoluteChildren)
        gridAutoPlace(&items, columns: &g.columns, rows: &g.rows, flow: style.gridAutoFlow)
        gridCollapseAutoFit(&items, plan: &g.columns, columns: true)
        gridCollapseAutoFit(&items, plan: &g.rows, columns: false)
        g.items = items
        g.sizingItems = gridSizingItems(items, parentColumns: g.columns)
        let columns = g.columns, rows = g.rows
        if let sizes = columns.subgridSizes, let c = context?.columns {
            g.columnTracks = gridSubgridTracks(sizes, parentGap: c.parentGap, ownGap: g.columnGap)
        } else {
            g.columnTracks = (0..<columns.count).map { columns.track($0).legacyTrack(base: contentWidth) }
            // The lone implicit `auto` column of a template-less grid keeps the
            // sizing code's fast path (it fills the width under `normal` either way).
            if columns.isDefaultImplicit, columns.count == 1 { g.columnTracks = [] }
        }
        if let sizes = rows.subgridSizes, let r = context?.rows {
            g.rowTracks = gridSubgridTracks(sizes, parentGap: r.parentGap, ownGap: g.rowGap)
        } else {
            g.rowTracks = (0..<rows.count).map { rows.track($0).legacyTrack(base: definiteHeight) }
        }
        return g
    }

    /// §7.2.3.3 `auto-fit`: the repeated tracks no in-flow item occupies
    /// collapse (with their gutters) — they are taken out of the grid.
    func gridCollapseAutoFit(_ items: inout [GridItemBox], plan: inout GridAxisPlan, columns: Bool) {
        guard let range = plan.autoFitRange, !range.isEmpty else { return }
        var used = Set<Int>()
        for it in items {
            let (s, n) = columns ? (it.placedCol, it.colSpan) : (it.placedRow, it.rowSpan)
            for t in s..<(s + n) { used.insert(t) }
        }
        let collapsed = range.map { $0 + plan.before }.filter { !used.contains($0) }
        plan.autoFitRange = nil
        guard !collapsed.isEmpty else { return }
        plan.collapsedExplicit = collapsed.map { $0 - plan.before }
        for f in collapsed.reversed() {
            let k = f - plan.before
            plan.explicitTracks.remove(at: k)
            plan.names[k] += plan.names[k + 1].filter { !plan.names[k].contains($0) }
            plan.names.remove(at: k + 1)
        }
        for i in items.indices {
            let s = columns ? items[i].placedCol : items[i].placedRow
            let shift = collapsed.filter { $0 < s }.count
            if columns { items[i].placedCol -= shift } else { items[i].placedRow -= shift }
        }
    }
}

// MARK: - Subgrid (§9)

extension CSSLayoutEngine {

    /// One subgridded axis as the parent hands it down.
    struct GridSubgridAxis {
        /// The parent's sizes of the spanned tracks (nil = not definite yet).
        var sizes: [CGFloat?]
        var parentGap: CGFloat
        /// The parent's names of the spanned lines (`sizes.count + 1`).
        var names: [[String]]
    }

    struct GridSubgridContext {
        var columns: GridSubgridAxis?
        var rows: GridSubgridAxis?
    }

    /// The subgrid's axis: the parent's tracks, the parent's line names plus
    /// its own `subgrid [a] [b]` names, and no implicit tracks.
    func gridSubgridPlan(_ c: GridSubgridAxis, own: CSSGridTemplate?) -> GridAxisPlan {
        var p = GridAxisPlan()
        p.explicitTracks = c.sizes.map { $0.map { CSSGridTrackSize.fixed($0) } ?? .auto }
        p.names = c.names
        while p.names.count < c.sizes.count + 1 { p.names.append([]) }
        if let own {
            for (i, n) in own.subgridNames.enumerated() where i < p.names.count {
                for name in n where !p.names[i].contains(name) { p.names[i].append(name) }
            }
        }
        p.subgridSizes = c.sizes
        return p
    }

    /// The subgrid's used tracks: the parent's, with half of any difference between the parent's gap and its own added
    /// on each inner side, so its lines stay in the middle of the parent's gutters.
    func gridSubgridTracks(_ sizes: [CGFloat?], parentGap: CGFloat, ownGap: CGFloat) -> [CSSGridTrack] {
        let half = (parentGap - ownGap) / 2
        let n = sizes.count
        return sizes.enumerated().map { i, s -> CSSGridTrack in
            guard let s else { return .auto }
            var v = s
            if i > 0 { v += half }
            if i < n - 1 { v += half }
            return .fixed(Swift.max(0, v))
        }
    }

    /// The items the parent's column sizing measures: a column subgrid is
    /// replaced by its own items at the parent columns they occupy (§9: the
    /// subgrid's items contribute to the parent's intrinsic tracks).
    @inline(never)
    func gridSizingItems(_ items: [GridItemBox], parentColumns: GridAxisPlan) -> [GridItemBox] {
        guard items.contains(where: { ($0.style.display == .grid || $0.style.display == .inlineGrid)
                                       && $0.style.isColumnSubgrid }) else { return items }
        var out: [GridItemBox] = []
        for item in items {
            let st = item.style
            guard st.display == .grid || st.display == .inlineGrid, st.isColumnSubgrid else {
                out.append(item)
                continue
            }
            let names = (item.placedCol...(item.placedCol + item.colSpan)).map { parentColumns.lineNames($0) }
            var cols = gridSubgridPlan(GridSubgridAxis(sizes: Array(repeating: nil, count: item.colSpan),
                                                       parentGap: 0, names: names),
                                       own: st.gridFields.columns)
            var rows = st.isRowSubgrid
                ? gridSubgridPlan(GridSubgridAxis(sizes: Array(repeating: nil, count: item.rowSpan),
                                                  parentGap: 0, names: []), own: st.gridFields.rows)
                : gridAxisPlan(st, columns: false, available: nil, minSize: 0, maxSize: nil, gap: 0)
            var ignored: [(HNode, ResolvedStyle, CGPoint)] = []
            var sub = collectGridItems(item.node, style: st, columns: cols, rows: rows,
                                       staticPosition: .zero, absoluteChildren: &ignored)
            gridAutoPlace(&sub, columns: &cols, rows: &rows, flow: st.gridAutoFlow)
            for var s in sub {
                s.placedCol += item.placedCol
                out.append(s)
            }
        }
        return out
    }

    /// Hands each subgrid item its parent tracks before it is laid out.
    @inline(never)
    func gridPrepareSubgrids(_ grid: GridBuild, columns: [CGFloat], columnGap: CGFloat,
                             rowSizes: [CGFloat?], rowGap: CGFloat) {
        for item in grid.items {
            let st = item.style
            guard st.display == .grid || st.display == .inlineGrid,
                  st.isColumnSubgrid || st.isRowSubgrid else { continue }
            var ctx = GridSubgridContext()
            if st.isColumnSubgrid, item.placedCol + item.colSpan <= columns.count {
                ctx.columns = GridSubgridAxis(
                    sizes: columns[item.placedCol..<(item.placedCol + item.colSpan)].map { Optional($0) },
                    parentGap: columnGap,
                    names: (item.placedCol...(item.placedCol + item.colSpan)).map { grid.columns.lineNames($0) })
            }
            if st.isRowSubgrid, item.placedRow + item.rowSpan <= rowSizes.count {
                ctx.rows = GridSubgridAxis(
                    sizes: Array(rowSizes[item.placedRow..<(item.placedRow + item.rowSpan)]),
                    parentGap: rowGap,
                    names: (item.placedRow...(item.placedRow + item.rowSpan)).map { grid.rows.lineNames($0) })
            }
            gridSubgridContexts[item.node.id] = ctx
        }
    }
}

// MARK: - Absolutely positioned children (§10)

extension CSSLayoutEngine {

    /// Grid 2 §10.1: a line of an abspos child's placement, as a final line
    /// index — `nil` is `auto` (the padding edge), and so is a line outside the
    /// grid (abspos boxes never create implicit tracks).
    func gridAbsoluteLines(start: CSSGridLine, end: CSSGridLine, plan: GridAxisPlan) -> (Int?, Int?) {
        var a = gridLineIndex(start, isStart: true, plan: plan)
        var b = gridLineIndex(end, isStart: false, plan: plan)
        if let x = a, let y = b {
            if x == y { b = x + 1 } else if x > y { a = y; b = x }
        } else if let x = a, case .span(let n, let name) = end {
            b = name.map { gridSpanSearch(from: x, forward: true, name: $0, n: n, plan: plan) } ?? x + n
        } else if let y = b, case .span(let n, let name) = start {
            a = name.map { gridSpanSearch(from: y, forward: false, name: $0, n: n, plan: plan) } ?? y - n
        }
        func final(_ v: Int?) -> Int? {
            guard let v else { return nil }
            let f = v + plan.before
            return f >= 0 && f <= plan.count ? f : nil
        }
        return (final(a), final(b))
    }

    /// §10.1 / §10.2: abspos children of a grid. When the grid is their
    /// containing block, each one's is its grid area (auto lines = the padding
    /// edges) and its static position is that area's start; `justify-self` /
    /// `align-self` then align it inside the area when both insets of the axis
    /// are set (Position 3 §4.4). Otherwise they are handed on with the grid's
    /// content-box start as the static position.
    @inline(never)
    func placeGridAbsoluteChildren(_ children: [(HNode, ResolvedStyle, CGPoint)], grid: GridBuild,
                                   style: ResolvedStyle, box: BoxModel, frame: CGRect,
                                   columns: [CGFloat], columnLead: CGFloat, columnStep: CGFloat,
                                   rowTops: [CGFloat], rowHeights: [CGFloat],
                                   queueMark: Int, node: HNode, depth: Int) {
        // On the layout recursion path (abspos subtrees): the per-child work is
        // out of line and nothing here holds a `ResolvedStyle` copy.
        let pb = CGRect(x: frame.origin.x + box.borderLeft, y: frame.origin.y + box.borderTop,
                        width: frame.width - box.borderLeft - box.borderRight,
                        height: frame.height - box.borderTop - box.borderBottom)
        guard establishesAbsoluteContainingBlock(style) else {
            placeAbsoluteChildren(children, containerStyle: style, containingOrigin: pb.origin,
                                  containingSize: pb.size, containerFrame: frame, queueMark: queueMark,
                                  containerNode: node, depth: depth)
            return
        }
        let areas = gridAbsoluteAreas(children, grid: grid, box: box, paddingBox: pb, columns: columns,
                                      columnLead: columnLead, columnStep: columnStep,
                                      rowTops: rowTops, rowHeights: rowHeights)
        placeAbsoluteChildren(gridAbsoluteSubset(children, areas: areas, index: nil, origin: pb.origin),
                              containerStyle: style, containingOrigin: pb.origin,
                              containingSize: pb.size, containerFrame: frame, queueMark: queueMark,
                              containerNode: node, depth: depth)
        for i in areas.indices {
            guard let area = areas[i] else { continue }
            placeAbsoluteChildren(gridAbsoluteSubset(children, areas: areas, index: i, origin: area.origin),
                                  containerStyle: style, containingOrigin: area.origin,
                                  containingSize: area.size, containerFrame: frame,
                                  queueMark: deferredAbsolutes.count, depth: depth)
        }
        gridAlignAbsolutes(children.map(\.0), areas: areas, paddingBox: pb)
    }

    /// Each abspos child's grid-area containing block in document
    /// coordinates, `nil` when all four lines are `auto` (the padding box).
    @inline(never)
    func gridAbsoluteAreas(_ children: [(HNode, ResolvedStyle, CGPoint)], grid: GridBuild,
                           box: BoxModel, paddingBox pb: CGRect,
                           columns: [CGFloat], columnLead: CGFloat, columnStep: CGFloat,
                           rowTops: [CGFloat], rowHeights: [CGFloat]) -> [CGRect?] {
        // Line positions in padding-box coordinates.
        func colStart(_ i: Int) -> CGFloat {
            box.paddingLeft + columnLead + columns.prefix(i).reduce(0, +) + columnStep * CGFloat(i)
        }
        func colEdge(_ line: Int, isStart: Bool) -> CGFloat {
            guard !columns.isEmpty else { return box.paddingLeft }
            if isStart {
                return line < columns.count ? colStart(line) : colStart(columns.count - 1) + columns[columns.count - 1]
            }
            return line > 0 ? colStart(line - 1) + columns[line - 1] : colStart(0)
        }
        func rowEdge(_ line: Int, isStart: Bool) -> CGFloat {
            guard !rowTops.isEmpty else { return box.paddingTop }
            let n = rowTops.count
            if isStart { return box.paddingTop + (line < n ? rowTops[line] : rowTops[n - 1] + rowHeights[n - 1]) }
            return box.paddingTop + (line > 0 ? rowTops[line - 1] + rowHeights[line - 1] : rowTops[0])
        }
        return children.map { child -> CGRect? in
            let f = styleMap[child.0.id]?.style.gridExtras?.fields ?? CSSGridExtras.Fields()
            let (c0, c1) = gridAbsoluteLines(start: f.columnStart, end: f.columnEnd, plan: grid.columns)
            let (r0, r1) = gridAbsoluteLines(start: f.rowStart, end: f.rowEnd, plan: grid.rows)
            if c0 == nil, c1 == nil, r0 == nil, r1 == nil { return nil }
            let x0 = c0.map { colEdge($0, isStart: true) } ?? 0
            let x1 = c1.map { colEdge($0, isStart: false) } ?? pb.width
            let y0 = r0.map { rowEdge($0, isStart: true) } ?? 0
            let y1 = r1.map { rowEdge($0, isStart: false) } ?? pb.height
            return CGRect(x: pb.minX + x0, y: pb.minY + y0,
                          width: Swift.max(0, x1 - x0), height: Swift.max(0, y1 - y0))
        }
    }

    /// The children to lay out against one containing block (`index` nil: the
    /// padding box), with the static position at that block's start.
    @inline(never)
    func gridAbsoluteSubset(_ children: [(HNode, ResolvedStyle, CGPoint)], areas: [CGRect?],
                            index: Int?, origin: CGPoint) -> [(HNode, ResolvedStyle, CGPoint)] {
        if let index { return [(children[index].0, children[index].1, origin)] }
        return children.indices.filter { areas[$0] == nil }.map { (children[$0].0, children[$0].1, origin) }
    }

    @inline(never)
    func gridAlignAbsolutes(_ nodes: [HNode], areas: [CGRect?], paddingBox: CGRect) {
        for i in nodes.indices {
            guard let cs = styleMap[nodes[i].id]?.style else { continue }
            gridAlignAbsolute(nodes[i], style: cs, area: areas[i] ?? paddingBox)
        }
    }

    /// Position 3 §4.4: self-alignment of an abspos box inside its
    /// inset-modified containing block, in each axis whose two insets are set.
    func gridAlignAbsolute(_ node: HNode, style cs: ResolvedStyle, area: CGRect) {
        guard let rect = results[node.id] else { return }
        var dx: CGFloat = 0, dy: CGFloat = 0
        if cs.justifySelf == .center || cs.justifySelf == .end,
           let l = cs.usedInset(.left, base: area.width), let r = cs.usedInset(.right, base: area.width) {
            let free = area.width - l - r - (rect.width + cs.margin.left + cs.margin.right)
            let target = area.minX + l + cs.margin.left + (cs.justifySelf == .center ? free / 2 : free)
            dx = target - rect.minX
        }
        // `end`/`self-end` are kept as computed now.
        if cs.alignSelf == .center || cs.alignSelf.resolved(.stretch).unreversed == .flexEnd,
           let t = cs.usedInset(.top, base: area.height), let b = cs.usedInset(.bottom, base: area.height) {
            let free = area.height - t - b - (rect.height + cs.margin.top + cs.margin.bottom)
            let target = area.minY + t + cs.margin.top + (cs.alignSelf == .center ? free / 2 : free)
            dy = target - rect.minY
        }
        if abs(dx) > 0.01 || abs(dy) > 0.01 { offsetSubtree(node, dx: dx, dy: dy) }
    }
}

// MARK: - Container height and indefinite percentages

extension CSSLayoutEngine {

    /// The grid's used content height: `height` if definite, else the rows'
    /// extent; clamped by `min-height` / `max-height` (box-sizing aware).
    @inline(never)
    func gridContainerContentHeight(style: ResolvedStyle, box: BoxModel, rowsExtent: CGFloat) -> CGFloat {
        let gridVerticalEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        let contentHeight: CGFloat
        if let explicitH = resolveHeightAgainstCB(style: style) {
            contentHeight = style.boxSizing == .borderBox ? max(0, explicitH - gridVerticalEdge) : explicitH
        } else {
            contentHeight = rowsExtent
        }
        var gridMinH = resolveMinHeightAgainstCB(style: style)
        var gridMaxH = resolveMaxHeightAgainstCB(style: style)
        if style.boxSizing == .borderBox {
            if gridMinH > 0 { gridMinH = max(0, gridMinH - gridVerticalEdge) }
            if gridMaxH < CGFloat.greatestFiniteMagnitude { gridMaxH = max(0, gridMaxH - gridVerticalEdge) }
        }
        return clampDimension(contentHeight, min: gridMinH, max: gridMaxH)
    }

    /// Grid 2 §7.2.1: a percentage row of a grid whose height is indefinite is `auto` for sizing the grid, then
    /// resolves against the resulting height. Box Align 3 §8.3: a percentage `row-gap` likewise resolves against 0 and
    /// then against that height (`c39`).
    @inline(never)
    func gridResolveIndefinitePercentRows(_ grid: GridBuild, style: ResolvedStyle, height: CGFloat,
                                          rowHeights: inout [CGFloat], rowGap: inout CGFloat) {
        if let p = style.rowGapPercent { rowGap = height * p }
        for r in rowHeights.indices {
            let t = grid.rows.track(r)
            guard !t.isMinmax, t.fitContent == nil else { continue }
            switch t.max {
            case .percent, .calc:
                if let px = t.max.px(base: height) { rowHeights[r] = px }
            default: break
            }
        }
    }
}
