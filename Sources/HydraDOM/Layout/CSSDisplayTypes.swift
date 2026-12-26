import Foundation
import CoreGraphics
import CoreText
import UIKit

// MARK: - Display types
//
// CSS Display 3 §2 outer/inner display types that the block, flex, grid and
// table layouts do not cover on their own:
//  * inline-level flex / grid / table containers (05-10): atomic inlines whose
//    inner layout is flex/grid/table, shrink-to-fit with unrounded intrinsic
//    widths
//  * CSS 2.2 §17.2.1 anonymous table objects around table-internal boxes whose
//    parent is not the matching table box (05-9).
// Everything here is out of line so the recursive layout frames do not grow.

extension CSSLayoutEngine {

    /// CSS 2.2 §10.3.5 shrink-to-fit, as the *margin-box* width to hand to a
    /// layout function that fills its available width:
    /// `min(max(min-content, available), max-content)`, clamped by
    /// `min-width`/`max-width`, measured unrounded (WebKit keeps 1/64 px; the
    /// `measureIntrinsicSize` path ceils — d20a was 19 against 18.02). `nil`
    /// when the box has a definite `width`, which needs no shrinking.
    @inline(never)
    func shrinkToFitMarginBoxWidth(_ node: HNode, style: ResolvedStyle,
                                   availableWidth: CGFloat, depth: Int) -> CGFloat? {
        guard resolveWidth(style: style, availableWidth: availableWidth) == nil else { return nil }
        let box = resolveBoxModel(style: style, availableWidth: availableWidth)
        let edgesH = box.borderLeft + box.paddingLeft + box.paddingRight + box.borderRight
        let available = max(0, availableWidth - box.marginLeft - box.marginRight - edgesH)
        let preferredMinimum = max(0, measureMinContentWidth(
            node, style: style, depth: depth, ignoringSpecifiedWidth: true) - edgesH)
        let preferred = max(preferredMinimum, measureMaxContentWidth(
            node, style: style, depth: depth, ignoringSpecifiedWidth: true) - edgesH)
        var w = min(max(preferredMinimum, available), preferred)
        var minW = resolveMinWidth(style: style, availableWidth: availableWidth)
        var maxW = resolveMaxWidth(style: style, availableWidth: availableWidth)
        if style.boxSizing == .borderBox {
            if minW > 0 { minW = max(0, minW - edgesH) }
            if maxW < .greatestFiniteMagnitude { maxW = max(0, maxW - edgesH) }
        }
        w = clampDimension(w, min: minW, max: maxW)
        guard w.isFinite else { return nil }
        return w + edgesH + box.marginLeft + box.marginRight
    }

    /// Display 3 §2.1: `inline-flex`, `inline-grid` and `inline-table` are
    /// inline-level (they sit on a line box as one atomic box, like
    /// `inline-block`) with a flex / grid / table formatting context inside.
    /// Called by `layoutInlineBlock`, which the inline formatter runs for every
    /// atomic inline.
    @inline(never)
    func layoutAtomicInlineContainer(_ node: HNode, availableWidth: CGFloat,
                                     parentContentOrigin: CGPoint, depth: Int) -> CGSize {
        // Read here, not passed in: a `ResolvedStyle` argument is a copy in
        // the caller's (recursive) Debug frame.
        let style = styleMap[node.id]?.style ?? ResolvedStyle()
        if style.display == .inlineTable {
            return layoutTable(node, style: style, availableWidth: availableWidth,
                               parentContentOrigin: parentContentOrigin, depth: depth)
        }
        let outer = shrinkToFitMarginBoxWidth(node, style: style, availableWidth: availableWidth,
                                              depth: depth) ?? availableWidth
        if style.display == .inlineGrid {
            return layoutGridContainer(node, style: style, availableWidth: outer,
                                       parentContentOrigin: parentContentOrigin, depth: depth)
        }
        return layoutFlexContainer(node, style: style, availableWidth: outer,
                                   parentContentOrigin: parentContentOrigin, depth: depth)
    }

