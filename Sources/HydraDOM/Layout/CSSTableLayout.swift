import Foundation
import CoreGraphics
import SwiftUI

// MARK: - CSS table layout (plan §7 item 7)
//
// A minimal but real implementation of the CSS 2.1 §17.5.2 *automatic* table layout algorithm, plus `table-layout:
// fixed`, `border-collapse`, `colspan`/`rowspan` and `<thead>`/`<tbody>`/`<tfoot>`/`<caption>`. This is what a
// table-layout site (nested layout tables) and a reference site infoboxes need.
//
// Tables are detected by tag name. `display: table` on a non-`<table>` element still falls back to block layout — the
// value is mapped to `.block` by `CSSValueParser.parseDisplay`, which is

extension CSSLayoutEngine {

    struct TableCell {
        let node: HNode
        let style: ResolvedStyle
        let row: Int
        let col: Int
        let colSpan: Int
        let rowSpan: Int
    }

    static let tableRowGroupTags: Set<String> = ["thead", "tbody", "tfoot"]

    /// The table-model `display` of a box as layout sees it (CSS 2.2 §17.2, Display 3 §2.7). The HTML table parts are
    /// `.block` layout boxes that only *report* their UA keyword (`UAStyleSheet`: `td` → `computedDisplay =
    /// "table-cell"`). An author `display` replaces the keyword (`td { display: block }`, `table { display: block }` →
    /// nil), and blockification — a flex or grid item, a float, an abspos box — rewrites it to `block`
    /// (`StyleResolver.applyBlockification`). So the keyword, never the tag, says what the box is: a `<tbody>` flex
    /// item is a block whose `<tr>`s need an anonymous table (§17.2.1), a `display: flex` `<tr>` is not a row, a
    /// `display: block` `<table>` is a block. An author `display: table-*` value blockified the same way is `block`
    /// too.
    func tableBoxDisplay(_ style: ResolvedStyle) -> CSSDisplay {
        switch style.display {
        case .block:
            switch style.computedDisplay {
            case "table": return .table
            case "table-row-group", "table-header-group", "table-footer-group": return .tableRowGroup
            case "table-row": return .tableRow
            case "table-cell": return .tableCell
            case "table-caption": return .tableCaption
            case "table-column": return .tableColumn
            case "table-column-group": return .tableColumnGroup
            default: return .block
            }
        case .tableRow, .tableRowGroup, .tableCell, .tableCaption, .tableColumn, .tableColumnGroup:
            return style.computedDisplay == "block" ? .block : style.display
        default:
            return style.display
        }
    }

    /// A table box: `display: table`/`inline-table`, or a `<table>` still on its UA `table` keyword (`tableBoxDisplay`;
    /// a `display: block` or `inline-block` `<table>` is a block container whose row groups get an anonymous table,
    /// WebKit and a mobile theme's `.content table { display: block }`).
    @inline(never)
    func isTableElement(_ node: HNode, display: CSSDisplay) -> Bool {
        if display == .table || display == .inlineTable { return true }
        guard display == .block, node.tagName == "table" else { return false }
        return styleMap[node.id]?.style.computedDisplay == "table"
    }

    /// A row box: `<tr>` on its UA keyword, or `display: table-row`.
    func isTableRowBox(_ node: HNode, style: ResolvedStyle) -> Bool {
        tableBoxDisplay(style) == .tableRow
    }

    /// A cell box: `<td>`/`<th>` on their UA keyword, or `display: table-cell`.
    func isTableCellBox(_ node: HNode, style: ResolvedStyle) -> Bool {
        tableBoxDisplay(style) == .tableCell
    }

