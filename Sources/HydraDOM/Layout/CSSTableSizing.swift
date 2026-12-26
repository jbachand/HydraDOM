import Foundation
import CoreGraphics

// MARK: - CSS 2.2 §17.5.2 table width algorithms
//
// The automatic (§17.5.2.2) and fixed (§17.5.2.1) table width algorithms as
// WebKit implements them (`AutoTableLayout`, `FixedTableLayout`,
// `RenderTable::updateLogicalWidth` / `computePreferredLogicalWidths`), plus the
// §17.5.3 height distribution and the §17.5.4 baseline alignment of cells.
//
// Column records are computed once per table and layout pass from the cells'
// min/max-content widths (`tableSizingCache`): they do not depend on the width
// the table is offered, so the intrinsic contribution of a table (a nested
// table in a cell, a table as a flex item, a percentage-width table in a
// shrink-to-fit parent) and its own layout read the same numbers.
//
// Everything here is out of line: `layoutTable` is on the recursion path.

extension CSSLayoutEngine {

    /// A column's `width` as the table algorithms see it (WebKit `Length`).
    enum TableLength: Equatable {
        case auto
        case fixed(CGFloat)
        /// 0…100 (not a fraction).
        case percent(CGFloat)

        var isAuto: Bool { if case .auto = self { return true }; return false }
        var isFixed: Bool { if case .fixed = self { return true }; return false }
        var isPercent: Bool { if case .percent = self { return true }; return false }
        var value: CGFloat {
            switch self {
            case .auto: return 0
            case .fixed(let v): return v
            case .percent(let p): return p
            }
        }
    }

    /// WebKit `AutoTableLayout::Layout`.
    struct TableColumnSizing {
        var width: TableLength = .auto
        var minW: CGFloat = 0
        var maxW: CGFloat = 0
        var effWidth: TableLength = .auto
        var effMin: CGFloat = 0
        var effMax: CGFloat = 0
        var emptyCellsOnly = true
    }

    /// What the width algorithms know about one table before it is offered a
    /// width. `minPreferred`/`maxPreferred` are the table's min-/max-content
    /// contributions (border box, no margins).
    nonisolated final class TableSizing {
        var columnCount = 0
        var spacingX: CGFloat = 0
        var fixedLayout = false
        var columns: [TableColumnSizing] = []
        /// Fixed layout: the widths from `<col>` and the first row.
        var fixedWidths: [TableLength] = []
        /// `AutoTableLayout::m_scaledWidthFromPercentColumns` (content width).
        var scaledFromPercent: CGFloat = 0
        var hasPercent = false
        /// Horizontal borders + padding + border-spacing of the table
        /// (`bordersPaddingAndSpacingInRowDirection`).
        var bps: CGFloat = 0
        var minPreferred: CGFloat = 0
        var maxPreferred: CGFloat = 0
    }

    /// The used horizontal geometry of a table (`layoutTable` step 2).
    struct TableHorizontalLayout {
        var columns: [CGFloat]
        /// The table's content-box width (columns + spacing).
        var contentWidth: CGFloat
        var marginLeft: CGFloat
        var marginRight: CGFloat
    }

    // MARK: Preferred widths

    /// `display: table` / `inline-table` intrinsic contributions (§17.5.2.2,
    /// CSS 2.2 §10.3.5): the sum of the column min/max-content widths plus
    /// spacing, borders and padding — not the widest cell. nil for a table
    /// without cells (laid out as an anonymous-cell block, measured as one).
    @inline(never)
    func tableIntrinsicContributions(_ node: HNode, depth: Int) -> (min: CGFloat, max: CGFloat)? {
        guard let sizing = tableSizingForIntrinsic(node, depth: depth) else { return nil }
        return (sizing.minPreferred, sizing.maxPreferred)
    }

    /// The `TableSizing` of `table`, from the cache or computed from `cells`.
    @inline(never)
    func tableSizing(_ table: HNode, style: ResolvedStyle, cells: [TableCell], captions: [HNode],
                     columnCount: Int, depth: Int) -> TableSizing {
        if let cached = tableSizingCache[table.id], cached.columnCount == columnCount { return cached }
        let s = TableSizing()
        s.columnCount = columnCount
        let collapse = style.borderCollapse
        s.spacingX = collapse ? 0 : style.borderSpacingX
        // §17.5.2.1 / Tables 3 §3.9.3: fixed layout needs a non-auto width
        // (WebKit `RenderTable::styleDidChange`); otherwise automatic layout.
        s.fixedLayout = style.tableLayoutFixed && tableHasSpecifiedWidth(table, style: style)
        let box = resolveBoxModel(style: style, availableWidth: 0)
        let edges = box.borderLeft + box.borderRight + (collapse ? 0 : box.paddingLeft + box.paddingRight)
        s.bps = edges + s.spacingX * CGFloat(columnCount + 1)

        var minColumns: CGFloat
        var maxColumns: CGFloat
        if s.fixedLayout {
            s.fixedWidths = fixedTableWidthArray(table, cells: cells, columnCount: columnCount)
            // `FixedTableLayout::computeIntrinsicLogicalWidths`: the fixed widths.
            let used = s.fixedWidths.reduce(CGFloat(0)) { $0 + ($1.isFixed ? $1.value : 0) }
            minColumns = used
            maxColumns = used
        } else {
            (minColumns, maxColumns) = autoTableColumnRecords(table, style: style, cells: cells,
                                                               columnCount: columnCount, sizing: s, depth: depth)
        }

        // `RenderTable::computePreferredLogicalWidths`.
        var minP = minColumns + s.bps
        var maxP = maxColumns + s.bps
        // `applyPreferredLogicalWidthQuirks`: a fixed table width is both.
        if let w = style.width, style.widthPercent == nil, style.widthCalcExpr == nil, w > 0 {
            let borderBox = style.boxSizing == .borderBox ? w : w + edges
            minP = max(minP, borderBox)
            maxP = minP
        }
        // Fixed layout with a percentage width: "infinitely" wide, so an
        // enclosing auto table grows to its container (WebKit `tableMaxWidth`).
        if s.fixedLayout, style.widthPercent != nil || style.widthCalcExpr != nil {
            maxP = max(maxP, 1_000_000)
        }
        // Tables 3 §3.9.1: a caption's min-content widens the table.
        if !captions.isEmpty {
            minP = max(minP, captionMinContentWidth(captions, availableWidth: 0, depth: depth))
        }
        maxP = max(maxP, minP)
        // min-width / max-width (fixed lengths only, like WebKit).
        if let mw = style.minWidth, style.minWidthPercent == nil, style.minWidthCalcExpr == nil, mw > 0 {
            let bb = style.boxSizing == .borderBox ? mw : mw + edges
            maxP = max(maxP, bb)
            minP = max(minP, bb)
        }
        if let xw = style.maxWidth, style.maxWidthPercent == nil, style.maxWidthCalcExpr == nil {
            let bb = style.boxSizing == .borderBox ? xw : xw + edges
            maxP = min(maxP, bb)
            minP = min(minP, bb)
        }
        s.minPreferred = minP
        s.maxPreferred = maxP
        tableSizingCache[table.id] = s
        return s
    }