    /// True for an element whose `display` is `none`. Out of line: reading a
    /// field through `BoxedStyle.style` copies the whole `ResolvedStyle` into
    /// the caller's Debug frame.
    @inline(never)
    func isDisplayNoneElement(_ node: HNode) -> Bool {
        node.nodeType == .element && styleMap[node.id]?.style.display == CSSDisplay.none
    }

    // MARK: `-webkit-center` (UA-sheet queue)

    /// True when `node` is an in-flow block-level child of a block container
    /// whose `text-align` is `-webkit-center`: WebKit centres such a child in
    /// the containing block even with non-auto margins.
    func isWebkitCentredBlockChild(_ node: HNode, style: ResolvedStyle) -> Bool {
        guard let parent = node.parent, let ps = styleMap[parent.id]?.style, ps.textAlignWebkitCenter,
              ps.textAlign == .center else {
            return false
        }
        switch ps.display {
        case .block, .listItem, .inlineBlock, .tableCell, .tableCaption: break
        default: return false
        }
        switch style.display {
        case .block, .listItem, .table: break
        default: return false
        }
        return style.position != .absolute && style.position != .fixed && !style.isFloatingBox
    }

    // MARK: Lists 3 §3.1 outside markers (05-6)

    /// Places every `list-style-position: outside` marker box (they are out of
    /// flow, so nothing else moves): WebKit's `RenderListMarker` geometry with
    /// `offset = ⌊2a/3⌋` (`a` = the marker font's integer ascent) —
    ///  * text: right edge `offset/2` left of the item's content box, on the
    ///    first line's baseline (the rect is the text's content area);
    ///  * a bullet box: `offset + 8` left of the content box, bottom on the
    ///    baseline, `a` tall (the renderer draws the bullet inside it);
    ///  * an image: 7 px (`cMarkerPadding`) left of the content box, bottom on
    ///    the baseline.
    /// Paint only; the rect is published in `results` for the marker node (and
    /// its text/image child) like any generated box.
    @inline(never)
    func placeOutsideListMarkers() {
        let markers = PseudoElementStore.shared.outsideMarkerNodes()
        guard !markers.isEmpty, let measurer = textMeasurer as? CoreTextMeasurer else { return }
        for marker in markers {
            guard let item = marker.parent, let itemRect = results[item.id],
                  let itemStyle = styleMap[item.id]?.style,
                  let ms = styleMap[marker.id]?.style else { continue }
            let box = resolveBoxModel(style: itemStyle, availableWidth: itemRect.width)
            let contentLeft = itemRect.minX + box.borderLeft + box.paddingLeft
            let contentTop = itemRect.minY + box.borderTop + box.paddingTop
            let font = measurer.buildFont(style: ms, size: ms.fontSize ?? 16) as CTFont
            let ascent = CTFontGetAscent(font)
            let a = ascent.rounded() + FontMetrics.webKitAscentAdjustment(font)
            let offset = floor(a * 2 / 3)
            let baseline = firstLineBaseline(of: item, style: itemStyle, contentTop: contentTop,
                                             measurer: measurer)
            var rect: CGRect
            if let image = marker.flatTreeChildren.first(where: { $0.nodeType == .element }) {
                let iStyle = styleMap[image.id]?.style
                let w = iStyle?.width ?? 0, h = iStyle?.height ?? 0
                rect = CGRect(x: contentLeft - w - CSSListMarkerPass.markerPadding, y: baseline - h,
                              width: w, height: h)
                results[image.id] = rect
            } else if marker.flatTreeChildren.isEmpty {
                let w = ms.width ?? 0
                rect = CGRect(x: contentLeft - offset - CSSListMarkerPass.markerPadding - 1,
                              y: baseline - a, width: w, height: a)
            } else {
                let w = measureMaxContentWidth(marker, style: ms, depth: 1, ignoringSpecifiedWidth: true)
                let top = baseline - ceil(ascent)
                let h = ceil(ascent) + ceil(CTFontGetDescent(font))
                rect = CGRect(x: contentLeft - w - floor(offset / 2), y: top, width: w, height: h)
                for child in marker.flatTreeChildren { results[child.id] = rect }
            }
            results[marker.id] = rect
        }
    }

