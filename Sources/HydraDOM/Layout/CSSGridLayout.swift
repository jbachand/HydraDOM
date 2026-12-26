import Foundation
import CoreGraphics

// MARK: - CSS Grid layout
//
// Md bugs #49 and #90.
//
// Order of operations follows CSS Grid §7-§12:
//   1-2. the explicit/implicit grid and item placement (`buildGrid`,
//        Layout/CSSGridPlacement.swift),
//   3. §12 column sizing + `justify-content` (`gridSizeColumns`),
//   4. every item laid out once in its column area at its used width,
//   5. §12 row sizing from those heights, the container height, `align-content`,
//   6. block-axis self-alignment, auto margins, baselines, relative offsets. Steps 3-6 live in
//   Layout/CSSGridItems.swift and the §12 algorithm in Layout/CSSGridTrackSizing.swift.

extension CSSLayoutEngine {

    struct GridItemBox {
        let node: HNode
        let style: ResolvedStyle
        var colStart: Int?
        var colSpan: Int
        var rowStart: Int?
        var rowSpan: Int
        var placedRow: Int = 0
        var placedCol: Int = 0
    }

    func layoutGridContainer(
        _ node: HNode,
        style: ResolvedStyle,
        availableWidth: CGFloat,
        parentContentOrigin: CGPoint,
        depth: Int
    ) -> CGSize {
        // A stretched grid item / flex item hands down its definite height (Box Align 3 §6.1, Sizing 3 §5.2
        // stretch-fit); consume it here so it never leaks into a nested container.
        let crossOverride = stretchedCrossOverride
        stretchedCrossOverride = nil
        let box = resolveBoxModel(style: style, availableWidth: availableWidth)
        let fitWidth = max(0, availableWidth - box.marginLeft - box.marginRight
            - box.borderLeft - box.borderRight - box.paddingLeft - box.paddingRight)
        let contentWidth = box.hasDeclaredWidth
            ? box.contentWidth
            : max(box.minContentWidth, min(box.contentWidth, fitWidth))
        let contentOrigin = CGPoint(
            x: parentContentOrigin.x + box.marginLeft + box.borderLeft + box.paddingLeft,
            y: parentContentOrigin.y + box.marginTop + box.borderTop + box.paddingTop
        )

        // Percentage gaps resolve against the content box in their own axis.
        let definiteHeight = definiteContentHeight(style: style, box: box,
                                                   contentWidth: crossOverride == nil ? contentWidth : nil,
                                                   forPercentages: false) ?? crossOverride
        let ownColumnGap = style.usedColumnGap(percentBase: contentWidth)
        let ownRowGap = style.usedRowGap(percentBase: definiteHeight)

        // ---- 1-2. the explicit + implicit grid and item placement (§7, §8) ---- `buildGrid`
        // (Layout/CSSGridPlacement.swift). Track sizing reads the items' margins/paddings before they are laid out:
        // resolve their width-dependent used values first (§8.4, Sizing 3).
        resolveWidthDependentValues(ofChildren: PseudoElementStore.shared.flowChildren(of: node),
                                    containingWidth: contentWidth, depth: depth + 1)
        var absoluteChildren: [(HNode, ResolvedStyle, CGPoint)] = []
        let absQueueMark = deferredAbsolutes.count
        let grid = buildGrid(node, style: style, box: box, contentWidth: contentWidth,
                             definiteHeight: definiteHeight, columnGap: ownColumnGap, rowGap: ownRowGap,
                             staticPosition: contentOrigin, absoluteChildren: &absoluteChildren)

        let savedPercentBase = percentHeightBase
        percentHeightBase = definiteHeight

        // ---- 3. §12 column sizing + justify-content (§11.1) ------------------- `Layout/CSSGridTrackSizing.swift`.
        let run = GridLayoutRun()
        gridSizeColumns(grid, run: run, style: style, contentWidth: contentWidth, depth: depth)
        // §9: subgrid items take these tracks.
        if grid.items.contains(where: { $0.style.isColumnSubgrid || $0.style.isRowSubgrid }) {
            gridPrepareSubgrids(grid, columns: run.columns, columnGap: grid.columnGap,
                                rowSizes: resolveRowTracks(grid.rowTracks), rowGap: grid.rowGap)
        }

        // ---- 4. lay every item out in its column area (§11.3 inline axis) ----
        gridLayoutItemsInColumns(grid, run: run, style: style, contentOrigin: contentOrigin, depth: depth)

        // ---- 5. §12 row sizing, the container height, align-content ----------
        let clampedHeight = gridSizeRows(grid, run: run, style: style, box: box,
                                         definiteHeight: definiteHeight, crossOverride: crossOverride)
        // Grid 2 §6.1: percentage heights against the now sized grid areas.
        gridRelayoutAreaPercentItems(grid, run: run, contentOrigin: contentOrigin, depth: depth)

        // ---- 6. align every item in its area (§11.2-§11.5) --------------------
        gridAlignItemsInAreas(grid, run: run, style: style, contentOrigin: contentOrigin,
                              contentWidth: contentWidth, depth: depth)

        percentHeightBase = savedPercentBase

        // ---- container box ----------------------------------------------------
        let frame = CGRect(
            x: parentContentOrigin.x + box.marginLeft,
            y: parentContentOrigin.y + box.marginTop,
            width: box.borderLeft + box.paddingLeft + contentWidth + box.paddingRight + box.borderRight,
            height: box.borderTop + box.paddingTop + clampedHeight + box.paddingBottom + box.borderBottom
        )
        results[node.id] = frame
        // CSSOM resolved value of `grid-template-*` (Grid 2 §7.2.6): the used track sizes with their line names.
        GridUsedTracks.record(node.id, GridUsedTracks.Entry(
            borderBox: frame.size,
            columns: gridUsedAxis(grid.columns, sizes: run.columns),
            rows: gridUsedAxis(grid.rows, sizes: run.rows)))

        applyRelativeOffset(node: node, style: style, availableWidth: availableWidth)
        noteStickyBox(node, style: style)

        // §10.1/§10.2: abspos children against their grid areas.
        placeGridAbsoluteChildren(
            absoluteChildren, grid: grid, style: style, box: box,
            frame: results[node.id] ?? frame,
            columns: run.columns, columnLead: run.columnLead, columnStep: run.columnStep,
            rowTops: run.rowTops(), rowHeights: run.rows,
            queueMark: absQueueMark, node: node, depth: depth + 1
        )

        return CGSize(width: box.marginLeft + frame.width + box.marginRight,
                      height: box.marginTop + frame.height + box.marginBottom)
    }