    func layoutTable(
        _ node: HNode,
        style: ResolvedStyle,
        availableWidth: CGFloat,
        parentContentOrigin: CGPoint,
        depth: Int
    ) -> CGSize {
        var style = style

        // ---- 1. collect the cell grid -----------------------------------------
        var rowNodes: [HNode] = []
        var rowGroupOf: [UUID: HNode] = [:]
        var captions: [HNode] = []
        collectTableRows(node, into: &rowNodes, groups: &rowGroupOf, captions: &captions)

        var cells = buildTableCellGrid(rowNodes: rowNodes, rowGroupOf: rowGroupOf)

        let collapse = style.borderCollapse
        // CSS 2.1 §17.6.2. In the collapsing model every border is shared: the
        // winner of the conflict resolution straddles the seam, half inside each
        // of the two boxes that meet there, so adjacent cells abut at their
        // padding edges and the table box grows by half the outer border. The
        // table's own padding is ignored. Rewriting the used borders here (and
        // publishing them for the painter) keeps the rest of the algorithm —
        // and `resolveBoxModel` — untouched.
        if collapse, !cells.isEmpty {
            let columnCount = cells.reduce(1) { max($0, $1.col + $1.colSpan) }
            applyCollapsedBorders(table: node, cells: cells, rowNodes: rowNodes,
                                  rowGroupOf: rowGroupOf, columnCount: columnCount)
            style = styleMap[node.id]?.style ?? style
            cells = cells.map {
                TableCell(node: $0.node, style: styleMap[$0.node.id]?.style ?? $0.style,
                          row: $0.row, col: $0.col, colSpan: $0.colSpan, rowSpan: $0.rowSpan)
            }
        }

        let spacingX = collapse ? 0 : style.borderSpacingX
        let spacingY = collapse ? 0 : style.borderSpacingY

        var box = resolveBoxModel(style: style, availableWidth: availableWidth)

        guard !cells.isEmpty else {
            // No row/cell boxes at all: CSS 2.1 §17.2.1 wraps the content in an anonymous table-cell, and §17.5.2.2
            // then shrink-to-fits the table around it. Laying it out as a plain block instead gave a bare `display:
            // table` box the *container's* width (402 px where WebKit measures 22 px), which is a reference article
            // `absflow` repro.
            var width = availableWidth
            if node.attributes["width"] == nil,
               let stf = shrinkToFitMarginBoxWidth(node, style: style, availableWidth: availableWidth,
                                                   depth: depth) {
                // Unrounded: `measureIntrinsicSize` ceils, which made d20a 19 wide against WebKit's 18.02.
                width = min(availableWidth, stf)
            }
            return layoutBlockContainer(node, boxed: styleMap[node.id],
                                        availableWidth: width,
                                        parentContentOrigin: parentContentOrigin, depth: depth)
        }

        let columnCount = cells.reduce(1) { max($0, $1.col + $1.colSpan) }
        let rowCount = rowNodes.count

        // ---- 2. column widths -------------------------------------------------- CSS 2.2 §17.5.2: the table's used
        // width (WebKit `RenderTable::updateLogicalWidth`: a specified width, else shrink-to-fit; `max-width`, the
        // min-content width — which includes the captions', 09-4 — and `min-width`), the automatic or fixed column
        // algorithm, and the §10.3.3 auto margins. Out of line, in `CSSTableSizing.swift`; `box` carries the used
        // margins from here on.
        let totalSpacing = spacingX * CGFloat(columnCount + 1)
        let horizontal = tableHorizontalLayout(node, style: style, box: box, cells: cells, captions: captions,
                                               columnCount: columnCount, availableWidth: availableWidth,
                                               depth: depth)
        let columnWidths = horizontal.columns
        let contentWidth = horizontal.contentWidth
        box.marginLeft = horizontal.marginLeft
        box.marginRight = horizontal.marginRight
        box.contentWidth = contentWidth

        let contentOrigin = CGPoint(
            x: parentContentOrigin.x + box.marginLeft + box.borderLeft + box.paddingLeft,
            y: parentContentOrigin.y + box.marginTop + box.borderTop + box.paddingTop
        )

        func columnX(_ col: Int) -> CGFloat {
            var x = spacingX
            for c in 0..<min(col, columnWidths.count) { x += columnWidths[c] + spacingX }
            return x
        }
        func spannedWidth(_ col: Int, _ span: Int) -> CGFloat {
            let end = min(col + span, columnWidths.count)
            guard end > col else { return 0 }
            return columnWidths[col..<end].reduce(0, +) + spacingX * CGFloat(end - col - 1)
        }

        // ---- 3. caption --------------------------------------------------------
        // A `<caption>` is as wide as the table box it belongs to, which is the
        // sum of the used column widths — not the container (CSS 2.1 §17.4).
        let usedWidth = columnWidths.reduce(0, +) + totalSpacing
        let captionWidth = usedWidth + box.borderLeft + box.borderRight + box.paddingLeft + box.paddingRight
        // CSS 2.2 §17.4.1: `caption-side: bottom` captions go below the grid (section 6). A caption sits outside the
        // table's border and padding (WebKit `RenderTable::layout` lays the top captions out first, then the border):
        // its y is the box's top.
        let cursorY = layoutTableCaptions(captions, bottom: false, width: captionWidth,
                                          origin: CGPoint(x: parentContentOrigin.x + box.marginLeft,
                                                          y: parentContentOrigin.y + box.marginTop),
                                          depth: depth)

        // ---- 4. cell layout + row heights --------------------------------------
        let savedPercentBase = percentHeightBase
        percentHeightBase = definiteContentHeight(style: style, box: box)

        var rowHeights = [CGFloat](repeating: 0, count: max(rowCount, 1))
        var cellSizes: [UUID: CGSize] = [:]
        var cellBaselines: [UUID: CGFloat] = [:]
        for cell in cells {
            let w = spannedWidth(cell.col, cell.colSpan)
            // CSS 2.1 §17.5.3: `height` on a cell is a **minimum**, not a used
            // value — "the height of a cell box is the minimum height required
            // by the content". So lay the cell out at `height: auto` and raise
            // it afterwards; a cell whose single 6 px line box needs 8 px is 8
            // px tall even though the author asked for 6 (WebKit agrees on
            // cases 300-308). Treating the declared height as the used one made
            // every cell exactly as tall as it was declared and nothing else.
            let boxed = styleMap[cell.node.id]
            let savedHeight = boxed?.style.height
            let savedHeightPercent = boxed?.style.heightPercent
            let savedHeightCalc = boxed?.style.heightCalcExpr
            boxed?.style.height = nil
            boxed?.style.heightPercent = nil
            boxed?.style.heightCalcExpr = nil
            // CSS 2.2 §17.5.2: a cell's used width is its column width (the spanned columns + spacing = `w`); its
            // `width`/`min-width`/`max-width` only fed the column algorithm (CSSTableSizing). Laid out with them, the
            // cell re-resolved them against `w` as its *content* width: a reference article ambox's `td.mbox-text {
            // width: 100%; padding: 8px 8px 8px 32px }` put its 355 px column into a 355 px content box (children 40 px
            // too wide, the text wrapped differently), a `width: 25%` cell laid its content in a quarter of its column.
            // At `width: auto` the block fills `w`: content = w - padding - border.
            let savedWidth = boxed.map { TableCellWidthConstraints($0.style) }
            boxed?.style.width = nil
            boxed?.style.widthPercent = nil
            boxed?.style.widthCalcExpr = nil
            boxed?.style.widthSizing = nil
            boxed?.style.minWidth = nil
            boxed?.style.minWidthPercent = nil
            boxed?.style.minWidthCalcExpr = nil
            boxed?.style.minWidthSizing = nil
            boxed?.style.maxWidth = nil
            boxed?.style.maxWidthPercent = nil
            boxed?.style.maxWidthCalcExpr = nil
            boxed?.style.maxWidthSizing = nil
            let size = layoutNode(cell.node, availableWidth: w,
                                  parentContentOrigin: CGPoint(x: contentOrigin.x + columnX(cell.col),
                                                               y: contentOrigin.y + cursorY),
                                  depth: depth + 1)
            boxed?.style.height = savedHeight
            boxed?.style.heightPercent = savedHeightPercent
            boxed?.style.heightCalcExpr = savedHeightCalc
            if let boxed, let savedWidth { savedWidth.restore(into: boxed) }
            var used = size
            if let specified = resolveHeightAgainstCB(style: cell.style) {
                let cb = resolveBoxModel(style: cell.style, availableWidth: w)
                let edges = cb.borderTop + cb.paddingTop + cb.paddingBottom + cb.borderBottom
                let minimum = cell.style.boxSizing == .borderBox ? specified : specified + edges
                used.height = max(used.height, minimum)
                if var frame = results[cell.node.id], frame.height < used.height {
                    frame.size.height = used.height
                    results[cell.node.id] = frame
                }
            }
            cellSizes[cell.node.id] = used
            if cell.rowSpan == 1, used.height > rowHeights[cell.row] {
                rowHeights[cell.row] = used.height
            }
            // §17.5.4: the first baseline of a baseline-aligned cell, from its border-box top.
            if tableCellIsBaselineAligned(cell) {
                cellBaselines[cell.node.id] = tableCellBaseline(
                    cell, top: results[cell.node.id]?.minY ?? contentOrigin.y + cursorY, height: used.height)
            }
        }
        // The row baselines, and rows tall enough for their baseline cells.
        let rowBaselines = tableRowBaselines(cells, cellSizes: cellSizes, cellBaselines: cellBaselines,
                                             rowHeights: &rowHeights)
        // CSS 2.1 §17.5.3: a row is at least as tall as its own specified `height` — before the rowspans are
        // distributed (WebKit `calcRowLogicalHeight`). A row with no cells at all has nothing else to size it — a
        // table-layout site's 30 `<tr class="spacer" style="height:5px">` rows were all collapsing to 0.
        for (index, row) in rowNodes.enumerated() {
            let rowStyle = styleMap[row.id]?.style ?? ResolvedStyle()
            if let specified = resolveHeightAgainstCB(style: rowStyle), specified > rowHeights[index] {
                rowHeights[index] = specified
            }
        }
        // Rowspan cells only grow the last row they touch.
        for cell in cells where cell.rowSpan > 1 {
            let last = min(cell.row + cell.rowSpan, rowCount) - 1
            guard last >= cell.row else { continue }
            let have = (cell.row...last).reduce(CGFloat(0)) { $0 + rowHeights[$1] }
                + spacingY * CGFloat(last - cell.row)
            let need = cellSizes[cell.node.id]?.height ?? 0
            if need > have { rowHeights[last] += need - have }
        }

        // CSS 2.2 §17.5.5: a `visibility: collapse` row takes no height (nor its spacing).
        let collapsedRows = collapsedTableRows(rowNodes)
        for r in collapsedRows { rowHeights[r] = 0 }

        // §17.5.3: a table `height` (with `min-height`/`max-height`) taller than its rows grows the rows of its first
        // body.
        let specifiedTableHeight = tableSpecifiedContentHeight(style: style, box: box)
        if specifiedTableHeight > 0, rowCount > 0 {
            let rowsTotal = rowHeights.prefix(rowCount).reduce(0, +) + spacingY * CGFloat(rowCount + 1)
            distributeTableExtraHeight(specifiedTableHeight - rowsTotal, rowNodes: rowNodes,
                                       rowGroupOf: rowGroupOf, cells: cells, rowHeights: &rowHeights)
        }

        var rowY = [CGFloat](repeating: 0, count: max(rowCount, 1))
        var y = cursorY + spacingY
        for r in 0..<rowCount {
            rowY[r] = y
            y += rowHeights[r] + (collapsedRows.contains(r) ? 0 : spacingY)
        }
        let tableInnerHeight = y

        // ---- 5. final cell positions and sizes ---------------------------------
        for cell in cells {
            guard let rect = results[cell.node.id] else { continue }
            let last = min(cell.row + cell.rowSpan, rowCount) - 1
            let height = (cell.row...max(cell.row, last)).reduce(CGFloat(0)) { $0 + rowHeights[$1] }
                + spacingY * CGFloat(max(0, last - cell.row))
            // Position 3 §3.1 / CSS 2.2 §9.4.3: a relatively positioned cell is offset from where the table puts it.
            let rel = relativeOffset(of: cell.node, availableWidth: contentWidth)
            let targetX = contentOrigin.x + columnX(cell.col) + rel.width
            let targetY = contentOrigin.y + rowY[cell.row] + rel.height
            let dx = targetX - rect.origin.x
            let dy = targetY - rect.origin.y
            if abs(dx) > 0.1 || abs(dy) > 0.1 { offsetSubtree(cell.node, dx: dx, dy: dy) }
            var naturalHeight = cellSizes[cell.node.id]?.height ?? 0
            if var updated = results[cell.node.id] {
                updated.size.width = spannedWidth(cell.col, cell.colSpan)
                // Cells stretch to the row height (CSS 2.1 §17.5.3).
                naturalHeight = updated.height
                if updated.height < height { updated.size.height = height }
                // Every row it spans is collapsed (09-24): the cell has no height.
                if !collapsedRows.isEmpty, (cell.row...max(cell.row, last)).allSatisfy({ collapsedRows.contains($0) }) {
                    updated.size.height = 0
                    naturalHeight = 0
                }
                results[cell.node.id] = updated
            }
            // CSS 2.2 §17.5.4 `vertical-align` on a cell moves its *content* inside the stretched cell box:
            // middle/bottom by the slack, a baseline-aligned cell onto the row baseline, `top` not at all.
            let shift = tableCellContentShift(cell, height: height, natural: naturalHeight,
                                              rowBaseline: cell.row < rowBaselines.count ? rowBaselines[cell.row] : 0,
                                              cellBaseline: cellBaselines[cell.node.id])
            // Fractional shifts count: WebKit's intrinsic padding is a LayoutUnit (a 1 px slack moves a middle cell's
            // content 0.5 px — a page's badges sat 0.3-0.7 px high when everything up to 0.5 was dropped).
            if shift > 0.01 {
                for child in PseudoElementStore.shared.flowChildren(of: cell.node) { offsetSubtree(child, dx: 0, dy: shift) }
            }
        }
        // §17.5.3 / §10.8.1 (09-21): the table's baseline is its first row's,
        // from the border-box top (an `inline-table` sits on the line by it).
        if rowCount > 0, let b = tableFirstRowBaseline(cells, cellSizes: cellSizes, rowBaseline: rowBaselines[0]) {
            tableBaselines[node.id] = contentOrigin.y + rowY[0] + b - (parentContentOrigin.y + box.marginTop)
        }

        // Row and row-group boxes get rects so their backgrounds/borders paint.
        for (index, row) in rowNodes.enumerated() {
            // A row spans the *used* table width (the sum of the columns), not the
            // width the table was offered — an auto-width table is narrower than
            // its container and its rows must not stick out of it.
            results[row.id] = CGRect(
                x: contentOrigin.x, y: contentOrigin.y + rowY[index],
                width: usedWidth, height: rowHeights[index]
            )
        }
        for group in Set(rowGroupOf.values.map { $0.id }) {
            let groupRows = rowNodes.enumerated().filter { rowGroupOf[$0.element.id]?.id == group }
            guard let first = groupRows.first, let last = groupRows.last,
                  let groupNode = rowGroupOf[first.element.id] else { continue }
            // WebKit `RenderTableSection`: a section holds the vertical spacing below each of its rows, and the first
            // one the spacing above the grid too (two groups → 34 and 16 tall, the second right after the first).
            let top = rowY[first.offset] - (first.offset == 0 ? spacingY : 0)
            let bottom = rowY[last.offset] + rowHeights[last.offset]
                + (collapsedRows.contains(last.offset) ? 0 : spacingY)
            // As wide as the rows — the used table width, not the width the table was offered.
            results[groupNode.id] = CGRect(x: contentOrigin.x, y: contentOrigin.y + top,
                                           width: usedWidth, height: bottom - top)
        }

        percentHeightBase = savedPercentBase

        // ---- 6. the table box ---------------------------------------------------
        let vertEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        // The rows (after 09-22 they fill a specified height); a specified
        // height never cuts them (§17.5.3, WebKit `RenderTable::layout`).
        _ = vertEdge
        let tableContentHeight = max(tableInnerHeight, cursorY + specifiedTableHeight)

        // Bottom captions (09-3), below the border box of the grid.
        let bottomCaptionHeight = captions.isEmpty ? 0 : layoutTableCaptions(
            captions, bottom: true, width: captionWidth,
            origin: CGPoint(x: parentContentOrigin.x + box.marginLeft,
                            y: parentContentOrigin.y + box.marginTop + box.borderTop + box.paddingTop
                                + tableContentHeight + box.paddingBottom + box.borderBottom),
            depth: depth)

        let frame = CGRect(
            x: parentContentOrigin.x + box.marginLeft,
            y: parentContentOrigin.y + box.marginTop,
            width: box.borderLeft + box.paddingLeft + max(usedWidth, 0) + box.paddingRight + box.borderRight,
            height: box.borderTop + box.paddingTop + tableContentHeight + box.paddingBottom + box.borderBottom
                + bottomCaptionHeight
        )
        results[node.id] = frame
        applyRelativeOffset(node: node, style: style, availableWidth: availableWidth)
        noteStickyBox(node, style: style)

        return CGSize(width: box.marginLeft + frame.width + box.marginRight,
                      height: box.marginTop + frame.height + box.marginBottom)
    }