    /// The baseline of `item`'s first line box, in layout coordinates: the
    /// first text or atomic inline in its flow (descending into in-flow
    /// blocks, not into floats, out-of-flow or atomic boxes), else the strut
    /// of an empty first line at the content top.
    private func firstLineBaseline(of item: HNode, style: ResolvedStyle, contentTop: CGFloat,
                                   measurer: CoreTextMeasurer) -> CGFloat {
        firstLineBaselineIfAny(of: item, style: style, contentTop: contentTop, measurer: measurer)
            ?? strutBaseline(style, top: contentTop, measurer: measurer)
    }

    private func strutBaseline(_ s: ResolvedStyle, top: CGFloat, measurer: CoreTextMeasurer) -> CGFloat {
        let f = measurer.buildFont(style: s, size: s.fontSize ?? 16)
        let asc = FontMetrics.contentAscent(f as CTFont), desc = FontMetrics.contentDescent(f as CTFont)
        let lh = s.lineHeight ?? CoreTextMeasurer.normalLineHeight(f)
        return top + (lh - (asc + desc)) / 2 + asc
    }

    /// Flexbox 1 §8.5 / Grid 2 §11.8: an `inline-flex` / `inline-grid` box sits on the line by its *first* baseline
    /// (its first item's), where an inline-block uses its last line. Distance from the margin-box top, or nil when it
    /// has no baseline.
    @inline(never)
    func firstBaselineOfAtomicContainer(_ node: HNode, style: ResolvedStyle, boxTop: CGFloat) -> CGFloat? {
        guard let measurer = textMeasurer as? CoreTextMeasurer,
              let b = firstLineBaselineIfAny(of: node, style: style, contentTop: boxTop, measurer: measurer)
        else { return nil }
        return b - boxTop
    }

    private func firstLineBaselineIfAny(of item: HNode, style: ResolvedStyle, contentTop: CGFloat,
                                        measurer: CoreTextMeasurer) -> CGFloat? {
        var stack: [HNode] = Array(PseudoElementStore.shared.flowChildren(of: item).reversed())
        var guardCount = 0
        while let current = stack.popLast() {
            guardCount += 1
            if guardCount > 4000 { break }
            switch current.nodeType {
            case .text:
                guard let t = current.textContent, !t.allSatisfy({ $0.isWhitespace }) else { continue }
                if let frag = fragmentRects[current.id]?.first, let off = inlineLineBaselines[current.id] {
                    return frag.minY + off
                }
                if let r = results[current.id], let owner = current.parent,
                   let ownerStyle = styleMap[owner.id]?.style {
                    return strutBaseline(ownerStyle, top: r.minY, measurer: measurer)
                }
                return strutBaseline(style, top: contentTop, measurer: measurer)
            case .element:
                guard let tag = current.tagName, !CSSLayoutEngine.skipTags.contains(tag),
                      let s = styleMap[current.id]?.style else { continue }
                if s.display == .none || s.isFloatingBox || s.position == .absolute || s.position == .fixed {
                    continue
                }
                if CSSLayoutEngine.replacedElements.contains(tag) {
                    if let r = results[current.id] { return r.maxY }
                    continue
                }
                // A flex/grid item (blockified, Display 3 §2.7 — an `inline-block` item is a
                // block container, not an atomic inline) gives the container its baseline:
                // the item's own first baseline, else one synthesized from its border-box
                // bottom (Flexbox 1 §8.5, Grid 2 §11.8) — never a later item's.
                if isFlexOrGridItem(current) {
                    let top = results[current.id]?.minY ?? contentTop
                    if let b = firstLineBaselineIfAny(of: current, style: s, contentTop: top,
                                                      measurer: measurer) { return b }
                    if let r = results[current.id] { return r.maxY }
                    continue
                }
                if s.display.isAtomicInlineLevel {
                    if let r = results[current.id] { return r.maxY }
                    continue
                }
                for child in PseudoElementStore.shared.flowChildren(of: current).reversed() {
                    stack.append(child)
                }
            default:
                continue
            }
        }
        return nil
    }