    /// One axis of the resolved `grid-template-*` value: every track of the
    /// final grid — implicit ones before and after the explicit grid, the
    /// explicit ones with collapsed `auto-fit` tracks back in as 0 — and the
    /// template's names on the explicit lines (implicit lines carry none).
    /// nil when the sizes do not line up with the plan.
    @inline(never)
    func gridUsedAxis(_ plan: GridAxisPlan, sizes: [CGFloat]) -> GridUsedTracks.Axis? {
        guard sizes.count == plan.count else { return nil }
        if plan.subgridSizes != nil {
            return GridUsedTracks.Axis(sizes: sizes, names: [], isSubgrid: true)
        }
        let collapsed = Set(plan.collapsedExplicit)
        let explicitCount = plan.explicitCount + collapsed.count
        var out: [CGFloat] = Array(sizes.prefix(plan.before))
        var cursor = plan.before
        for k in 0..<explicitCount {
            if collapsed.contains(k) { out.append(0); continue }
            out.append(sizes[cursor]); cursor += 1
        }
        out.append(contentsOf: sizes[cursor...])
        var names = [[String]](repeating: [], count: plan.before)
        for k in 0...explicitCount { names.append(k < plan.authoredNames.count ? plan.authoredNames[k] : []) }
        while names.count < out.count + 1 { names.append([]) }
        return GridUsedTracks.Axis(sizes: out, names: names, isSubgrid: false)
    }

    // MARK: - Item collection

    /// Blockifies one grid item in place (CSS Display §2.7). The style box is a
    /// reference type shared with the renderer, which is what makes the change
    /// stick for `layoutNode` *and* for painting.
    private func blockifyItem(_ child: HNode) {
        guard child.nodeType == .element, let boxed = styleMap[child.id] else { return }
        switch boxed.style.display {
        case .inline, .inlineBlock: boxed.style.display = .block
        case .inlineFlex: boxed.style.display = .flex
        case .inlineGrid: boxed.style.display = .grid
        case .inlineTable: boxed.style.display = .table
        default: break
        }
    }