    /// True when the table's `width` (or the HTML `width` attribute) is not
    /// `auto`.
    func tableHasSpecifiedWidth(_ table: HNode, style: ResolvedStyle) -> Bool {
        if let w = style.width, w > 0 { return true }
        if let p = style.widthPercent, p > 0 { return true }
        if style.widthCalcExpr != nil { return true }
        if style.width == nil, style.widthPercent == nil, let attr = table.attributes["width"] {
            return (Double(attr.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "%", with: "")
                .replacingOccurrences(of: "px", with: "")) ?? 0) > 0
        }
        return false
    }

    /// A cell's min/max-content widths (border box) as WebKit's
    /// `RenderTableCell` preferred widths: the content's, where a fixed
    /// `width` replaces the max-content width but never goes below the
    /// min-content width (`RenderBlockFlow::computeIntrinsicLogicalWidths`).
    /// A cell's `width` is **not** its minimum (§17.5.2.2 step 1: the column
    /// min is the cells' minimum content width).
    private func tableCellPreferredWidths(_ cell: TableCell, depth: Int)
        -> (min: CGFloat, max: CGFloat, hasContent: Bool) {
        let style = cell.style
        var cmin = measureMinContentWidth(cell.node, style: style, depth: depth + 1,
                                          ignoringSpecifiedWidth: true)
        var cmax = max(cmin, measureMaxContentWidth(cell.node, style: style, depth: depth + 1,
                                                    ignoringSpecifiedWidth: true))
        let box = resolveBoxModel(style: style, availableWidth: 0)
        let edges = box.borderLeft + box.paddingLeft + box.paddingRight + box.borderRight
        if let w = style.width, style.widthPercent == nil, style.widthCalcExpr == nil, w > 0 {
            cmax = max(cmin, style.boxSizing == .borderBox ? w : w + edges)
        }
        // `min-width` on a cell floors both (a table-layout site `.votelinks { min-width: 18px }`).
        let declaredMin = resolveMinWidth(style: style, availableWidth: 0)
        if declaredMin > 0 {
            let bb = style.boxSizing == .borderBox ? declaredMin : declaredMin + edges
            cmin = max(cmin, bb)
            cmax = max(cmax, bb)
        }
        // WebKit: a cell has content when it has a child renderer, a border,
        // padding or a background.
        var hasContent = edges > 0 || style.backgroundColor != nil || !style.backgroundImageLayers.isEmpty
        if !hasContent {
            for child in cell.node.flatTreeChildren {
                if child.nodeType == .text {
                    if let t = child.textContent, !t.allSatisfy({ $0.isWhitespace }) { hasContent = true; break }
                } else if child.nodeType == .element, !isDisplayNoneElement(child) {
                    hasContent = true; break
                }
            }
        }
        return (cmin, cmax, hasContent)
    }

    /// The cell's specified width as a column width: a fixed width is a
    /// border-box width (`adjustBorderBoxLogicalWidthForBoxSizing`).
    private func tableCellWidthSpec(_ cell: TableCell) -> TableLength {
        let style = cell.style
        if let p = style.widthPercent { return p > 0 ? .percent(p * 100) : .auto }
        if style.widthCalcExpr != nil { return .auto }
        if let w = style.width, w > 0 {
            if style.boxSizing == .borderBox { return .fixed(w) }
            let box = resolveBoxModel(style: style, availableWidth: 0)
            return .fixed(w + box.borderLeft + box.paddingLeft + box.paddingRight + box.borderRight)
        }
        if let attr = cell.node.attributes["width"] {
            let t = attr.trimmingCharacters(in: .whitespaces)
            if t.hasSuffix("%") {
                if let p = Double(t.dropLast()), p > 0 { return .percent(CGFloat(p)) }
            } else if let px = Double(t.replacingOccurrences(of: "px", with: "")), px > 0 {
                return .fixed(CGFloat(px))
            }
        }
        return .auto
    }

    // MARK: Automatic layout: column records (§17.5.2.2 steps 1-2)

    /// `AutoTableLayout::fullRecalc` + `calcEffectiveLogicalWidth` +
    /// `computeIntrinsicLogicalWidths`. Fills `sizing.columns` and returns the
    /// sum of the column minimums and maximums (content width, no spacing).
    private func autoTableColumnRecords(_ table: HNode, style: ResolvedStyle, cells: [TableCell],
                                        columnCount: Int, sizing s: TableSizing,
                                        depth: Int) -> (CGFloat, CGFloat) {
        var cols = [TableColumnSizing](repeating: TableColumnSizing(), count: columnCount)
        // `<col>` / `<colgroup>` widths.
        let declared = declaredColumnWidths(table, columnCount: columnCount, available: 0)
        for c in 0..<columnCount {
            if let w = declared[c], w > 0 {
                cols[c].width = .fixed(w)
                cols[c].maxW = max(cols[c].maxW, w)
            }
        }

        // `recalcColumn`, per cell in row order.
        var maxContributor = [Int](repeating: -1, count: columnCount)
        var fixedContributor = [Int](repeating: -1, count: columnCount)
        var spanCells: [Int] = []
        var spanPrefs: [Int: (min: CGFloat, max: CGFloat)] = [:]
        for (i, cell) in cells.enumerated() {
            let c = cell.col
            guard c < columnCount else { continue }
            let pref = tableCellPreferredWidths(cell, depth: depth)
            if pref.hasContent { cols[c].emptyCellsOnly = false }
            cols[c].minW = max(cols[c].minW, pref.hasContent ? 1 : 0)
            cols[c].maxW = max(cols[c].maxW, 1)
            if cell.colSpan == 1 {
                cols[c].minW = max(pref.min, cols[c].minW)
                if pref.max > cols[c].maxW {
                    cols[c].maxW = pref.max
                    maxContributor[c] = i
                }
                switch tableCellWidthSpec(cell) {
                case .fixed(let w):
                    guard !cols[c].width.isPercent else { break }
                    if cols[c].width.isFixed {
                        if w > cols[c].width.value || (w == cols[c].width.value && maxContributor[c] == i) {
                            cols[c].width = .fixed(w)
                            fixedContributor[c] = i
                        }
                    } else {
                        cols[c].width = .fixed(w)
                        fixedContributor[c] = i
                    }
                case .percent(let p):
                    s.hasPercent = true
                    if !cols[c].width.isPercent || p > cols[c].width.value { cols[c].width = .percent(p) }
                case .auto:
                    break
                }
            } else {
                cols[c].minW = max(cols[c].minW, pref.max > 0 ? 1 : 0)
                // `insertSpanCell`: by increasing span, before equal spans.
                var pos = 0
                while pos < spanCells.count, cell.colSpan > cells[spanCells[pos]].colSpan { pos += 1 }
                spanCells.insert(i, at: pos)
                spanPrefs[i] = (pref.min, pref.max)
            }
        }
        for c in 0..<columnCount {
            // Nav/IE weirdness (quirks mode only).
            if quirksMode, cols[c].width.isFixed, cols[c].maxW > cols[c].width.value,
               fixedContributor[c] != maxContributor[c] {
                cols[c].width = .auto
            }
            cols[c].maxW = max(cols[c].maxW, cols[c].minW)
            cols[c].effWidth = cols[c].width
            cols[c].effMin = cols[c].minW
            cols[c].effMax = cols[c].maxW
        }

        // `calcEffectiveLogicalWidth`: spanning cells.
        let spacing = s.spacingX
        var spanMaxLogicalWidth: CGFloat = 0
        for index in spanCells {
            let cell = cells[index]
            var cellWidth = tableCellWidthSpec(cell)
            let effCol = cell.col
            var lastCol = effCol
            let pref = spanPrefs[index] ?? (0, 0)
            var cellMin = pref.min + spacing
            var cellMax = pref.max + spacing
            var totalPercent: CGFloat = 0
            var spanMin: CGFloat = 0
            var spanMax: CGFloat = 0
            var allColsArePercent = true
            var allColsAreFixed = true
            var haveAuto = false
            var spanHasEmptyCellsOnly = true
            var fixedWidth: CGFloat = 0
            var span = cell.colSpan
            while lastCol < columnCount, span > 0 {
                switch cols[lastCol].width {
                case .percent(let p):
                    totalPercent += p
                    allColsAreFixed = false
                case .fixed(let v) where v > 0:
                    fixedWidth += v
                    allColsArePercent = false
                default:
                    haveAuto = true
                    if !cols[lastCol].effWidth.isPercent {
                        cols[lastCol].effWidth = .auto
                        allColsArePercent = false
                    } else {
                        totalPercent += cols[lastCol].effWidth.value
                    }
                    allColsAreFixed = false
                }
                if !cols[lastCol].emptyCellsOnly { spanHasEmptyCellsOnly = false }
                span -= 1
                spanMin += cols[lastCol].effMin
                spanMax += cols[lastCol].effMax
                lastCol += 1
                cellMin -= spacing
                cellMax -= spacing
            }

            if case .percent(let cellPercent) = cellWidth {
                if totalPercent > cellPercent || allColsArePercent {
                    cellWidth = .auto
                } else {
                    spanMaxLogicalWidth = max(spanMaxLogicalWidth, max(spanMax, cellMax) * 100 / cellPercent)
                    var percentMissing = cellPercent - totalPercent
                    var totalWidth: CGFloat = 0
                    for pos in effCol..<lastCol where !cols[pos].effWidth.isPercent {
                        totalWidth += cols[pos].effMax
                    }
                    var pos = effCol
                    while pos < lastCol, totalWidth > 0 {
                        if !cols[pos].effWidth.isPercent {
                            let percent = percentMissing * cols[pos].effMax / totalWidth
                            totalWidth -= cols[pos].effMax
                            percentMissing -= percent
                            cols[pos].effWidth = percent > 0 ? .percent(percent) : .auto
                        }
                        pos += 1
                    }
                }
            }

            // The spanning cell's min-content is honoured.
            if cellMin > spanMin {
                if allColsAreFixed {
                    var pos = effCol
                    while fixedWidth > 0, pos < lastCol {
                        let w = max(cols[pos].effMin, cellMin * cols[pos].width.value / fixedWidth)
                        fixedWidth -= cols[pos].width.value
                        cellMin -= w
                        cols[pos].effMin = w
                        pos += 1
                    }
                } else if allColsArePercent {
                    var allocatedMin: CGFloat = 0
                    var allocatedMax: CGFloat = 0
                    for pos in effCol..<lastCol {
                        let percent = cols[pos].width.isPercent ? cols[pos].width.value : cols[pos].effWidth.value
                        let colMin = totalPercent > 0 ? percent * cellMin / totalPercent : 0
                        let colMax = totalPercent > 0 ? percent * cellMax / totalPercent : 0
                        cols[pos].effMin = max(cols[pos].effMin, colMin)
                        cols[pos].effMax = colMax
                        allocatedMin += colMin
                        allocatedMax += colMax
                    }
                    cellMin -= allocatedMin
                    cellMax -= allocatedMax
                } else {
                    var remainingMax = spanMax
                    var remainingMin = spanMin
                    // Min to the fixed columns first when there are auto ones.
                    var pos = effCol
                    while remainingMax >= 0, pos < lastCol {
                        if cols[pos].width.isFixed, haveAuto, fixedWidth <= cellMin {
                            let colMin = max(cols[pos].effMin, cols[pos].width.value)
                            fixedWidth -= cols[pos].width.value
                            remainingMin -= cols[pos].effMin
                            remainingMax -= cols[pos].effMax
                            cellMin -= colMin
                            cols[pos].effMin = colMin
                        }
                        pos += 1
                    }
                    // Then the rest, in proportion to max-content.
                    pos = effCol
                    while remainingMax >= 0, pos < lastCol, remainingMin < cellMin {
                        if !(cols[pos].width.isFixed && haveAuto && fixedWidth <= cellMin) {
                            var colMin = max(cols[pos].effMin,
                                             remainingMax > 0 ? cellMin * cols[pos].effMax / remainingMax : cellMin)
                            colMin = min(cols[pos].effMin + (cellMin - remainingMin), colMin)
                            remainingMax -= cols[pos].effMax
                            remainingMin -= cols[pos].effMin
                            cellMin -= colMin
                            cols[pos].effMin = colMin
                        }
                        pos += 1
                    }
                }
            }
            if !cellWidth.isPercent {
                // The spanning cell's max-content, in proportion to the
                // columns' max-content (§17.5.2.2 step 2; not equally).
                if cellMax > spanMax {
                    var remaining = spanMax
                    var pos = effCol
                    while remaining >= 0, pos < lastCol {
                        let colMax = max(cols[pos].effMax,
                                         remaining > 0 ? cellMax * cols[pos].effMax / remaining : cellMax)
                        remaining -= cols[pos].effMax
                        cellMax -= colMax
                        cols[pos].effMax = colMax
                        pos += 1
                    }
                }
            } else {
                for pos in effCol..<lastCol { cols[pos].maxW = max(cols[pos].maxW, cols[pos].minW) }
            }
            if spanHasEmptyCellsOnly {
                for pos in effCol..<lastCol { cols[pos].emptyCellsOnly = false }
            }
        }

        // `computeIntrinsicLogicalWidths`.
        var minWidth: CGFloat = 0
        var maxWidth: CGFloat = 0
        var maxPercent: CGFloat = 0
        var maxNonPercent: CGFloat = 0
        let scaleForSelf = tableShouldScaleColumnsForSelf(table)
        let epsilon: CGFloat = 1.0 / 128.0
        var remainingPercent: CGFloat = 100
        for c in 0..<columnCount {
            minWidth += cols[c].effMin
            maxWidth += cols[c].effMax
            if scaleForSelf {
                if cols[c].effWidth.isPercent {
                    let percent = min(cols[c].effWidth.value, remainingPercent)
                    let w = cols[c].effMax * 100 / max(percent, epsilon)
                    maxPercent = max(w, maxPercent)
                    remainingPercent -= percent
                } else {
                    maxNonPercent += cols[c].effMax
                }
            }
        }
        if scaleForSelf {
            maxNonPercent = maxNonPercent * 100 / max(remainingPercent, epsilon)
            let tableMaxWidth: CGFloat = 1_000_000
            s.scaledFromPercent = max(min(maxNonPercent, tableMaxWidth), min(maxPercent, tableMaxWidth))
            if s.scaledFromPercent > maxWidth, tableShouldScaleColumnsForParent(table) {
                maxWidth = s.scaledFromPercent
            }
        }
        maxWidth = max(maxWidth, spanMaxLogicalWidth)
        s.columns = cols
        return (minWidth, maxWidth)
    }

    /// WebKit `shouldScaleColumnsForSelf`: an auto/percentage-width table in a
    /// cell of an auto-width table does not bloat its max width with the
    /// percentage columns.
    private func tableShouldScaleColumnsForSelf(_ table: HNode) -> Bool {
        var current: HNode? = table
        var scale = true
        var guardCount = 0
        while let t = current, guardCount < 64 {
            guardCount += 1
            current = nil
            let ts = styleMap[t.id]?.style
            let autoOrPercent = ts?.width == nil || ts?.widthPercent != nil
            let positioned = ts?.position == .absolute || ts?.position == .fixed
            guard autoOrPercent, !positioned else { break }
            var cb = t.parent
            while let c = cb, !isTableCellElement(c) {
                let cs = styleMap[c.id]?.style
                if cs?.width != nil || cs?.widthPercent != nil { break }
                if cs?.position == .absolute || cs?.position == .fixed { break }
                cb = c.parent
            }
            if let cell = cb, isTableCellElement(cell) {
                let cs = styleMap[cell.id]?.style
                let cellAutoOrPercent = cs?.width == nil || cs?.widthPercent != nil
                guard cellAutoOrPercent else { break }
                let span = max(1, Int(cell.attributes["colspan"] ?? "1") ?? 1)
                let outer = enclosingTableElement(of: cell)
                let outerAuto = outer.map { o -> Bool in
                    let os = styleMap[o.id]?.style
                    return os?.width == nil && os?.widthPercent == nil && os?.widthCalcExpr == nil
                } ?? true
                if span > 1 || outerAuto { scale = false } else { current = outer }
            }
        }
        return scale
    }

    /// WebKit `shouldScaleColumnsForParent`: false inside any table cell.
    private func tableShouldScaleColumnsForParent(_ table: HNode) -> Bool {
        var p = table.parent
        var guardCount = 0
        while let n = p, guardCount < 4096 {
            guardCount += 1
            if isTableCellElement(n) { return false }
            p = n.parent
        }
        return true
    }

    private func isTableCellElement(_ node: HNode) -> Bool {
        guard node.nodeType == .element else { return false }
        if let d = styleMap[node.id]?.style.display, d == .tableCell { return true }
        return node.tagName == "td" || node.tagName == "th"
    }

    private func enclosingTableElement(of node: HNode) -> HNode? {
        var p = node.parent
        while let n = p {
            if n.tagName == "table" { return n }
            if let d = styleMap[n.id]?.style.display, d == .table || d == .inlineTable { return n }
            p = n.parent
        }
        return nil
    }

    // MARK: Fixed layout (§17.5.2.1)

    /// `FixedTableLayout::calcWidthArray`: `<col>` widths, then the first
    /// row's cells (a spanning cell's width divided over its columns).
    private func fixedTableWidthArray(_ table: HNode, cells: [TableCell], columnCount: Int) -> [TableLength] {
        var widths = [TableLength](repeating: .auto, count: columnCount)
        let declared = declaredColumnWidths(table, columnCount: columnCount, available: 0)
        for c in 0..<columnCount {
            if let w = declared[c], w > 0 { widths[c] = .fixed(w) }
        }
        for cell in cells where cell.row == 0 {
            let spec = tableCellWidthSpec(cell)
            guard !spec.isAuto else { continue }
            let span = max(1, cell.colSpan)
            var c = cell.col
            while c < min(cell.col + span, columnCount) {
                if widths[c].isAuto {
                    switch spec {
                    case .fixed(let w): widths[c] = .fixed(w / CGFloat(span))
                    case .percent(let p): widths[c] = .percent(p / CGFloat(span))
                    case .auto: break
                    }
                }
                c += 1
            }
        }
        return widths
    }

    /// `FixedTableLayout::layout`.
    private func fixedTableColumnWidths(_ s: TableSizing, tableContentWidth: CGFloat) -> [CGFloat] {
        let n = s.columnCount
        var calc = [CGFloat](repeating: 0, count: n)
        var numAuto = 0
        var totalFixed: CGFloat = 0
        var totalPercentWidth: CGFloat = 0
        var totalPercent: CGFloat = 0
        for i in 0..<n {
            switch s.fixedWidths[i] {
            case .fixed(let w):
                calc[i] = w
                totalFixed += w
            case .percent(let p):
                calc[i] = tableContentWidth * p / 100
                totalPercentWidth += calc[i]
                totalPercent += p
            case .auto:
                numAuto += 1
            }
        }
        var totalWidth = totalFixed + totalPercentWidth
        if numAuto == 0 || totalWidth > tableContentWidth {
            if totalWidth != tableContentWidth {
                // Fixed widths only scale up.
                if totalFixed > 0, totalWidth < tableContentWidth {
                    totalFixed = 0
                    for i in 0..<n where s.fixedWidths[i].isFixed {
                        calc[i] = calc[i] * tableContentWidth / totalWidth
                        totalFixed += calc[i]
                    }
                }
                if totalPercent > 0 {
                    totalPercentWidth = 0
                    for i in 0..<n where s.fixedWidths[i].isPercent {
                        calc[i] = s.fixedWidths[i].value * (tableContentWidth - totalFixed) / totalPercent
                        totalPercentWidth += calc[i]
                    }
                }
                totalWidth = totalFixed + totalPercentWidth
            }
        } else {
            // The auto columns share what is left, equally.
            var remaining = tableContentWidth - totalFixed - totalPercentWidth
            var autoLeft = numAuto
            var lastAuto = 0
            for i in 0..<n where s.fixedWidths[i].isAuto {
                let w = remaining / CGFloat(autoLeft)
                calc[i] = w
                remaining -= w
                lastAuto = i
                autoLeft -= 1
                if autoLeft == 0 { break }
            }
            if remaining != 0 { calc[lastAuto] += remaining }
            totalWidth = tableContentWidth
        }
        if totalWidth < tableContentWidth, n > 0 {
            // Spread the extra space over every column.
            var remaining = tableContentWidth - totalWidth
            var total = n
            while total > 0 {
                let w = remaining / CGFloat(total)
                remaining -= w
                total -= 1
                calc[total] += w
            }
            calc[n - 1] += remaining
        }
        return calc
    }

    // MARK: Automatic layout: distribution (§17.5.2.2 step 3)

    /// `AutoTableLayout::layout`: min to every column, then percentages (of
    /// the table width, capped at 100 %), fixed widths, auto columns in
    /// proportion to max-content, then the surplus to fixed, percentage and
    /// finally all columns; an overflow is taken back auto → fixed → percent.
    private func autoTableColumnWidths(_ s: TableSizing, tableContentWidth: CGFloat) -> [CGFloat] {
        let cols = s.columns
        let n = cols.count
        var computed = [CGFloat](repeating: 0, count: n)
        var available = tableContentWidth
        var havePercent = false
        var numAuto = 0
        var numFixed = 0
        var totalAuto: CGFloat = 0
        var totalFixed: CGFloat = 0
        var totalPercent: CGFloat = 0
        var allocAuto: CGFloat = 0
        var numAutoEmptyCellsOnly = 0
        for i in 0..<n {
            computed[i] = cols[i].effMin
            available -= cols[i].effMin
            switch cols[i].effWidth {
            case .percent(let p):
                havePercent = true
                totalPercent += p
            case .fixed:
                numFixed += 1
                totalFixed += cols[i].effMax
            case .auto:
                if cols[i].emptyCellsOnly {
                    numAutoEmptyCellsOnly += 1
                } else {
                    numAuto += 1
                    totalAuto += cols[i].effMax
                    allocAuto += cols[i].effMin
                }
            }
        }
        // Percentages are of the table's width.
        if available > 0, havePercent {
            for i in 0..<n where cols[i].effWidth.isPercent {
                let w = max(cols[i].effMin, tableContentWidth * cols[i].effWidth.value / 100)
                available += computed[i] - w
                computed[i] = w
            }
            if totalPercent > 100 {
                // Over-allocated: take it back from the last columns.
                var excess = tableContentWidth * (totalPercent - 100) / 100
                for i in stride(from: n - 1, through: 0, by: -1) where cols[i].effWidth.isPercent {
                    let w = computed[i]
                    let reduction = min(w, excess)
                    excess -= reduction
                    let newWidth = max(cols[i].effMin, w - reduction)
                    available += w - newWidth
                    computed[i] = newWidth
                }
            }
        }
        // Fixed columns get their width.
        if available > 0 {
            for i in 0..<n {
                if case .fixed(let w) = cols[i].effWidth, w > computed[i] {
                    available += computed[i] - w
                    computed[i] = w
                }
            }
        }
        // Auto columns, in proportion to max-content.
        if available > 0, numAuto > 0 {
            available += allocAuto
            for i in 0..<n where cols[i].effWidth.isAuto && totalAuto > 0 && !cols[i].emptyCellsOnly {
                let w = max(computed[i], available * cols[i].effMax / totalAuto)
                available -= w
                totalAuto -= cols[i].effMax
                computed[i] = w
            }
        }
        // The surplus over the fixed columns.
        if available > 0, numFixed > 0 {
            for i in 0..<n where cols[i].effWidth.isFixed {
                let w = totalFixed > 0 ? available * cols[i].effMax / totalFixed : 0
                available -= w
                totalFixed -= cols[i].effMax
                computed[i] += w
            }
        }
        // Over the percentage columns.
        if available > 0, s.hasPercent, totalPercent < 100 {
            for i in 0..<n where cols[i].effWidth.isPercent {
                let w = totalPercent > 0 ? available * cols[i].effWidth.value / totalPercent : 0
                available -= w
                totalPercent -= cols[i].effWidth.value
                computed[i] += w
                if available == 0 || totalPercent == 0 { break }
            }
        }
        // And over the rest (not auto columns with only empty cells).
        if available > 0, n > numAutoEmptyCellsOnly {
            var total = n - numAutoEmptyCellsOnly
            for i in stride(from: n - 1, through: 0, by: -1) {
                if cols[i].effWidth.isAuto && cols[i].emptyCellsOnly { continue }
                let w = available / CGFloat(total)
                available -= w
                total -= 1
                computed[i] += w
            }
        }
        // Over-allocated: shrink toward the minimums, auto first.
        if available < 0 { tableShrinkColumns(cols, kind: 0, computed: &computed, available: &available) }
        if available < 0 { tableShrinkColumns(cols, kind: 1, computed: &computed, available: &available) }
        if available < 0 { tableShrinkColumns(cols, kind: 2, computed: &computed, available: &available) }
        return computed
    }

    /// `AutoTableLayout::shrinkCellWidth` for auto (0), fixed (1) or
    /// percentage (2) columns.
    private func tableShrinkColumns(_ cols: [TableColumnSizing], kind: Int,
                                    computed: inout [CGFloat], available: inout CGFloat) {
        func matches(_ l: TableLength) -> Bool {
            switch kind {
            case 0: return l.isAuto
            case 1: return l.isFixed
            default: return l.isPercent
            }
        }
        var beyondMin: CGFloat = 0
        for i in 0..<cols.count where matches(cols[i].effWidth) {
            beyondMin += computed[i] - cols[i].effMin
        }
        var i = cols.count
        while i > 0, beyondMin > 0 {
            i -= 1
            guard matches(cols[i].effWidth) else { continue }
            let diff = computed[i] - cols[i].effMin
            let reduce = available * diff / beyondMin
            computed[i] += reduce
            available -= reduce
            beyondMin -= diff
            if available >= 0 { break }
        }
    }

    // MARK: The table's used width (RenderTable::updateLogicalWidth)

    /// Border-box width of a table offered `availableWidth` (the containing
    /// block's content width): a specified `width` (never below the
    /// min-content width), else shrink-to-fit
    /// `min(available − margins, max(max-content, percentage-scaled width))`;
    /// then `max-width`, the min-content width and `min-width`. A table that is
    /// a flex item, or a grid item stretched by `justify-self`, takes the width
    /// its container gave it (WebKit's overriding logical width).
    @inline(never)
    func tableUsedBorderBoxWidth(_ table: HNode, style: ResolvedStyle, box: BoxModel,
                                 availableWidth: CGFloat, sizing: TableSizing) -> CGFloat {
        let edges = box.borderLeft + box.borderRight + box.paddingLeft + box.paddingRight
        var w: CGFloat
        if let specified = resolveWidth(style: style, availableWidth: availableWidth), specified > 0 {
            w = style.boxSizing == .borderBox ? specified : specified + edges
        } else if style.width == nil, style.widthPercent == nil,
                  let attr = table.attributes["width"]?.trimmingCharacters(in: .whitespaces),
                  let v = Double(attr.replacingOccurrences(of: "%", with: "")
                                     .replacingOccurrences(of: "px", with: "")), v > 0 {
            w = attr.hasSuffix("%") ? availableWidth * CGFloat(v / 100) : CGFloat(v)
        } else {
            let availableContent = max(0, availableWidth - box.marginLeft - box.marginRight)
            if tableIsStretchedItem(table, style: style) {
                w = availableContent
            } else {
                w = min(availableContent, max(sizing.maxPreferred, sizing.scaledFromPercent + sizing.bps))
            }
        }
        let maxW = resolveMaxWidth(style: style, availableWidth: availableWidth)
        if maxW < .greatestFiniteMagnitude {
            w = min(w, style.boxSizing == .borderBox ? maxW : maxW + edges)
        }
        w = max(w, sizing.minPreferred)
        let minW = resolveMinWidth(style: style, availableWidth: availableWidth)
        if minW > 0 {
            w = max(w, style.boxSizing == .borderBox ? minW : minW + edges)
        }
        return w
    }

    /// A flex item, or a grid item whose `justify-self` resolves to `stretch`
    /// with no `auto` inline margin: its container already decided its width.
    func tableIsStretchedItem(_ table: HNode, style: ResolvedStyle) -> Bool {
        guard !style.isFloatingBox, style.position != .absolute, style.position != .fixed,
              let parent = table.parent, let ps = styleMap[parent.id]?.style else { return false }
        switch ps.display {
        case .flex, .inlineFlex:
            return true
        case .grid, .inlineGrid:
            let justify = style.justifySelf == .auto ? ps.justifyItems : style.justifySelf
            return justify == .stretch && !style.marginAutoLeft && !style.marginAutoRight
        default:
            return false
        }
    }

    /// `layoutTable` step 2: the column widths, the table's content width and its used inline margins.
    @inline(never)
    func tableHorizontalLayout(_ table: HNode, style: ResolvedStyle, box: BoxModel,
                               cells: [TableCell], captions: [HNode], columnCount: Int,
                               availableWidth: CGFloat, depth: Int) -> TableHorizontalLayout {
        let sizing = tableSizing(table, style: style, cells: cells, captions: captions,
                                 columnCount: columnCount, depth: depth)
        let edges = box.borderLeft + box.borderRight + box.paddingLeft + box.paddingRight
        let borderBox = tableUsedBorderBoxWidth(table, style: style, box: box,
                                                availableWidth: availableWidth, sizing: sizing)
        let totalSpacing = sizing.spacingX * CGFloat(columnCount + 1)
        let forColumns = max(0, borderBox - edges - totalSpacing)
        let columns = sizing.fixedLayout
            ? fixedTableColumnWidths(sizing, tableContentWidth: forColumns)
            : autoTableColumnWidths(sizing, tableContentWidth: forColumns)
        let contentWidth = columns.reduce(0, +) + totalSpacing
        var marginLeft = box.marginLeft
        var marginRight = box.marginRight
        if style.display != .inlineTable, !tableIsFlexOrGridItem(table),
           let x = blockInlineAxisOffset(table, style: style, box: box,
                                         borderBoxWidth: contentWidth + edges,
                                         contentWidth: contentWidth, availableWidth: availableWidth) {
            marginLeft = x
            marginRight = availableWidth - x - contentWidth - edges
        }
        if CSSLayoutEngine.rnLayoutDebug {
            print("[table] cols=\(columnCount) avail=\(availableWidth) width=\(borderBox) "
                  + "min=\(sizing.columns.map { $0.effMin }) max=\(sizing.columns.map { $0.effMax }) "
                  + "used=\(columns)")
        }
        return TableHorizontalLayout(columns: columns, contentWidth: contentWidth,
                                     marginLeft: marginLeft, marginRight: marginRight)
    }

    private func tableIsFlexOrGridItem(_ table: HNode) -> Bool {
        guard let parent = table.parent, let d = styleMap[parent.id]?.style.display else { return false }
        return d == .flex || d == .inlineFlex || d == .grid || d == .inlineGrid
    }

    /// The margin-box height a table takes at `availableWidth`, for the
    /// intrinsic measurers (a table in a column flex container): rows from
    /// their cells' heights at the used column widths, spacing, a specified
    /// height, borders, padding and captions — the generic block measure
    /// stacked the cells (24 for one 12 px row). nil without cells.
    @inline(never)
    func tableIntrinsicHeight(_ node: HNode, availableWidth: CGFloat, depth: Int) -> CGFloat? {
        guard depth < maxDepth, let grid = tableGridForIntrinsic(node) else { return nil }
        let style = styleMap[node.id]?.style ?? ResolvedStyle()
        let box = resolveBoxModel(style: style, availableWidth: availableWidth)
        let horizontal = tableHorizontalLayout(node, style: style, box: box, cells: grid.cells,
                                               captions: grid.captions, columnCount: grid.columnCount,
                                               availableWidth: availableWidth, depth: depth)
        let columns = horizontal.columns
        let spacingX = style.borderCollapse ? 0 : style.borderSpacingX
        let spacingY = style.borderCollapse ? 0 : style.borderSpacingY
        let rowCount = grid.rowNodes.count
        var rows = [CGFloat](repeating: 0, count: max(rowCount, 1))
        func spanned(_ col: Int, _ span: Int) -> CGFloat {
            let end = min(col + span, columns.count)
            guard end > col else { return 0 }
            return columns[col..<end].reduce(0, +) + spacingX * CGFloat(end - col - 1)
        }
        var heights: [UUID: CGFloat] = [:]
        for cell in grid.cells where cell.row < rows.count {
            let w = spanned(cell.col, cell.colSpan)
            var h = measureIntrinsicSize(cell.node, style: cell.style, availableWidth: w, depth: depth + 1).height
            if let specified = resolveHeightAgainstCB(style: cell.style) {
                let cb = resolveBoxModel(style: cell.style, availableWidth: w)
                let edges = cb.borderTop + cb.paddingTop + cb.paddingBottom + cb.borderBottom
                h = max(h, cell.style.boxSizing == .borderBox ? specified : specified + edges)
            }
            heights[cell.node.id] = h
            if cell.rowSpan == 1 { rows[cell.row] = max(rows[cell.row], h) }
        }
        for (index, row) in grid.rowNodes.enumerated() {
            let rs = styleMap[row.id]?.style ?? ResolvedStyle()
            if let specified = resolveHeightAgainstCB(style: rs) { rows[index] = max(rows[index], specified) }
        }
        for cell in grid.cells where cell.rowSpan > 1 {
            let last = min(cell.row + cell.rowSpan, rowCount) - 1
            guard last >= cell.row else { continue }
            let have = (cell.row...last).reduce(CGFloat(0)) { $0 + rows[$1] } + spacingY * CGFloat(last - cell.row)
            let need = heights[cell.node.id] ?? 0
            if need > have { rows[last] += need - have }
        }
        var content = rows.prefix(rowCount).reduce(0, +) + spacingY * CGFloat(rowCount + 1)
        content = max(content, tableSpecifiedContentHeight(style: style, box: box))
        let borderBoxWidth = horizontal.contentWidth + box.borderLeft + box.borderRight
            + box.paddingLeft + box.paddingRight
        for caption in grid.captions {
            let cs = styleMap[caption.id]?.style ?? ResolvedStyle()
            if cs.display == .none { continue }
            content += measureIntrinsicSize(caption, style: cs, availableWidth: borderBoxWidth, depth: depth + 1).height
        }
        return content + box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
            + box.marginTop + box.marginBottom
    }

    // MARK: Heights and baselines (§17.5.3, §17.5.4)

    /// True for the `vertical-align` values WebKit aligns on the row baseline
    /// (`RenderTableCell::isBaselineAligned`).
    func tableCellIsBaselineAligned(_ cell: TableCell) -> Bool {
        switch cell.style.verticalAlign {
        case .baseline, .textTop, .textBottom, .sub, .super: return true
        default: return false
        }
    }

    /// The cell's first baseline from its border-box top, or the bottom of its
    /// content box when it has no line box (WebKit `cellBaselinePosition`).
    /// Called right after the cell was laid out with its top at `top`.
    @inline(never)
    func tableCellBaseline(_ cell: TableCell, top: CGFloat, height: CGFloat) -> CGFloat {
        if let b = firstBaselineOfAtomicContainer(cell.node, style: cell.style, boxTop: top) { return b }
        let box = resolveBoxModel(style: cell.style, availableWidth: 0)
        return height - box.paddingBottom - box.borderBottom
    }

    /// §17.5.4: the row baseline is the lowest first baseline of its
    /// baseline-aligned cells (those with content above their content top);
    /// the row is at least tall enough for that baseline plus the deepest
    /// descent of its single-row baseline cells (WebKit
    /// `RenderTableSection::calcRowLogicalHeight`). Returns the per-row
    /// baselines (0 = none).
    @inline(never)
    func tableRowBaselines(_ cells: [TableCell], cellSizes: [UUID: CGSize],
                           cellBaselines: [UUID: CGFloat], rowHeights: inout [CGFloat]) -> [CGFloat] {
        var baselines = [CGFloat](repeating: 0, count: rowHeights.count)
        guard !cellBaselines.isEmpty else { return baselines }
        var descents = [CGFloat](repeating: 0, count: rowHeights.count)
        for cell in cells {
            guard cell.row < baselines.count, let b = cellBaselines[cell.node.id] else { continue }
            let box = resolveBoxModel(style: cell.style, availableWidth: 0)
            guard b > box.borderTop + box.paddingTop else { continue }
            baselines[cell.row] = max(baselines[cell.row], b)
            if cell.rowSpan == 1 {
                descents[cell.row] = max(descents[cell.row], (cellSizes[cell.node.id]?.height ?? 0) - b)
            }
        }
        for r in 0..<rowHeights.count where baselines[r] > 0 {
            rowHeights[r] = max(rowHeights[r], baselines[r] + descents[r])
        }
        return baselines
    }

    /// How far a cell's content moves down inside a cell box `height` tall
    /// whose content needed `natural` (§17.5.4): half / all the slack for
    /// `middle` / `bottom`, the row baseline minus the cell's baseline for a
    /// baseline-aligned cell, nothing for `top`.
    func tableCellContentShift(_ cell: TableCell, height: CGFloat, natural: CGFloat,
                               rowBaseline: CGFloat, cellBaseline: CGFloat?) -> CGFloat {
        switch cell.style.verticalAlign {
        case .middle: return max(0, height - natural) / 2
        case .bottom: return max(0, height - natural)
        case .top: return 0
        default:
            guard rowBaseline > 0, let b = cellBaseline else { return 0 }
            let box = resolveBoxModel(style: cell.style, availableWidth: 0)
            guard b > box.borderTop + box.paddingTop else { return 0 }
            return max(0, rowBaseline - b)
        }
    }

    /// The content height a table's `height`, `max-height` and `min-height`
    /// ask for (WebKit `RenderTable::layout`: height, capped by max-height,
    /// raised by min-height); 0 when all are `auto`.
    @inline(never)
    func tableSpecifiedContentHeight(style: ResolvedStyle, box: BoxModel) -> CGFloat {
        let vert = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        let borderBox = style.boxSizing == .borderBox
        var h: CGFloat = 0
        if let e = resolveHeightAgainstCB(style: style), e > 0 { h = borderBox ? max(0, e - vert) : e }
        let maxH = resolveMaxHeightAgainstCB(style: style)
        if maxH < .greatestFiniteMagnitude { h = min(h, borderBox ? max(0, maxH - vert) : maxH) }
        let minH = resolveMinHeightAgainstCB(style: style)
        if minH > 0 { h = max(h, borderBox ? max(0, minH - vert) : minH) }
        return h
    }

    /// §17.5.3 / Tables 3 §3.10: a table `height` taller than its rows gives the
    /// extra to the rows of its first body: equally to the auto-height rows,
    /// or in proportion to the rows' heights when every row has a height
    /// (WebKit `RenderTableSection::distributeExtraLogicalHeightToRows`).
    @inline(never)
    func distributeTableExtraHeight(_ extra: CGFloat, rowNodes: [HNode], rowGroupOf: [UUID: HNode],
                                    cells: [TableCell], rowHeights: inout [CGFloat]) {
        guard extra > 0.01, !rowNodes.isEmpty else { return }
        // The first body: the section of the first row that is not a header
        // or footer group.
        var bodyGroup: UUID?? = nil
        for row in rowNodes {
            let g = rowGroupOf[row.id]
            let tag = g?.tagName
            if tag == "thead" || tag == "tfoot" { continue }
            bodyGroup = .some(g?.id)
            break
        }
        guard let body = bodyGroup else { return }
        let rows = rowNodes.indices.filter { rowGroupOf[rowNodes[$0].id]?.id == body && $0 < rowHeights.count }
        guard !rows.isEmpty else { return }
        var specifiedRow = Set<Int>()
        for r in rows {
            let rs = styleMap[rowNodes[r].id]?.style
            if rs?.height != nil || rs?.heightPercent != nil || rs?.heightCalcExpr != nil { specifiedRow.insert(r) }
        }
        for cell in cells where cell.rowSpan == 1 {
            if (cell.style.height ?? 0) > 0 || (cell.style.heightPercent ?? 0) > 0 { specifiedRow.insert(cell.row) }
        }
        let autoRows = rows.filter { !specifiedRow.contains($0) }
        var remaining = extra
        if !autoRows.isEmpty {
            var count = autoRows.count
            for r in autoRows {
                let add = remaining / CGFloat(count)
                rowHeights[r] += add
                remaining -= add
                count -= 1
            }
            return
        }
        let total = rows.reduce(CGFloat(0)) { $0 + rowHeights[$1] }
        guard total > 0 else { return }
        for r in rows { rowHeights[r] += extra * rowHeights[r] / total }
    }

    /// CSS 2.2 §17.5.3 / §10.8.1: an inline table's baseline is its first
    /// row's baseline; a first row without baseline-aligned cells uses the
    /// lowest bottom content edge of its cells that have content (WebKit
    /// `RenderTableSection::firstLineBaseline`). Measured from `rowTop`.
    @inline(never)
    func tableFirstRowBaseline(_ cells: [TableCell], cellSizes: [UUID: CGSize],
                               rowBaseline: CGFloat) -> CGFloat? {
        if rowBaseline > 0 { return rowBaseline }
        var result: CGFloat?
        for cell in cells where cell.row == 0 {
            let box = resolveBoxModel(style: cell.style, availableWidth: 0)
            let top = box.borderTop + box.paddingTop
            let content = (cellSizes[cell.node.id]?.height ?? 0) - top - box.paddingBottom - box.borderBottom
            guard content > 0 else { continue }
            result = max(result ?? 0, top + content)
        }
        return result
    }
}