    /// True when the node's box parent (skipping `display: contents`) is a flex or
    /// grid container, i.e. the node is a blockified flex/grid item (Display 3 §2.7).
    func isFlexOrGridItem(_ node: HNode) -> Bool {
        var ancestor = node.parent
        while let a = ancestor {
            guard let boxed = styleMap[a.id] else { return false }
            switch boxed.style.display {
            case .contents: ancestor = a.parent
            case .flex, .inlineFlex, .grid, .inlineGrid: return true
            default: return false
            }
        }
        return false
    }

    /// The first baseline of a block-level flex / grid container (Flexbox 1 §8.5,
    /// Grid 2 §11.8: its first item's first baseline), in layout coordinates, or nil.
    /// WebKit's inline-block baseline (`RenderBlock::inlineBlockBaseline`) takes a
    /// flex/grid child's *first* baseline even when it looks for the last line box.
    @inline(never)
    func firstBaselineOfBlockLevelContainer(_ node: HNode, style: ResolvedStyle) -> CGFloat? {
        guard let measurer = textMeasurer as? CoreTextMeasurer else { return nil }
        let top = results[node.id]?.minY ?? 0
        let box = resolveBoxModel(style: style, availableWidth: results[node.id]?.width ?? 0)
        return firstLineBaselineIfAny(of: node, style: style,
                                      contentTop: top + box.borderTop + box.paddingTop, measurer: measurer)
    }

    // MARK: CSS 2.2 §17.2.1 anonymous table objects (05-9)

    /// The children of a row box that can be its cells: the cells of an
    /// anonymous row, else the row's element children.
    func tableRowCellCandidates(_ row: HNode) -> [HNode] {
        if !anonymousRowCells.isEmpty, let cells = anonymousRowCells[row.id] { return cells }
        let children = PseudoElementStore.shared.flowChildren(of: row)
        // Fast path: nothing but cells (and ignorable white space / comments).
        var needsAnonymousCell = false
        for child in children {
            switch child.nodeType {
            case .element:
                let s = styleMap[child.id]?.style ?? ResolvedStyle()
                if s.display == .none || isTableCellBox(child, style: s) { continue }
                needsAnonymousCell = true
            case .text:
                if !isHTMLWhitespaceOnly(child.textContent ?? "") { needsAnonymousCell = true }
            default:
                continue
            }
            if needsAnonymousCell { break }
        }
        if !needsAnonymousCell { return children.filter { $0.nodeType == .element } }
        return rowCellsWithAnonymousCells(row, children: children)
    }

    /// CSS 2.2 §17.2.1 rule 2.2: every run of consecutive children of a row that are not cells is wrapped in an
    /// anonymous `table-cell`; a run of nothing but white space (and comments, and boxes that generate nothing) is
    /// dropped (rule 1.4). The anonymous cell is a synthetic node whose `children` are the run (their `parent` stays
    /// the row) and whose style inherits from the row.
    @inline(never)
    private func rowCellsWithAnonymousCells(_ row: HNode, children: [HNode]) -> [HNode] {
        let rowStyle = styleMap[row.id]?.style ?? ResolvedStyle()
        var out: [HNode] = []
        var run: [HNode] = []
        func flushRun() {
            defer { run = [] }
            let significant = run.contains { node in
                switch node.nodeType {
                case .text: return !isHTMLWhitespaceOnly(node.textContent ?? "")
                case .element: return styleMap[node.id]?.style.display != CSSDisplay.none
                default: return false
                }
            }
            guard significant, let first = run.first else { return }
            let cell = anonymousBox("cell", first: first)
            cell.setParentLink(row)
            cell.setChildrenLink(run)
            var style = ResolvedStyle()
            StyleResolver.inheritProperties(from: rowStyle, to: &style)
            style.display = .tableCell
            style.computedDisplay = "table-cell"
            if let boxed = styleMap[cell.id] { boxed.style = style } else { styleMap[cell.id] = BoxedStyle(style) }
            out.append(cell)
        }
        for child in children {
            if child.nodeType == .element {
                let s = styleMap[child.id]?.style ?? ResolvedStyle()
                if s.display != .none, isTableCellBox(child, style: s) {
                    flushRun()
                    out.append(child)
                    continue
                }
            }
            run.append(child)
        }
        flushRun()
        return out
    }