    /// The in-flow grid items in order-modified document order, each with its
    /// definite lines resolved against the explicit grid (§8.3; `colStart`/
    /// `rowStart` relative to explicit line 1, nil = auto). Abspos children go
    /// to `absoluteChildren` with the static position.
    func collectGridItems(
        _ node: HNode,
        style: ResolvedStyle,
        columns: GridAxisPlan,
        rows: GridAxisPlan,
        staticPosition: CGPoint,
        absoluteChildren: inout [(HNode, ResolvedStyle, CGPoint)]
    ) -> [GridItemBox] {
        var items: [GridItemBox] = []

        let sorted = PseudoElementStore.shared.flowChildren(of: node)
            .filter { child in
                guard child.nodeType == .element else { return child.nodeType == .text }
                let s = styleMap[child.id]?.style ?? ResolvedStyle()
                return s.display != .none
            }
            .sorted { lhs, rhs in
                (styleMap[lhs.id]?.style.order ?? 0) < (styleMap[rhs.id]?.style.order ?? 0)
            }

        func collect(_ nodes: [HNode]) {
            for child in nodes {
                // CSS Display §2.7: a grid item's `display` is *blockified*
                // (`inline`/`inline-block` -> `block`, `inline-flex` -> `flex`, …).
                // Without this an `<span style="display:inline-block">` grid item
                // shrink-wrapped its text instead of stretching to fill its track
                // (`justify-self`'s initial `stretch`), which is cases 226b/236b.
                blockifyItem(child)
                let childStyle = styleMap[child.id]?.style ?? ResolvedStyle()
                if childStyle.display == .none { continue }
                if childStyle.position == .absolute || childStyle.position == .fixed {
                    // Static position (used when neither inset is specified) is the
                    // grid's content origin, not the document origin — `.zero` put
                    // every auto-positioned abspos grid child at (0, 0).
                    absoluteChildren.append((child, childStyle, staticPosition))
                    continue
                }
                if childStyle.display == .contents { collect(child.flatTreeChildren); continue }
                if child.nodeType == .comment { continue }
                if child.nodeType == .text, isHTMLWhitespaceOnly(child.textContent ?? "") { continue }

                let f = childStyle.gridFields
                let col = gridResolveAxis(start: f.columnStart, end: f.columnEnd, plan: columns)
                let row = gridResolveAxis(start: f.rowStart, end: f.rowEnd, plan: rows)
                items.append(GridItemBox(
                    node: child, style: childStyle,
                    colStart: col.start, colSpan: col.span,
                    rowStart: row.start, rowSpan: row.span
                ))
            }
        }
        collect(sorted)
        return items
    }

    /// Turns a `grid-template-areas` name matrix into per-name rectangles.
    func gridAreaRects(_ areas: [[String]]) -> [String: (row: Int, col: Int, rowSpan: Int, colSpan: Int)] {
        var out: [String: (row: Int, col: Int, rowSpan: Int, colSpan: Int)] = [:]
        for (r, row) in areas.enumerated() {
            for (c, name) in row.enumerated() {
                guard name != "." && !name.isEmpty else { continue }
                if var existing = out[name] {
                    let endRow = max(existing.row + existing.rowSpan, r + 1)
                    let endCol = max(existing.col + existing.colSpan, c + 1)
                    existing.row = min(existing.row, r)
                    existing.col = min(existing.col, c)
                    existing.rowSpan = endRow - existing.row
                    existing.colSpan = endCol - existing.col
                    out[name] = existing
                } else {
                    out[name] = (row: r, col: c, rowSpan: 1, colSpan: 1)
                }
            }
        }
        return out
    }

    // MARK: - Placement
    // §8.5 auto-placement and the implicit grid: `gridAutoPlace` in Layout/CSSGridPlacement.swift.

    // MARK: - Track sizing
    // §12: `gridSizeTracks` in Layout/CSSGridTrackSizing.swift; the per-axis drivers are in Layout/CSSGridItems.swift.

    /// Definite row sizes of the final row track list (explicit rows from
    /// `grid-template-rows`, implicit ones from `grid-auto-rows`, percentages
    /// already resolved). `nil` = size from content.
    func resolveRowTracks(_ tracks: [CSSGridTrack]) -> [CGFloat?] {
        tracks.map { track -> CGFloat? in
            switch track {
            case .fixed(let px): return px
            case .auto, .contentSized: return nil
            case .fractional: return nil          // resolved later against free space
            case .minmax(let minPx, let maxBound):
                if case .fixed(let maxPx) = maxBound { return max(minPx, maxPx) }
                return nil                        // floor applied by the caller
            }
        }
    }
}

/// The used tracks of every grid container as the last grid layout sized them, for the CSSOM resolved value of
/// `grid-template-columns` / `-rows` (Grid 2 §7.2.6: each track's used size in px, line names in brackets, implicit
/// tracks included). `ComputedStyleSerializer` reads it through `BoxContext.gridTracks` and uses it only when
/// `borderBox` still matches the box it serialises (an intrinsic measuring pass lays the grid out at other sizes).
/// Layout runs on its own threads, hence the lock; bounded like `FlexItemUsedMargins`.
enum GridUsedTracks {
    /// perf sweep (PerfTrace summary): live entries.
    static var perfCount: Int { lock.lock(); defer { lock.unlock() }; return store.count }
    struct Axis: Sendable, Equatable {
        var sizes: [CGFloat]
        /// `sizes.count + 1` entries (empty for a subgridded axis).
        var names: [[String]]
        /// A subgridded axis (§9): serialised as `subgrid` + its own names.
        var isSubgrid: Bool
    }
    struct Entry: Sendable, Equatable {
        var borderBox: CGSize
        var columns: Axis?
        var rows: Axis?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var store: [UUID: Entry] = [:]

    static func record(_ id: UUID, _ entry: Entry) {
        lock.lock()
        if store.count > 50_000 { store.removeAll(keepingCapacity: false) }
        store[id] = entry
        lock.unlock()
    }

    static func entry(of id: UUID) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return store[id]
    }
}