    // MARK: - Collapsing borders (CSS 2.1 §17.6.2)

    /// One of the six boxes that can contribute a border to a collapsed edge.
    struct CollapsedCandidate {
        let width: CGFloat
        let style: String
        let color: Color
        /// cell 5 > row 4 > row group 3 > column 2 > column group 1 > table 0.
        let origin: Int
    }

    enum TableEdge: Int { case top = 0, right = 1, bottom = 2, left = 3 }

    /// §17.6.2.1 style precedence, `hidden` and `none` excluded.
    static func collapsedStyleRank(_ s: String) -> Int {
        switch s {
        case "double": return 7
        case "solid": return 6
        case "dashed": return 5
        case "dotted": return 4
        case "ridge": return 3
        case "outset": return 2
        case "groove": return 1
        case "inset": return 0
        default: return -1
        }
    }

    func collapsedCandidate(_ style: ResolvedStyle?, _ edge: TableEdge, origin: Int) -> CollapsedCandidate? {
        guard let s = style else { return nil }
        let b = s.border
        let width: CGFloat
        let name: String
        let color: Color
        switch edge {
        case .top:
            width = b.topWidth ?? b.width; name = b.topStyle ?? b.style; color = b.topColor ?? b.color
        case .right:
            width = b.rightWidth ?? b.width; name = b.rightStyle ?? b.style; color = b.rightColor ?? b.color
        case .bottom:
            width = b.bottomWidth ?? b.width; name = b.bottomStyle ?? b.style; color = b.bottomColor ?? b.color
        case .left:
            width = b.leftWidth ?? b.width; name = b.leftStyle ?? b.style; color = b.leftColor ?? b.color
        }
        if name == "hidden" { return CollapsedCandidate(width: 0, style: "hidden", color: color, origin: origin) }
        if name == "none" || width <= 0 { return nil }
        return CollapsedCandidate(width: width, style: name, color: color, origin: origin)
    }