    /// A synthetic node standing for an anonymous box. It is never inserted in
    /// the document (nothing walks it but the table algorithm), and its id is
    /// stable across layout passes so `results` keys do not churn.
    private func anonymousBox(_ kind: String, first: HNode) -> HNode {
        let key = kind + first.id.uuidString
        if let node = anonymousBoxCache[key] { return node }
        let node = HNode.element(tag: "-rn-anonymous-" + kind, attributes: [:], preserveCase: true)
        node.setParentLink(first.parent)
        anonymousBoxCache[key] = node
        return node
    }

    /// §17.2.1 rule 2.1: an anonymous `table-row` around consecutive cells.
    func anonymousRow(for first: HNode, cells: [HNode]) -> HNode {
        let row = anonymousBox("row", first: first)
        anonymousRowCells[row.id] = cells
        return row
    }

    /// §17.2.1 rules 2.1-2.3: one anonymous `table-row` around a run of children of a table or row group that are not
    /// rows — cells, and boxes that are no table part at all (a `display: flex` `<tbody>` or `<tr>`, a `display: block`
    /// `<td>`…), each run of the latter in an anonymous cell. The row's style inherits from `parent` (so its anonymous
    /// cells inherit the table's font, colour, alignment). nil when the run generates nothing.
    func anonymousRowAround(_ run: [HNode], parent: HNode) -> HNode? {
        guard let first = run.first else { return nil }
        let row = anonymousBox("row", first: first)
        var style = ResolvedStyle()
        if let ps = styleMap[parent.id]?.style { StyleResolver.inheritProperties(from: ps, to: &style) }
        style.display = .tableRow
        style.computedDisplay = "table-row"
        if let boxed = styleMap[row.id] { boxed.style = style } else { styleMap[row.id] = BoxedStyle(style) }
        let allCells = run.allSatisfy { node in
            node.nodeType == .element && (styleMap[node.id]?.style).map { isTableCellBox(node, style: $0) } == true
        }
        let cells = allCells ? run : rowCellsWithAnonymousCells(row, children: run)
        guard !cells.isEmpty else { return nil }
        anonymousRowCells[row.id] = cells
        return row
    }

    /// The anonymous box's style: a table with every non-inherited property at
    /// its initial value and the table-inherited ones (`border-spacing`,
    /// `border-collapse`) from the parent.
    private func anonymousTableStyle(parent: HNode?) -> ResolvedStyle {
        var style = ResolvedStyle()
        if let parent, let p = styleMap[parent.id]?.style {
            // Every inherited property: colour, font, text alignment reach the anonymous rows and cells from here.
            StyleResolver.inheritProperties(from: p, to: &style)
        }
        style.display = .table
        style.computedDisplay = "table"
        if let parent, let p = styleMap[parent.id]?.style {
            style.borderCollapse = p.borderCollapse
            style.borderSpacingX = p.borderSpacingX
            style.borderSpacingY = p.borderSpacingY
            style.fontSize = p.fontSize
            style.lineHeight = p.lineHeight
        }
        return style
    }

    /// True when `node`'s parent is a table box, row group or row (or an anonymous box): that box's table lays `node`
    /// out, wrapping it in the anonymous row/cell §17.2.1 asks for (`collectTableRows`, `tableRowGroupRows`,
    /// `tableRowCellCandidates`), so no anonymous table is generated here (so a `<tbody>` flex item — a block — is not
    /// a row group).
    private func hasTableStructureParent(_ node: HNode) -> Bool {
        guard let parent = node.parent else { return false }
        if parent.tagName?.hasPrefix("-rn-anonymous-") == true { return true }
        guard let ps = styleMap[parent.id]?.style else { return false }
        switch tableBoxDisplay(ps) {
        case .table, .inlineTable, .tableRowGroup, .tableRow: return true
        default: return false
        }
    }