    /// `hidden` beats everything; then the widest; then the style order; then
    /// the box that is closest to the cell.
    func resolveCollapsedEdge(_ candidates: [CollapsedCandidate?]) -> CollapsedCandidate? {
        var best: CollapsedCandidate?
        for case let c? in candidates {
            if c.style == "hidden" { return nil }
            guard let b = best else { best = c; continue }
            if c.width > b.width + 0.0001 {
                best = c
            } else if abs(c.width - b.width) <= 0.0001 {
                let rc = Self.collapsedStyleRank(c.style), rb = Self.collapsedStyleRank(b.style)
                if rc > rb || (rc == rb && c.origin > b.origin) { best = c }
            }
        }
        return best
    }

    /// WebKit's `RenderTableCell::borderHalfStart` / `borderHalfEnd`: the winning
    /// collapsed border is split between the two boxes that share the seam so the
    /// two halves add back up to the **whole** width. The start/top box keeps
    /// `floor(total / 2)`, the end/bottom box keeps the remainder.
    ///
    /// The old implementation floored *each* half to a device pixel, so at @3x
    /// both halves of a 1 px border were 0.333 px and every seam swallowed a third
    /// of a CSS pixel — case 216's table measured 14 against WebKit's 13.5, 219
    /// 42 against 41.5 — and the result depended on `devicePixelRatio`, which
    /// WebKit's does not.
    func collapsedHalf(_ width: CGFloat, end: Bool = false) -> CGFloat {
        // MEASURED, Wave 17: making the two halves sum to the whole width is the
        // *wrong* direction. Flooring each half to a device pixel gives case 216 a
        // 14.0 px table against WebKit's 13.5; splitting the total exactly gives
        // 15.0, and 273/300 go from exact to +0.3/+0.7. WebKit is therefore
        // keeping *less* than half per side, not more — the residual 0.5 px is
        // something else (the cells' own content width, most likely: 13.5 needs a
        // 3.25 px cell content box where we measure 3.75). Left as it was until
        // that is pinned down; `end` is accepted and ignored.
        _ = end
        let scale = CGFloat(viewport?.devicePixelRatio ?? 1)
        guard scale > 0 else { return width / 2 }
        return (width / 2 * scale).rounded(.down) / scale
    }

    /// The author's `border`/`padding` for a node, even if a previous pass over
    /// the same table already rewrote them.
    private func preCollapseStyle(_ id: UUID) -> ResolvedStyle? {
        guard let boxed = styleMap[id] else { return nil }
        guard let saved = preCollapseStyles[id] else { return boxed.style }
        var s = boxed.style
        s.border = saved.border
        s.padding = saved.padding
        return s
    }

    private func writeCollapsedBorder(_ id: UUID, _ border: CSSBorder, zeroPadding: Bool = false) {
        guard let boxed = styleMap[id] else { return }
        if preCollapseStyles[id] == nil {
            preCollapseStyles[id] = (border: boxed.style.border, padding: boxed.style.padding)
        }
        boxed.style.border = border
        if zeroPadding { boxed.style.padding = CSSEdgeInsets() }
        collapsedBorders[id] = border
    }

    /// `<col>` / `<colgroup>` style per column index.
    private func columnStyles(_ table: HNode, columnCount: Int)
        -> (col: [ResolvedStyle?], group: [ResolvedStyle?]) {
        var cols = [ResolvedStyle?](repeating: nil, count: columnCount)
        var groups = [ResolvedStyle?](repeating: nil, count: columnCount)
        for (index, slot) in tableColumnSlots(table, limit: columnCount).enumerated() {
            cols[index] = slot.column.flatMap { preCollapseStyle($0.id) }
            groups[index] = slot.group.flatMap { preCollapseStyle($0.id) }
        }
        return (cols, groups)
    }

    /// Resolve every collapsed edge of `table` and rewrite the used borders of
    /// the table, its rows, its row groups and its cells to the half each box
    /// keeps. `collapsedBorders` carries the same values to the renderer, which
    /// then paints one half per box — i.e. each collapsed border exactly once.
    func applyCollapsedBorders(
        table: HNode,
        cells: [TableCell],
        rowNodes: [HNode],
        rowGroupOf: [UUID: HNode],
        columnCount: Int
    ) {
        let rowCount = rowNodes.count
        guard rowCount > 0, columnCount > 0 else { return }

        let tableStyle = preCollapseStyle(table.id)
        let (colStyles, colGroupStyles) = columnStyles(table, columnCount: columnCount)
        // §17.6.2.1: a column's (group's) left/right border is on the seam at its first/last slot only, on both sides
        // of that seam (WebKit `RenderTableCell:: computeCollapsedStart/EndBorder`, "the column and column group" and
        // "the previous/next column").
        let columnSlots = tableColumnSlots(table, limit: columnCount)
        func slotColumn(_ c: Int) -> HNode? { c >= 0 && c < columnSlots.count ? columnSlots[c].column : nil }
        func slotGroup(_ c: Int) -> HNode? { c >= 0 && c < columnSlots.count ? columnSlots[c].group : nil }
        func startsColumn(_ c: Int) -> Bool { slotColumn(c) != nil && (c == 0 || slotColumn(c - 1) != slotColumn(c)) }
        func endsColumn(_ c: Int) -> Bool { slotColumn(c) != nil && slotColumn(c + 1) != slotColumn(c) }
        func startsGroup(_ c: Int) -> Bool { slotGroup(c) != nil && (c == 0 || slotGroup(c - 1) != slotGroup(c)) }
        func endsGroup(_ c: Int) -> Bool { slotGroup(c) != nil && slotGroup(c + 1) != slotGroup(c) }
        var rowStyles = [ResolvedStyle?](repeating: nil, count: rowCount)
        var groupStyles = [ResolvedStyle?](repeating: nil, count: rowCount)
        var groupFirstRow: [UUID: Int] = [:]
        var groupLastRow: [UUID: Int] = [:]
        for (i, row) in rowNodes.enumerated() {
            rowStyles[i] = preCollapseStyle(row.id)
            if let g = rowGroupOf[row.id] {
                groupStyles[i] = preCollapseStyle(g.id)
                if groupFirstRow[g.id] == nil { groupFirstRow[g.id] = i }
                groupLastRow[g.id] = i
            }
        }

        // Grid occupancy so a cell can find the neighbour it shares an edge with.
        var owner: [Int: Int] = [:]   // row * columnCount + col -> index into `cells`
        for (i, cell) in cells.enumerated() {
            for r in cell.row..<min(cell.row + cell.rowSpan, rowCount) {
                for c in cell.col..<min(cell.col + cell.colSpan, columnCount) {
                    owner[r * columnCount + c] = i
                }
            }
        }
        func cellStyleAt(_ r: Int, _ c: Int) -> ResolvedStyle? {
            guard r >= 0, r < rowCount, c >= 0, c < columnCount,
                  let i = owner[r * columnCount + c] else { return nil }
            return preCollapseStyle(cells[i].node.id)
        }

        func isGroupTop(_ r: Int) -> Bool {
            guard let g = rowGroupOf[rowNodes[r].id] else { return false }
            return groupFirstRow[g.id] == r
        }
        func isGroupBottom(_ r: Int) -> Bool {
            guard let g = rowGroupOf[rowNodes[r].id] else { return false }
            return groupLastRow[g.id] == r
        }

        // Outer edges, used for the table's own halves.
        var outerTop: CollapsedCandidate?
        var outerBottom: CollapsedCandidate?
        var outerLeft: CollapsedCandidate?
        var outerRight: CollapsedCandidate?

        for cell in cells {
            let own = preCollapseStyle(cell.node.id)
            let firstRow = cell.row
            let lastRow = min(cell.row + cell.rowSpan, rowCount) - 1
            let firstCol = cell.col
            let lastCol = min(cell.col + cell.colSpan, columnCount) - 1

            var top = [collapsedCandidate(own, .top, origin: 5),
                       collapsedCandidate(cellStyleAt(firstRow - 1, firstCol), .bottom, origin: 5),
                       collapsedCandidate(rowStyles[firstRow], .top, origin: 4)]
            if firstRow > 0 { top.append(collapsedCandidate(rowStyles[firstRow - 1], .bottom, origin: 4)) }
            if isGroupTop(firstRow) { top.append(collapsedCandidate(groupStyles[firstRow], .top, origin: 3)) }
            if firstRow > 0, isGroupBottom(firstRow - 1) {
                top.append(collapsedCandidate(groupStyles[firstRow - 1], .bottom, origin: 3))
            }
            if firstRow == 0 {
                top.append(collapsedCandidate(colStyles[firstCol], .top, origin: 2))
                top.append(collapsedCandidate(colGroupStyles[firstCol], .top, origin: 1))
                top.append(collapsedCandidate(tableStyle, .top, origin: 0))
            }

            var bottom = [collapsedCandidate(own, .bottom, origin: 5),
                          collapsedCandidate(cellStyleAt(lastRow + 1, firstCol), .top, origin: 5),
                          collapsedCandidate(rowStyles[lastRow], .bottom, origin: 4)]
            if lastRow + 1 < rowCount { bottom.append(collapsedCandidate(rowStyles[lastRow + 1], .top, origin: 4)) }
            if isGroupBottom(lastRow) { bottom.append(collapsedCandidate(groupStyles[lastRow], .bottom, origin: 3)) }
            if lastRow + 1 < rowCount, isGroupTop(lastRow + 1) {
                bottom.append(collapsedCandidate(groupStyles[lastRow + 1], .top, origin: 3))
            }
            if lastRow == rowCount - 1 {
                bottom.append(collapsedCandidate(colStyles[firstCol], .bottom, origin: 2))
                bottom.append(collapsedCandidate(colGroupStyles[firstCol], .bottom, origin: 1))
                bottom.append(collapsedCandidate(tableStyle, .bottom, origin: 0))
            }

            var left = [collapsedCandidate(own, .left, origin: 5),
                        collapsedCandidate(cellStyleAt(firstRow, firstCol - 1), .right, origin: 5)]
            if startsColumn(firstCol) { left.append(collapsedCandidate(colStyles[firstCol], .left, origin: 2)) }
            if startsGroup(firstCol) { left.append(collapsedCandidate(colGroupStyles[firstCol], .left, origin: 1)) }
            if firstCol > 0 {
                if endsColumn(firstCol - 1) { left.append(collapsedCandidate(colStyles[firstCol - 1], .right, origin: 2)) }
                if endsGroup(firstCol - 1) {
                    left.append(collapsedCandidate(colGroupStyles[firstCol - 1], .right, origin: 1))
                }
            }
            if firstCol == 0 {
                left.append(collapsedCandidate(rowStyles[firstRow], .left, origin: 4))
                left.append(collapsedCandidate(groupStyles[firstRow], .left, origin: 3))
                left.append(collapsedCandidate(tableStyle, .left, origin: 0))
            }

            var right = [collapsedCandidate(own, .right, origin: 5),
                         collapsedCandidate(cellStyleAt(firstRow, lastCol + 1), .left, origin: 5)]
            if endsColumn(lastCol) { right.append(collapsedCandidate(colStyles[lastCol], .right, origin: 2)) }
            if endsGroup(lastCol) { right.append(collapsedCandidate(colGroupStyles[lastCol], .right, origin: 1)) }
            if lastCol + 1 < columnCount {
                if startsColumn(lastCol + 1) {
                    right.append(collapsedCandidate(colStyles[lastCol + 1], .left, origin: 2))
                }
                if startsGroup(lastCol + 1) {
                    right.append(collapsedCandidate(colGroupStyles[lastCol + 1], .left, origin: 1))
                }
            }
            if lastCol == columnCount - 1 {
                right.append(collapsedCandidate(rowStyles[firstRow], .right, origin: 4))
                right.append(collapsedCandidate(groupStyles[firstRow], .right, origin: 3))
                right.append(collapsedCandidate(tableStyle, .right, origin: 0))
            }

            let wTop = resolveCollapsedEdge(top)
            let wBottom = resolveCollapsedEdge(bottom)
            let wLeft = resolveCollapsedEdge(left)
            let wRight = resolveCollapsedEdge(right)

            if firstRow == 0, let w = wTop, (outerTop?.width ?? -1) < w.width { outerTop = w }
            if lastRow == rowCount - 1, let w = wBottom, (outerBottom?.width ?? -1) < w.width { outerBottom = w }
            if firstCol == 0, let w = wLeft, (outerLeft?.width ?? -1) < w.width { outerLeft = w }
            if lastCol == columnCount - 1, let w = wRight, (outerRight?.width ?? -1) < w.width { outerRight = w }

            var border = CSSBorder()
            border.width = 0
            border.style = "none"
            border.color = .clear
            border.topWidth = collapsedHalf(wTop?.width ?? 0)
            border.bottomWidth = collapsedHalf(wBottom?.width ?? 0, end: true)
            border.leftWidth = collapsedHalf(wLeft?.width ?? 0)
            border.rightWidth = collapsedHalf(wRight?.width ?? 0, end: true)
            border.topStyle = wTop.map { $0.style == "double" ? "solid" : $0.style } ?? "none"
            border.bottomStyle = wBottom.map { $0.style == "double" ? "solid" : $0.style } ?? "none"
            border.leftStyle = wLeft.map { $0.style == "double" ? "solid" : $0.style } ?? "none"
            border.rightStyle = wRight.map { $0.style == "double" ? "solid" : $0.style } ?? "none"
            border.topColor = wTop?.color ?? .clear
            border.bottomColor = wBottom?.color ?? .clear
            border.leftColor = wLeft?.color ?? .clear
            border.rightColor = wRight?.color ?? .clear
            writeCollapsedBorder(cell.node.id, border)
        }

        // The table keeps the outer half of each outer collapsed border, and has
        // no padding at all in this model.
        var tableBorder = CSSBorder()
        tableBorder.width = 0
        tableBorder.style = "none"
        tableBorder.color = .clear
        tableBorder.topWidth = collapsedHalf(outerTop?.width ?? 0)
        tableBorder.bottomWidth = collapsedHalf(outerBottom?.width ?? 0, end: true)
        tableBorder.leftWidth = collapsedHalf(outerLeft?.width ?? 0)
        tableBorder.rightWidth = collapsedHalf(outerRight?.width ?? 0, end: true)
        tableBorder.topStyle = outerTop.map { $0.style == "double" ? "solid" : $0.style } ?? "none"
        tableBorder.bottomStyle = outerBottom.map { $0.style == "double" ? "solid" : $0.style } ?? "none"
        tableBorder.leftStyle = outerLeft.map { $0.style == "double" ? "solid" : $0.style } ?? "none"
        tableBorder.rightStyle = outerRight.map { $0.style == "double" ? "solid" : $0.style } ?? "none"
        tableBorder.topColor = outerTop?.color ?? .clear
        tableBorder.bottomColor = outerBottom?.color ?? .clear
        tableBorder.leftColor = outerLeft?.color ?? .clear
        tableBorder.rightColor = outerRight?.color ?? .clear
        writeCollapsedBorder(table.id, tableBorder, zeroPadding: true)

        // Rows and row groups never paint a border of their own here — whatever
        // they contributed is already in the cells' halves.
        var none = CSSBorder()
        none.width = 0
        none.style = "none"
        none.color = .clear
        none.topWidth = 0; none.bottomWidth = 0; none.leftWidth = 0; none.rightWidth = 0
        none.topStyle = "none"; none.bottomStyle = "none"; none.leftStyle = "none"; none.rightStyle = "none"
        for row in rowNodes { writeCollapsedBorder(row.id, none) }
        for groupID in Set(rowGroupOf.values.map { $0.id }) { writeCollapsedBorder(groupID, none) }
    }