    /// One box of a run of table-internal siblings (§17.2.1 rule 2.2/2.3):
    /// in flow, not floated, internal `display`.
    private func isOrphanSequenceMember(_ node: HNode) -> Bool {
        guard node.nodeType == .element, let s = styleMap[node.id]?.style else { return false }
        guard tableBoxDisplay(s).isInternalTable else { return false }
        return !s.isFloatingBox && s.position != .absolute && s.position != .fixed
    }

    /// Nodes that may sit between two members without ending the run: white
    /// space (rule 1.4/1.5 treats it as `display: none`), comments and boxes
    /// that generate nothing.
    private func isOrphanSequenceFiller(_ node: HNode) -> Bool {
        switch node.nodeType {
        case .comment: return true
        case .text: return isHTMLWhitespaceOnly(node.textContent ?? "")
        case .element: return styleMap[node.id]?.style.display == CSSDisplay.none
        default: return false
        }
    }

    /// The table-internal display of an HTML table part laid out as a `.block` box on its UA keyword
    /// (`tableBoxDisplay`), nil for every other box — `layoutElement` routes those parts through
    /// `layoutInternalTableBox`. Out of line: no `ResolvedStyle` copy on the recursion path.
    @inline(never)
    func htmlTablePartDisplay(_ boxed: BoxedStyle?) -> CSSDisplay? {
        guard let boxed, boxed.style.computedDisplay?.hasPrefix("table-") == true else { return nil }
        let d = tableBoxDisplay(boxed.style)
        return d.isInternalTable ? d : nil
    }

    /// `layoutElement`'s table-internal case, out of line so the recursive
    /// frame does not grow: the anonymous wrapper when one applies, else the
    /// box as a block container.
    @inline(never)
    func layoutInternalTableBox(_ node: HNode, boxed: BoxedStyle?, display: CSSDisplay,
                                availableWidth: CGFloat, parentContentOrigin: CGPoint, depth: Int) -> CGSize {
        if let size = layoutOrphanTableBox(node, display: display, availableWidth: availableWidth,
                                           parentContentOrigin: parentContentOrigin, depth: depth) {
            return size
        }
        return layoutBlockContainer(node, boxed: boxed, availableWidth: availableWidth,
                                    parentContentOrigin: parentContentOrigin, depth: depth)
    }

    /// Where a table-internal box stands with respect to an anonymous table
    /// (CSS 2.2 §17.2.1).
    enum OrphanTableRun {
        /// No anonymous table: a table/row group/row parent lays it out, a
        /// member of an anonymous table being laid out or measured, a parent
        /// that is not a block container, or not table-internal at all.
        case none
        /// A later member of a run: the first member stands for the table.
        case laterMember
        /// The first member: the anonymous table, its members, their parent.
        case table(HNode, members: [HNode], parent: HNode)
    }

    /// CSS 2.2 §17.2.1: a table-internal box whose parent is not a table box, row group or row is wrapped, with its
    /// consecutive table-internal siblings, in an anonymous table (rows around consecutive cells first; row groups
    /// bring their rows, header before body before footer). Flex and grid items are blockified instead; an inline
    /// parent needs an `inline-table` (the IFC's atomic path). Shared by the layout below and the intrinsic measurers.
    /// The table's style is registered in `styleMap` (collapsed borders and the measurers read it there).
    @inline(never)
    func orphanAnonymousTable(for node: HNode) -> OrphanTableRun {
        if anonymousTableMembers.contains(node.id) { return .none }
        guard let parent = node.parent else { return .none }
        guard isOrphanSequenceMember(node) else { return .none }
        if hasTableStructureParent(node) { return .none }
        let parentDisplay = styleMap[parent.id]?.style.display ?? .block
        switch parentDisplay {
        case .block, .listItem, .inlineBlock, .tableCell, .tableCaption: break
        default:
            // The document node itself has no style entry and is a block.
            guard parent.nodeType == .document || parent.nodeType == .documentFragment else { return .none }
        }

        // The run of consecutive table-internal siblings this box belongs to.
        let siblings = PseudoElementStore.shared.flowChildren(of: parent)
        guard let index = siblings.firstIndex(where: { $0 == node }) else { return .none }
        var i = index - 1
        while i >= 0 {
            let sib = siblings[i]
            if isOrphanSequenceMember(sib) { return .laterMember }
            if !isOrphanSequenceFiller(sib) { break }
            i -= 1
        }
        var members: [HNode] = []
        var j = index
        while j < siblings.count {
            let sib = siblings[j]
            if isOrphanSequenceMember(sib) { members.append(sib) } else if !isOrphanSequenceFiller(sib) { break }
            j += 1
        }

        // Rows: consecutive cells get an anonymous row; row groups bring their rows. `tableBoxDisplay`: the HTML
        // `<tr>`/`<td>`/ `<tbody>` in a block (a `<tbody>` flex item, a `display: block` `<table>`).
        var structure = AnonymousTableStructure()
        var head: [HNode] = []
        var body: [HNode] = []
        var foot: [HNode] = []
        var sawHeader = false
        var sawFooter = false
        var pendingCells: [HNode] = []
        func flushCells() {
            if let row = anonymousRowAround(pendingCells, parent: parent) { body.append(row) }
            pendingCells = []
        }
        for member in members {
            let s = styleMap[member.id]?.style ?? ResolvedStyle()
            switch tableBoxDisplay(s) {
            case .tableCell:
                pendingCells.append(member)
            case .tableRow:
                flushCells()
                body.append(member)
            case .tableRowGroup:
                flushCells()
                let rows = tableRowGroupRows(member, groups: &structure.groups)
                let kind = s.computedDisplayCSS
                if kind == "table-header-group", !sawHeader {
                    sawHeader = true
                    head.append(contentsOf: rows)
                } else if kind == "table-footer-group", !sawFooter {
                    sawFooter = true
                    foot.append(contentsOf: rows)
                } else {
                    body.append(contentsOf: rows)
                }
            case .tableCaption:
                flushCells()
                structure.captions.append(member)
            default:
                flushCells()
            }
        }
        flushCells()
        structure.rows = head + body + foot

        let table = anonymousBox("table", first: node)
        anonymousTables[table.id] = structure
        let style = anonymousTableStyle(parent: parent)
        if let boxed = styleMap[table.id] { boxed.style = style } else { styleMap[table.id] = BoxedStyle(style) }
        return .table(table, members: members, parent: parent)
    }

    /// Lays out the anonymous table of `orphanAnonymousTable`: the first
    /// member returns the table's size, the others zero (they were placed
    /// with it); nil when no anonymous table applies.
    @inline(never)
    func layoutOrphanTableBox(_ node: HNode, display: CSSDisplay, availableWidth: CGFloat,
                              parentContentOrigin: CGPoint, depth: Int) -> CGSize? {
        // On the layout recursion path: no `ResolvedStyle` temporaries or
        // closures here beyond the one argument (Debug frame).
        guard let table = beginOrphanTable(for: node) else {
            return anonymousTableMembers.contains(node.id) || !isOrphanLaterMember(node) ? nil : .zero
        }
        guard let boxed = styleMap[table.id] else { endOrphanTable(table); return .zero }
        let size = layoutTable(table, style: boxed.style, availableWidth: availableWidth,
                               parentContentOrigin: parentContentOrigin, depth: depth)
        endOrphanTable(table)
        return size
    }

    /// The anonymous table `node` starts (its members marked as being laid
    /// out or measured, so they are not wrapped again), nil otherwise.
    @inline(never)
    func beginOrphanTable(for node: HNode) -> HNode? {
        guard case .table(let table, let members, _) = orphanAnonymousTable(for: node) else { return nil }
        for member in members { anonymousTableMembers.insert(member.id) }
        orphanTableMembers[table.id] = members
        return table
    }

    @inline(never)
    func endOrphanTable(_ table: HNode) {
        for member in orphanTableMembers[table.id] ?? [] { anonymousTableMembers.remove(member.id) }
    }

    /// A later member of an orphan run (its first member stands for the table).
    @inline(never)
    func isOrphanLaterMember(_ node: HNode) -> Bool {
        if case .laterMember = orphanAnonymousTable(for: node) { return true }
        return false
    }