    // MARK: - Structure

    /// The cell grid (HTML §4.9.12 "forming a table", CSS 2.2 §17.5): cells take the first free slot of their row;
    /// `colspan` 0 is 1 and caps at 1000; `rowspan` 0 spans to the end of the row group, and no rowspan reaches past
    /// its row group.
    func buildTableCellGrid(rowNodes: [HNode], rowGroupOf: [UUID: HNode]) -> [TableCell] {
        let rowCount = rowNodes.count
        // The last row index of the group each row belongs to (implicit rows
        // outside any group form groups of consecutive rows).
        var groupEnd = [Int](repeating: max(0, rowCount - 1), count: rowCount)
        var r = rowCount - 1
        while r >= 0 {
            let g = rowGroupOf[rowNodes[r].id]?.id
            if r + 1 < rowCount, rowGroupOf[rowNodes[r + 1].id]?.id == g {
                groupEnd[r] = groupEnd[r + 1]
            } else {
                groupEnd[r] = r
            }
            r -= 1
        }
        var cells: [TableCell] = []
        var occupied: Set<[Int]> = []
        for (rowIndex, row) in rowNodes.enumerated() {
            var col = 0
            for child in tableRowCellCandidates(row) {
                let cellStyle = styleMap[child.id]?.style ?? ResolvedStyle()
                if cellStyle.display == .none { continue }
                guard isTableCellBox(child, style: cellStyle) else { continue }
                while occupied.contains([rowIndex, col]) { col += 1 }
                let colSpan = min(1000, max(1, Self.htmlSpanAttribute(child.attributes["colspan"]) ?? 1))
                let rawRowSpan = min(65534, Self.htmlSpanAttribute(child.attributes["rowspan"]) ?? 1)
                let lastRow = groupEnd[rowIndex]
                let rowSpan = rawRowSpan == 0
                    ? lastRow - rowIndex + 1
                    : max(1, min(rawRowSpan, lastRow - rowIndex + 1))
                for r in rowIndex..<(rowIndex + rowSpan) {
                    for c in col..<(col + colSpan) { occupied.insert([r, c]) }
                }
                cells.append(TableCell(node: child, style: cellStyle, row: rowIndex,
                                       col: col, colSpan: colSpan, rowSpan: rowSpan))
                col += colSpan
            }
        }
        return cells
    }

    /// HTML "rules for parsing non-negative integers" (leading digits after
    /// white space); nil when there are none.
    static func htmlSpanAttribute(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = t.drop { $0 == "+" }.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return Int(digits.prefix(9))
    }

    /// Row indices whose row is `visibility: collapse` (CSS 2.2 §17.5.5; a
    /// collapsed row group's rows inherit it).
    func collapsedTableRows(_ rowNodes: [HNode]) -> Set<Int> {
        var out: Set<Int> = []
        for (i, row) in rowNodes.enumerated() where styleMap[row.id]?.style.visibility == .collapse {
            out.insert(i)
        }
        return out
    }

    /// Lays out the top (`bottom == false`) or bottom captions one under the
    /// other from `origin`, as wide as the table box; returns their height.
    /// Out of line so `layoutTable`'s recursive Debug frame does not grow.
    @inline(never)
    func layoutTableCaptions(_ captions: [HNode], bottom: Bool, width: CGFloat, origin: CGPoint,
                             depth: Int) -> CGFloat {
        var height: CGFloat = 0
        for caption in captions where (styleMap[caption.id]?.style.captionSideBottom == true) == bottom {
            let size = layoutNode(caption, availableWidth: width,
                                  parentContentOrigin: CGPoint(x: origin.x, y: origin.y + height),
                                  depth: depth + 1)
            height += size.height
        }
        return height
    }

    /// The widest caption min-content (border box plus fixed margins).
    func captionMinContentWidth(_ captions: [HNode], availableWidth: CGFloat, depth: Int) -> CGFloat {
        var widest: CGFloat = 0
        for caption in captions {
            let cs = styleMap[caption.id]?.style ?? ResolvedStyle()
            let cb = resolveBoxModel(style: cs, availableWidth: availableWidth)
            let w = measureMinContentWidth(caption, style: cs, depth: depth + 1)
            widest = max(widest, w + max(0, cb.marginLeft) + max(0, cb.marginRight))
        }
        return widest
    }

    /// One column slot of a table (CSS 2.2 §17.3, HTML §4.9.3-4.9.4): the
    /// `table-column` box that covers it, if any, and its column group.
    struct TableColumnSlot {
        let column: HNode?
        let group: HNode?
    }

    /// The column slots `<col>`/`<colgroup>` (or `display: table-column` /
    /// `table-column-group` boxes) define, in order: a column covers `span`
    /// slots; a column group without columns covers its own `span`.
    func tableColumnSlots(_ table: HNode, limit: Int) -> [TableColumnSlot] {
        var slots: [TableColumnSlot] = []
        func kind(_ node: HNode) -> String? {
            guard node.nodeType == .element, let s = styleMap[node.id]?.style, s.display != .none else { return nil }
            let cd = s.computedDisplayCSS
            return cd == "table-column" || cd == "table-column-group" ? cd : nil
        }
        func span(_ node: HNode) -> Int {
            guard node.tagName == "col" || node.tagName == "colgroup" else { return 1 }
            return min(1000, max(1, Self.htmlSpanAttribute(node.attributes["span"]) ?? 1))
        }
        for child in table.flatTreeChildren where slots.count < limit {
            switch kind(child) {
            case "table-column":
                for _ in 0..<span(child) where slots.count < limit {
                    slots.append(TableColumnSlot(column: child, group: nil))
                }
            case "table-column-group":
                let members = child.flatTreeChildren.filter { kind($0) == "table-column" }
                if members.isEmpty {
                    for _ in 0..<span(child) where slots.count < limit {
                        slots.append(TableColumnSlot(column: nil, group: child))
                    }
                }
                for col in members {
                    for _ in 0..<span(col) where slots.count < limit {
                        slots.append(TableColumnSlot(column: col, group: child))
                    }
                }
            default:
                continue
            }
        }
        return slots
    }

    private func collectTableRows(
        _ node: HNode,
        into rows: inout [HNode],
        groups: inout [UUID: HNode],
        captions: inout [HNode]
    ) {
        // CSS 2.2 §17.2.1 anonymous table.
        if let anonymous = anonymousTables[node.id] {
            rows = anonymous.rows
            groups = anonymous.groups
            captions = anonymous.captions
            return
        }
        // thead first, then tbody/implicit rows, then tfoot (HTML rendering order).
        var head: [HNode] = []
        var body: [HNode] = []
        var foot: [HNode] = []
        // §17.2.1 rules 2.1-2.3: consecutive children that are not proper table children — cells (`display: table` >
        // `display: table-cell` divs), and boxes that are not table parts at all (a `display: flex` `<tbody>`) — get
        // one anonymous row, whose non-cells are wrapped in anonymous cells.
        var pending: [HNode] = []
        func flushPending() {
            if let row = anonymousRowAround(pending, parent: node) { body.append(row) }
            pending = []
        }

        // CSS 2.2 §17.2: the first `table-header-group` renders first and the first `table-footer-group` last, whatever
        // their tag (`thead`/`tfoot` or a `display` value); any further ones are ordinary row groups in source order.
        // What a child is comes from `tableBoxDisplay` (the computed keyword, not the tag).
        var sawHeader = false
        var sawFooter = false

        for child in node.flatTreeChildren {
            guard let d = tableChildDisplay(child) else { continue }
            switch d {
            case .tableCaption:
                flushPending()
                captions.append(child)
            case .tableColumn, .tableColumnGroup:
                flushPending()
            case .tableRowGroup:
                flushPending()
                let kind = styleMap[child.id]?.style.computedDisplayCSS ?? "table-row-group"
                let rowsOfGroup = tableRowGroupRows(child, groups: &groups)
                if kind == "table-header-group", !sawHeader {
                    sawHeader = true
                    head.append(contentsOf: rowsOfGroup)
                } else if kind == "table-footer-group", !sawFooter {
                    sawFooter = true
                    foot.append(contentsOf: rowsOfGroup)
                } else {
                    body.append(contentsOf: rowsOfGroup)
                }
            case .tableRow:
                flushPending()
                body.append(child)
            default:
                pending.append(child)
            }
        }
        flushPending()
        rows = head + body + foot
    }

    /// What a child of a table box, row group or row takes part as: its `tableBoxDisplay`, `.inline` for text that is
    /// not collapsible white space, nil for what generates no box in the table (white space, comments, `display: none`,
    /// absolutely positioned boxes).
    func tableChildDisplay(_ child: HNode) -> CSSDisplay? {
        switch child.nodeType {
        case .element:
            guard let s = styleMap[child.id]?.style, s.display != .none, s.display != .contents else { return nil }
            if s.position == .absolute || s.position == .fixed { return nil }
            return tableBoxDisplay(s)
        case .text:
            return isHTMLWhitespaceOnly(child.textContent ?? "") ? nil : .inline
        default:
            return nil
        }
    }