    /// `relayoutBlockChildren` (a flex item's block children moved to their final place) for a member of an orphan run:
    /// the run is one box, its anonymous table — the first member moves every member by the table's offset and advances
    /// the cursor by the table's height; a later member moves nothing. Stacking the members at their own heights
    /// dropped the border-spacing between rows. nil when `child` is no such member; else the vertical move applied.
    @inline(never)
    func replayOrphanTableRun(_ child: HNode, contentOrigin: CGPoint, oldContentOriginX: CGFloat,
                              cursorY: inout CGFloat, shiftOutOfFlow: Bool) -> CGFloat? {
        guard child.nodeType == .element, let boxed = styleMap[child.id],
              boxed.style.display.isInternalTable || boxed.style.computedDisplay?.hasPrefix("table-") == true
        else { return nil }
        switch orphanAnonymousTable(for: child) {
        case .none:
            return nil
        case .laterMember:
            return 0
        case .table(let table, let members, _):
            guard let oldRect = results[table.id] else { return 0 }
            let dx = contentOrigin.x + (oldRect.origin.x - oldContentOriginX) - oldRect.origin.x
            let dy = contentOrigin.y + cursorY - oldRect.origin.y
            if abs(dx) > 0.1 || abs(dy) > 0.1 {
                offsetSubtree(table, dx: dx, dy: dy)
                for member in members {
                    if shiftOutOfFlow {
                        offsetSubtree(member, dx: dx, dy: dy)
                    } else {
                        offsetSubtreeKeepingOutsideOutOfFlow(member, dx: dx, dy: dy, absCB: false, fixedCB: false)
                    }
                }
            }
            cursorY += oldRect.height
            return dy
        }
    }

    /// The intrinsic measurers' view of a table-internal box outside a table: the first member of a run contributes its
    /// anonymous table's min/max-content widths, a later member nothing. nil for any other box. The quick test keeps it
    /// cheap on the measurers' hot path.
    @inline(never)
    func orphanTableContribution(_ node: HNode, depth: Int) -> (min: CGFloat, max: CGFloat)? {
        guard node.nodeType == .element, let boxed = styleMap[node.id],
              boxed.style.display.isInternalTable || boxed.style.computedDisplay?.hasPrefix("table-") == true
        else { return nil }
        guard let table = beginOrphanTable(for: node) else {
            return anonymousTableMembers.contains(node.id) || !isOrphanLaterMember(node) ? nil : (0, 0)
        }
        let contribution = tableIntrinsicContributions(table, depth: depth) ?? (0, 0)
        endOrphanTable(table)
        return contribution
    }

    /// `measureIntrinsicSize` of a table-internal box outside a table: the
    /// anonymous table's margin box at `availableWidth` for the first member
    /// of a run, zero for the others, nil for any other box.
    @inline(never)
    func orphanTableMeasuredSize(_ node: HNode, availableWidth: CGFloat, depth: Int) -> CGSize? {
        guard node.nodeType == .element, let boxed = styleMap[node.id],
              boxed.style.display.isInternalTable || boxed.style.computedDisplay?.hasPrefix("table-") == true
        else { return nil }
        guard let table = beginOrphanTable(for: node) else {
            return anonymousTableMembers.contains(node.id) || !isOrphanLaterMember(node) ? nil : .zero
        }
        guard let boxed = styleMap[table.id] else { endOrphanTable(table); return .zero }
        let width = tableIntrinsicWidth(table, style: boxed.style, availableWidth: availableWidth, depth: depth)
        let height = tableIntrinsicHeight(table, availableWidth: availableWidth, depth: depth) ?? 0
        endOrphanTable(table)
        return CGSize(width: width, height: height)
    }
}

/// The boxes of one anonymous table: its rows (real or anonymous), the row group of each grouped row, and its captions.
struct AnonymousTableStructure {
    var rows: [HNode] = []
    var groups: [UUID: HNode] = [:]
    var captions: [HNode] = []
}

// MARK: split inline boxes

// `SplitInlineClientRects` moved to Style/SplitInlineClientRects.swift (Foundation-only store
// read by JS/CSSOMViewGeometry, which the boot harness compiles without Layout/).