    /// The rows of a row group: its row boxes, plus one anonymous row around each run of other children — cells
    /// directly in the group, or a `display: flex` `<tr>` (not a row: it goes in an anonymous cell).
    func tableRowGroupRows(_ group: HNode, groups: inout [UUID: HNode]) -> [HNode] {
        var out: [HNode] = []
        var pending: [HNode] = []
        func flush() {
            if let row = anonymousRowAround(pending, parent: group) {
                groups[row.id] = group
                out.append(row)
            }
            pending = []
        }
        for child in group.flatTreeChildren {
            guard let d = tableChildDisplay(child) else { continue }
            if d == .tableRow {
                flush()
                groups[child.id] = group
                out.append(child)
            } else if d == .tableColumn || d == .tableColumnGroup || d == .tableCaption {
                flush()
            } else {
                pending.append(child)
            }
        }
        flush()
        return out
    }

    // MARK: - Column sizing

    /// Width declared by `<colgroup>`/`<col>` for each column, from the CSS
    /// `width` property or the legacy `width=` attribute.
    ///
    /// Every slot a `<col span>` covers gets the column's whole width (WebKit; it used to be divided by the span); a
    /// childless `<colgroup span>` gives its width to each of its slots; a column with an `auto` width takes its
    /// group's; and a `display: table-column` box counts like a `<col>`. The `width` attribute reaches the style as a
    /// presentational hint.
    func declaredColumnWidths(_ table: HNode, columnCount: Int, available: CGFloat) -> [CGFloat?] {
        var widths = [CGFloat?](repeating: nil, count: columnCount)
        guard columnCount > 0 else { return widths }
        func declared(_ node: HNode?) -> CGFloat? {
            guard let node, let s = styleMap[node.id]?.style else { return nil }
            return resolveWidth(style: s, availableWidth: available)
        }
        for (index, slot) in tableColumnSlots(table, limit: columnCount).enumerated() {
            widths[index] = declared(slot.column) ?? declared(slot.group)
        }
        return widths
    }

    // The automatic and fixed column algorithms are in `CSSTableSizing.swift`.
}

extension CSSLayoutEngine {

    /// The width a table takes in `availableWidth` (margin box): the same used width `layoutTable` gives it (so a
    /// nested table or a table as a flex item measured too narrow). 0 for a table without cells.
    func tableIntrinsicWidth(_ node: HNode, style: ResolvedStyle,
                             availableWidth: CGFloat, depth: Int) -> CGFloat {
        guard depth < maxDepth, let sizing = tableSizingForIntrinsic(node, depth: depth) else { return 0 }
        let tableStyle = styleMap[node.id]?.style ?? style
        let box = resolveBoxModel(style: tableStyle, availableWidth: availableWidth)
        let width = tableUsedBorderBoxWidth(node, style: tableStyle, box: box,
                                            availableWidth: availableWidth, sizing: sizing)
        return width + box.marginLeft + box.marginRight
    }

    /// The column records of a table measured from outside `layoutTable`
    /// (intrinsic contributions): the same cell grid, with the collapsed
    /// borders applied, so both paths read the same numbers. nil when the
    /// table has no cells.
    @inline(never)
    func tableSizingForIntrinsic(_ node: HNode, depth: Int) -> TableSizing? {
        guard depth < maxDepth else { return nil }
        if let cached = tableSizingCache[node.id] { return cached }
        guard let grid = tableGridForIntrinsic(node) else { return nil }
        return tableSizing(node, style: styleMap[node.id]?.style ?? ResolvedStyle(), cells: grid.cells,
                           captions: grid.captions, columnCount: grid.columnCount, depth: depth)
    }

    struct TableGridSnapshot {
        let rowNodes: [HNode]
        let captions: [HNode]
        let cells: [TableCell]
        let columnCount: Int
    }

    /// Step 1 of `layoutTable` for the intrinsic measurers (with the
    /// collapsed borders applied). nil when the table has no cells.
    func tableGridForIntrinsic(_ node: HNode) -> TableGridSnapshot? {
        var rowNodes: [HNode] = []
        var rowGroupOf: [UUID: HNode] = [:]
        var captions: [HNode] = []
        collectTableRows(node, into: &rowNodes, groups: &rowGroupOf, captions: &captions)
        var cells = buildTableCellGrid(rowNodes: rowNodes, rowGroupOf: rowGroupOf)
        guard !cells.isEmpty else { return nil }
        let columnCount = cells.reduce(1) { max($0, $1.col + $1.colSpan) }
        if styleMap[node.id]?.style.borderCollapse == true {
            applyCollapsedBorders(table: node, cells: cells, rowNodes: rowNodes,
                                  rowGroupOf: rowGroupOf, columnCount: columnCount)
            cells = cells.map {
                TableCell(node: $0.node, style: styleMap[$0.node.id]?.style ?? $0.style,
                          row: $0.row, col: $0.col, colSpan: $0.colSpan, rowSpan: $0.rowSpan)
            }
        }
        return TableGridSnapshot(rowNodes: rowNodes, captions: captions, cells: cells, columnCount: columnCount)
    }
}

/// A table cell's width constraints, set aside while the table lays the cell out
/// at its column width (CSS 2.2 §17.5.2; `layoutTable` step 4).
struct TableCellWidthConstraints {
    let width: CGFloat?, widthPercent: CGFloat?, widthCalcExpr: String?, widthSizing: CSSIntrinsicSize?
    let minWidth: CGFloat?, minWidthPercent: CGFloat?, minWidthCalcExpr: String?, minWidthSizing: CSSIntrinsicSize?
    let maxWidth: CGFloat?, maxWidthPercent: CGFloat?, maxWidthCalcExpr: String?, maxWidthSizing: CSSIntrinsicSize?
    init(_ s: ResolvedStyle) {
        width = s.width; widthPercent = s.widthPercent; widthCalcExpr = s.widthCalcExpr; widthSizing = s.widthSizing
        minWidth = s.minWidth; minWidthPercent = s.minWidthPercent; minWidthCalcExpr = s.minWidthCalcExpr
        minWidthSizing = s.minWidthSizing
        maxWidth = s.maxWidth; maxWidthPercent = s.maxWidthPercent; maxWidthCalcExpr = s.maxWidthCalcExpr
        maxWidthSizing = s.maxWidthSizing
    }
    func restore(into boxed: BoxedStyle) {
        boxed.style.width = width; boxed.style.widthPercent = widthPercent
        boxed.style.widthCalcExpr = widthCalcExpr; boxed.style.widthSizing = widthSizing
        boxed.style.minWidth = minWidth; boxed.style.minWidthPercent = minWidthPercent
        boxed.style.minWidthCalcExpr = minWidthCalcExpr; boxed.style.minWidthSizing = minWidthSizing
        boxed.style.maxWidth = maxWidth; boxed.style.maxWidthPercent = maxWidthPercent
        boxed.style.maxWidthCalcExpr = maxWidthCalcExpr; boxed.style.maxWidthSizing = maxWidthSizing
    }
}
