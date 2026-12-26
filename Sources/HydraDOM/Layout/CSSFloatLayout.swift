import Foundation
import CoreGraphics

// MARK: - Floats (CSS 2.2 §9.5, §9.5.1, §9.5.2, §10.3.5, §10.6.7)
//
// A float is taken out of the normal flow and shifted to the left or right edge of its containing block, where it stays
// inside the *block formatting context* (BFC) it belongs to: every in-flow line box in that BFC is shortened beside it,
// every block that establishes its own BFC is narrowed or pushed below it, and `clear` moves a box below it. The float
// list is therefore owned by the BFC root, not by the float's parent — a float inside a plain `<div>` still shortens
// the lines of the `<div>`'s next sibling.
//
// `CSSFloatContext` is that per-BFC list. Everything in it is in the layout
// engine's absolute coordinate space (the same space `results` uses), which is
// sound because a BFC root lays its whole subtree out in one pass at one
// origin; a root that is laid out at a provisional origin and shifted later
// (a flex item, an inline-block, an abspos box) owns its own context, so the
// shift moves its floats together with everything that was placed against
// them.

extension ResolvedStyle {
    /// `display: flow-root` (Display 3 §2.3): a block container that always
    /// establishes a new block formatting context. Its layout display is
    /// `.block` (outer `block`, inner `flow`) — every "is this a block box"
    /// test in the engine is right for it as is — and the keyword is kept in
    /// `computedDisplay`, which is what makes it a real computed value.
    var isFlowRoot: Bool { computedDisplay == "flow-root" }

    /// A box that is actually floated: `float` applies, i.e. the box is not
    /// absolutely positioned (CSS 2.2 §9.7: `float` computes to `none` then).
    var isFloatingBox: Bool {
        cssFloat != .none && position != .absolute && position != .fixed
    }
}

/// The float list of one block formatting context.
nonisolated final class CSSFloatContext {
    struct Placed {
        /// Margin box, absolute coordinates.
        let rect: CGRect
        let side: CSSFloat
    }

    private(set) var floats: [Placed] = []
    /// CSS 2.2 §9.5.1 rules 5/6: the outer top of a float may not be higher
    /// than the outer top of any float generated earlier in the source.
    private(set) var lastFloatTop: CGFloat = -.greatestFiniteMagnitude

    var isEmpty: Bool { floats.isEmpty }

    /// Rolls the list back to an earlier state (a box laid out twice).
    func snapshot() -> (count: Int, lastTop: CGFloat) { (floats.count, lastFloatTop) }
    func restore(_ mark: (count: Int, lastTop: CGFloat)) {
        if floats.count > mark.count { floats.removeLast(floats.count - mark.count) }
        lastFloatTop = mark.lastTop
    }

    /// True when some float extends below `y` and overlaps the horizontal
    /// range `[left, right)` — the cheap test for "can this line box or block
    /// be affected at all".
    func hasFloats(below y: CGFloat, left: CGFloat, right: CGFloat) -> Bool {
        for f in floats where f.rect.maxY > y + 0.001 && f.rect.height > 0 {
            if f.rect.minX < right && f.rect.maxX > left { return true }
            // A left float that ends left of `left` or a right float that
            // starts right of `right` cannot narrow the range.
        }
        return false
    }

    @inline(__always)
    private func intersects(_ f: Placed, y: CGFloat, height: CGFloat) -> Bool {
        guard f.rect.height > 0 else { return false }
        // A zero-height query is the single line at `y`: a float starting
        // exactly at `y` covers it.
        let bottom = height > 0.001 ? y + height - 0.001 : y + 0.001
        return f.rect.maxY > y + 0.001 && f.rect.minY < bottom
    }

    /// The horizontal band left free by the floats that intersect the vertical
    /// range `[y, y + height)`, starting from the containing block's
    /// `[left, right]`. A query with `height == 0` asks about the single line
    /// at `y`.
    func band(y: CGFloat, height: CGFloat, left: CGFloat, right: CGFloat) -> (left: CGFloat, right: CGFloat) {
        var l = left
        var r = right
        for f in floats where intersects(f, y: y, height: height) {
            if f.side == .left {
                l = max(l, f.rect.maxX)
            } else {
                r = min(r, f.rect.minX)
            }
        }
        return (l, r)
    }

    /// True when some float intersects `[y, y + height)` and narrows
    /// `[left, right]`.
    func narrows(y: CGFloat, height: CGFloat, left: CGFloat, right: CGFloat) -> Bool {
        let b = band(y: y, height: height, left: left, right: right)
        return b.left > left + 0.001 || b.right < right - 0.001
    }

    /// The nearest float bottom strictly below `y`: the next vertical position
    /// at which the band can widen.
    func nextFloatBottom(after y: CGFloat) -> CGFloat? {
        var best: CGFloat?
        for f in floats where f.rect.height > 0 && f.rect.maxY > y + 0.001 {
            best = best.map { min($0, f.rect.maxY) } ?? f.rect.maxY
        }
        return best
    }

    /// CSS 2.2 §9.5.2: the bottom outer edge of the lowest float `clear`
    /// has to clear, or nil when there is none.
    func clearanceEdge(_ clear: CSSClear) -> CGFloat? {
        var edge: CGFloat?
        for f in floats {
            let relevant: Bool
            switch clear {
            case .none: relevant = false
            case .left: relevant = f.side == .left
            case .right: relevant = f.side == .right
            case .both: relevant = true
            }
            guard relevant else { continue }
            edge = edge.map { max($0, f.rect.maxY) } ?? f.rect.maxY
        }
        return edge
    }

    /// CSS 2.2 §10.6.7: the bottom margin edge of the lowest float, for the
    /// auto height of the BFC root.
    var lowestFloatBottom: CGFloat? {
        floats.map(\.rect.maxY).max()
    }

    /// CSS 2.2 §9.5.1: place a float whose margin box is `size` inside the
    /// containing block `[left, right]`, no higher than `minY` (rules 4 and 6
    /// — the top of the containing block, or of the line box / block box the
    /// float follows), and as high and then as far left/right as possible
    /// (rules 8/9) without overlapping an earlier float's margin box (rules
    /// 1-3, 7). Returns the margin box origin.
    @discardableResult
    func place(size: CGSize, side: CSSFloat, clear: CSSClear,
               left: CGFloat, right: CGFloat, minY: CGFloat) -> CGPoint {
        var y = max(minY, lastFloatTop)                         // rule 5
        if clear != .none, let edge = clearanceEdge(clear) { y = max(y, edge) }
        var x: CGFloat = side == .left ? left : right - size.width
        for _ in 0..<4096 {
            let b = band(y: y, height: size.height, left: left, right: right)
            let narrowed = b.left > left + 0.001 || b.right < right - 0.001
            // Rule 7: a float wider than its containing block is placed at
            // the edge anyway when nothing else is beside it.
            if !narrowed || size.width <= b.right - b.left + 0.01 {
                x = side == .left ? b.left : b.right - size.width
                break
            }
            guard let next = nextFloatBottom(after: y) else {
                x = side == .left ? b.left : b.right - size.width
                break
            }
            y = next
        }
        lastFloatTop = y
        floats.append(Placed(rect: CGRect(x: x, y: y, width: size.width, height: size.height), side: side))
        return CGPoint(x: x, y: y)
    }
}

// MARK: - Engine integration

extension CSSLayoutEngine {

    /// A box whose float list is its own: the root of a block formatting
    /// context (CSS 2.2 §9.4.1, Display 3 §2.3) — plus the document and the
    /// root element, which establish the initial one.
    func isFloatContextRoot(_ node: HNode) -> Bool {
        switch node.nodeType {
        case .document, .documentFragment: return true
        case .element: break
        default: return false
        }
        if node.tagName == "html" || node.parent == nil { return true }
        guard let s = styleMap[node.id]?.style else { return false }
        if s.isFlowRoot { return true }
        // §9.4.1: table cells and captions establish a BFC. Asked through `tableBoxDisplay`, not `display`: a UA
        // `<td>`/`<th>`/`<caption>` is a `.block` layout box that only reports its `table-cell` keyword, so `display ==
        // .tableCell` missed every HTML cell — their floats went into the enclosing BFC (all cells are laid out at the
        // row-group's top, so the floats of one column stacked side by side) and the cell's auto height ignored them (a
        // page's `img.player-img` rows).
        switch tableBoxDisplay(s) {
        case .tableCell, .tableCaption: return true
        default: break
        }
        return establishesBFC(node, style: s, styleMap: styleMap)
    }

    /// The float list of the BFC that `container`'s *content* belongs to —
    /// `container`'s own when it is a BFC root, otherwise the nearest
    /// ancestor root's. Created on demand (a root that is being laid out has
    /// already installed a fresh one).
    func floatContext(forContainer container: HNode) -> CSSFloatContext {
        var current: HNode? = container
        var guardCount = 0
        while let n = current, guardCount < 256 {
            guardCount += 1
            if isFloatContextRoot(n) {
                if let ctx = floatContexts[n.id] { return ctx }
                let ctx = CSSFloatContext()
                floatContexts[n.id] = ctx
                return ctx
            }
            current = n.parent
        }
        let ctx = CSSFloatContext()
        floatContexts[container.id] = ctx
        return ctx
    }

    /// Installs a fresh float list for a BFC root that is about to lay out its
    /// content. Returns the previous one so re-entrant layout of the same root
    /// can restore it.
    func beginFloatContext(_ root: HNode) -> CSSFloatContext? {
        let previous = floatContexts[root.id]
        floatContexts[root.id] = CSSFloatContext()
        return previous
    }

    /// CSS 2.2 §10.6.7: the content height of a BFC root with `height: auto`
    /// grows to the bottom margin edge of its lowest float. Returns the new
    /// content height and restores the previous list.
    func endFloatContext(_ root: HNode, previous: CSSFloatContext?,
                         contentTop: CGFloat, contentHeight: CGFloat) -> CGFloat {
        var height = contentHeight
        if let ctx = floatContexts[root.id], let bottom = ctx.lowestFloatBottom {
            height = max(height, bottom - contentTop)
        }
        floatContexts[root.id] = previous
        return height
    }

    /// `node` is a float that float layout applies to — read through the
    /// boxed style, so callers on the recursion path copy no `ResolvedStyle`.
    @inline(never)
    func isFloatingNode(_ node: HNode) -> Bool {
        guard node.nodeType == .element, let b = styleMap[node.id],
              b.style.cssFloat != .none else { return false }
        return floatApplies(node, style: b.style)
    }

    /// True when float layout applies to `node` in its parent: `float` is
    /// ignored on flex/grid items (Flexbox §4, Grid §6) and on internal table
    /// boxes that sit inside a table.
    func floatApplies(_ node: HNode, style: ResolvedStyle) -> Bool {
        guard style.isFloatingBox else { return false }
        if let parent = node.parent, let ps = styleMap[parent.id]?.style {
            switch ps.display {
            case .flex, .inlineFlex, .grid, .inlineGrid: return false
            case .table, .inlineTable, .tableRow, .tableRowGroup: return false
            default: break
            }
        }
        return true
    }

    /// CSS 2.2 §10.3.5: the used content width of a float with `width: auto`
    /// is shrink-to-fit, `min(max(preferred minimum, available), preferred)`,
    /// then clamped by `min-width`/`max-width` (§10.4). `nil` when the width is
    /// not auto (or the box sizes itself, like an inline-block or a table).
    func floatShrinkToFitContentWidth(_ node: HNode, style: ResolvedStyle,
                                      containingWidth: CGFloat, depth: Int) -> CGFloat? {
        guard resolveWidth(style: style, availableWidth: containingWidth) == nil else { return nil }
        switch style.display {
        case .block, .listItem, .inline, .flex, .grid: break
        default: return nil
        }
        if isEmptyReplacedElement(node) { return nil }
        let box = resolveBoxModel(style: style, availableWidth: containingWidth)
        let edges = box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight
        let preferredMinimum = max(0, measureMinContentWidth(
            node, style: style, depth: depth, ignoringSpecifiedWidth: true) - edges)
        let preferred = max(preferredMinimum, measureMaxContentWidth(
            node, style: style, depth: depth, ignoringSpecifiedWidth: true) - edges)
        let available = max(0, containingWidth - box.marginLeft - box.marginRight - edges)
        var width = min(max(preferredMinimum, available), preferred)
        var minW = resolveMinWidth(style: style, availableWidth: containingWidth)
        var maxW = resolveMaxWidth(style: style, availableWidth: containingWidth)
        if style.boxSizing == .borderBox {
            if minW > 0 { minW = max(0, minW - edges) }
            if maxW < .greatestFiniteMagnitude { maxW = max(0, maxW - edges) }
        }
        width = clampDimension(width, min: minW, max: maxW)
        return width
    }

    /// Lays a float out at a provisional origin (`cbLeft`, `provisionalY`) —
    /// a float is a BFC root, so nothing inside it depends on where it ends up
    /// — and returns its margin box size.
    @inline(never)
    func layoutFloatBoxProvisionally(_ node: HNode, boxed: BoxedStyle,
                                     cbLeft: CGFloat, containingWidth: CGFloat,
                                     provisionalY: CGFloat, depth: Int) -> CGSize {
        floatLayoutInProgress.insert(node.id)
        defer { floatLayoutInProgress.remove(node.id) }
        let available = floatAvailableWidth(node, boxed: boxed, containingWidth: containingWidth,
                                            depth: depth)
        defer { shrinkToFitContentWidth.removeValue(forKey: node.id) }
        return layoutElement(node, availableWidth: available,
                             parentContentOrigin: CGPoint(x: cbLeft, y: provisionalY),
                             depth: depth)
    }

    /// The `availableWidth` a float is laid out with, recording its
    /// shrink-to-fit content width for `layoutBlockContainer` (§10.3.5).
    @inline(never)
    private func floatAvailableWidth(_ node: HNode, boxed: BoxedStyle,
                                     containingWidth: CGFloat, depth: Int) -> CGFloat {
        let style = boxed.style
        var available = containingWidth
        if let stf = floatShrinkToFitContentWidth(node, style: style,
                                                  containingWidth: containingWidth, depth: depth) {
            switch style.display {
            case .block, .listItem, .inline:
                // The block container reads it instead of filling the line, so
                // percentages keep resolving against the real containing block.
                shrinkToFitContentWidth[node.id] = stf
            default:
                // Flex/grid containers fill their `availableWidth`; hand them
                // the outer shrink-to-fit width.
                let box = resolveBoxModel(style: style, availableWidth: containingWidth)
                available = stf + box.paddingLeft + box.paddingRight + box.borderLeft
                    + box.borderRight + box.marginLeft + box.marginRight
            }
        }
        return available
    }

    /// Moves a provisionally laid-out float (and everything under it, plus
    /// the static positions of abspos descendants still waiting for their
    /// containing block) by `(dx, dy)`.
    func shiftFloatBox(_ node: HNode, dx: CGFloat, dy: CGFloat, absRange: Range<Int>) {
        guard abs(dx) > 0.001 || abs(dy) > 0.001 else { return }
        offsetSubtree(node, dx: dx, dy: dy)
        let upper = min(absRange.upperBound, deferredAbsolutes.count)
        if absRange.lowerBound < upper {
            for i in absRange.lowerBound..<upper {
                let p = deferredAbsolutes[i]
                deferredAbsolutes[i] = PendingAbsolute(
                    node: p.node, style: p.style,
                    staticOrigin: CGPoint(x: p.staticOrigin.x + dx, y: p.staticOrigin.y + dy),
                    depth: p.depth)
            }
        }
    }

    /// A float met in block flow: its containing block is the parent's
    /// content box (`cbLeft`, `containingWidth`), and its top may not be above
    /// `minY`, the current position in the flow (§9.5.1 rules 4 and 6).
    @inline(never)
    func layoutFloatInFlow(_ node: HNode, boxed: BoxedStyle, cbLeft: CGFloat,
                           containingWidth: CGFloat, minY: CGFloat, depth: Int) {
        let ctx = floatContext(forContainer: node.parent ?? node)
        let absMark = deferredAbsolutes.count
        let size = layoutFloatBoxProvisionally(node, boxed: boxed, cbLeft: cbLeft,
                                               containingWidth: containingWidth,
                                               provisionalY: minY, depth: depth)
        let right = cbLeft + (containingWidth.isFinite ? containingWidth : size.width)
        let origin = ctx.place(size: size, side: boxed.style.cssFloat, clear: boxed.style.clear,
                               left: cbLeft, right: right, minY: minY)
        shiftFloatBox(node, dx: origin.x - cbLeft, dy: origin.y - minY,
                      absRange: absMark..<deferredAbsolutes.count)
    }

    /// §8.3.1: margins do not collapse through clearance. When the chain of
    /// first in-flow descendants whose top margins adjoin `block`'s holds a box
    /// with `clear` that got clearance (in the layout just done), that box's
    /// margins (and the rest of the chain below it) are not part of `block`'s
    /// top margin set — the static collapse offset assumed they were. Returns
    /// the correction to the flow cursor (0 when nothing is cut).
    func clearanceTopCutDelta(_ block: HNode, style: ResolvedStyle,
                              pending: AdjoiningMargins) -> CGFloat {
        var kept = AdjoiningMargins(style.margin.top)
        var current = block
        var currentStyle = style
        for _ in 0..<12 {
            guard topMarginAdjoinsFirstChild(current, style: currentStyle, styleMap: styleMap) else { return 0 }
            var next: (HNode, ResolvedStyle)?
            scan: for child in marginCollapseChildren(current.flatTreeChildren, styleMap: styleMap) {
                switch marginCollapseItem(child, fromEnd: false, styleMap: styleMap) {
                case .skip:
                    continue
                case .stop:
                    return 0
                case .block(let c, let cs, _):
                    // Laid out just now: did it get clearance?
                    if cs.clear != .none, (clearanceByNode[c.id] ?? 0) > 0.001 {
                        let full = topMarginSet(block, style: style, styleMap: styleMap)
                        return pending.union(kept).value - pending.union(full).value
                    }
                    if isEmptyCollapsibleBlock(c, style: cs, styleMap: styleMap) {
                        kept = kept.union(selfCollapsingMargins(c, style: cs, styleMap: styleMap))
                        continue
                    }
                    next = (c, cs)
                    break scan
                }
            }
            guard let (c, cs) = next else { return 0 }
            kept = kept.union(AdjoiningMargins(cs.margin.top))
            current = c
            currentStyle = cs
        }
        return 0
    }

    // MARK: Block flow hooks (kept out of line: `layoutBlockContainer` and
    // `layoutElement` are on the recursion path, and in Debug every
    // materialised `ResolvedStyle` there costs its whole size on each level of
    // the 8 MB layout thread's stack)

    /// Per block container: what the flow loop needs to know about floats.
    nonisolated final class FlowFloatState {
        let owner: HNode
        let ownsContext: Bool
        let previousContext: CSSFloatContext?
        let parentTopAdjoins: Bool
        /// Margin set adjoining the next in-flow box (§8.3.1).
        var pending = AdjoiningMargins()
        /// Set after a box whose last child's margins clearance kept inside:
        /// the next box's static offset assumed they had escaped.
        var bottomCut: (old: AdjoiningMargins, new: AdjoiningMargins)?
        var seenInFlowBox = false
        // Snapshot taken before an in-flow child is laid out.
        var floatMark: (count: Int, lastTop: CGFloat) = (0, 0)
        var queueMarks: (Int, Int, Int) = (0, 0, 0)
        /// The child being laid out a second time after a clearance cut.
        var redone: HNode?
        /// Where the current in-flow child is laid out (float avoidance).
        var childX: CGFloat = 0
        var childWidth: CGFloat = 0
        init(owner: HNode, ownsContext: Bool, previousContext: CSSFloatContext?, parentTopAdjoins: Bool) {
            self.owner = owner
            self.ownsContext = ownsContext
            self.previousContext = previousContext
            self.parentTopAdjoins = parentTopAdjoins
        }
    }

    @inline(never)
    func beginFlowFloats(_ node: HNode, boxed: BoxedStyle?, isDocumentEdgeBox: Bool) -> FlowFloatState {
        let owns = isFloatContextRoot(node)
        let previous = owns ? beginFloatContext(node) : nil
        var adjoins = false
        if !isDocumentEdgeBox, let b = boxed {
            adjoins = topMarginAdjoinsFirstChild(node, style: b.style, styleMap: styleMap)
        }
        return FlowFloatState(owner: node, ownsContext: owns, previousContext: previous,
                              parentTopAdjoins: adjoins)
    }

    /// Before an in-flow `.block` child is laid out: clearance and float
    /// avoidance (§9.5, §9.5.2), plus the correction a preceding clearance cut
    /// needs. Returns the extra advance and the (x, width) to lay it out with.
    @inline(never)
    func flowBeforeBlockChild(_ child: HNode, childBoxed: BoxedStyle?, flow: FlowFloatState,
                              contentOrigin: CGPoint, contentWidth: CGFloat,
                              cursorY: inout CGFloat) {
        let p = flowPlacement(child, childBoxed: childBoxed, flow: flow, contentOrigin: contentOrigin,
                              contentWidth: contentWidth, cursorY: cursorY)
        cursorY += p.dy
        flow.childX = p.x
        flow.childWidth = p.width
    }

    private func flowPlacement(_ child: HNode, childBoxed: BoxedStyle?, flow: FlowFloatState,
                               contentOrigin: CGPoint, contentWidth: CGFloat,
                               cursorY: CGFloat) -> (dy: CGFloat, x: CGFloat, width: CGFloat) {
        let ctx = floatContext(forContainer: flow.owner)
        flow.floatMark = ctx.snapshot()
        flow.queueMarks = (deferredAbsolutes.count, fixedBoxes.count, stickyBoxes.count)
        guard let cb = childBoxed, !cb.style.isFloatingBox else {
            return (0, contentOrigin.x, contentWidth)
        }
        clearanceByNode[child.id] = nil
        floatAvoidanceX[child.id] = nil
        var dy: CGFloat = 0
        if let corr = flow.bottomCut {
            let top = topMarginSet(child, style: cb.style, styleMap: styleMap)
            dy += corr.new.union(top).value - corr.old.union(top).value
            flow.pending = corr.new
            flow.bottomCut = nil
        }
        guard !ctx.isEmpty else { return (dy, contentOrigin.x, contentWidth) }
        let adjust = floatAdjustedBlockPlacement(child, style: cb.style, container: flow.owner,
                                                 contentOrigin: contentOrigin,
                                                 contentWidth: contentWidth, cursorY: cursorY + dy)
        return (dy + adjust.dy, adjust.x, adjust.availableWidth)
    }

    /// After an in-flow child was laid out: if a box in its leading chain got
    /// clearance, its top margin set was shorter than the static offset
    /// assumed (§8.3.1). Rolls the float list and out-of-flow queues back and
    /// returns the cursor correction (0 when nothing needs redoing).
    @inline(never)
    func flowAfterBlockChild(_ child: HNode, childBoxed: BoxedStyle?, flow: FlowFloatState,
                             cursorY: inout CGFloat) -> Bool {
        // One redo per child: the cut is measured against the static set.
        if flow.redone == child { flow.redone = nil; return false }
        guard let cb = childBoxed, !cb.style.isFloatingBox else { return false }
        if flow.parentTopAdjoins && !flow.seenInFlowBox { return false }
        let ctx = floatContext(forContainer: flow.owner)
        guard !ctx.isEmpty else { return false }
        let delta = clearanceTopCutDelta(child, style: cb.style, pending: flow.pending)
        guard abs(delta) > 0.01 else { return false }
        ctx.restore(flow.floatMark)
        if deferredAbsolutes.count > flow.queueMarks.0 {
            deferredAbsolutes.removeLast(deferredAbsolutes.count - flow.queueMarks.0)
        }
        if fixedBoxes.count > flow.queueMarks.1 { fixedBoxes.removeLast(fixedBoxes.count - flow.queueMarks.1) }
        if stickyBoxes.count > flow.queueMarks.2 { stickyBoxes.removeLast(stickyBoxes.count - flow.queueMarks.2) }
        cursorY += delta
        flow.redone = child
        return true
    }

    /// After an in-flow child is final: the margin set now adjoining the next.
    @inline(never)
    func flowCommitBlockChild(_ child: HNode, childBoxed: BoxedStyle?, flow: FlowFloatState) {
        guard let cb = childBoxed, !cb.style.isFloatingBox, cb.style.display != .none else { return }
        flow.seenInFlowBox = true
        if clearanceCutBottom.contains(child.id) {
            let own = AdjoiningMargins(cb.style.margin.bottom)
            flow.bottomCut = (bottomMarginSet(child, style: cb.style, styleMap: styleMap), own)
            flow.pending = own
        } else {
            flow.pending = bottomMarginSet(child, style: cb.style, styleMap: styleMap)
        }
    }

    @inline(never)
    func flowNoteInlineRun(_ nodes: [HNode], flow: FlowFloatState) {
        guard !inlineRunGeneratesNoBoxes(nodes, styleMap: styleMap) else { return }
        flow.seenInFlowBox = true
        flow.pending = AdjoiningMargins()
        flow.bottomCut = nil
    }

    /// End of a block container's flow. §8.3.1: the margins of a self-collapsing last child with clearance collapse
    /// with its preceding siblings but *not* with this box's bottom margin — they stay inside. §10.6.7: a BFC root's
    /// auto height contains its floats.
    @inline(never)
    func endFlowFloats(_ node: HNode, boxed: BoxedStyle?, flow: FlowFloatState,
                       groups: [IdentifiedChildGroup], marginsCanEscape: Bool,
                       contentTop: CGFloat, contentHeight: CGFloat) -> CGFloat {
        let escapedBottom = lastChildBottomCollapse(groups, styleMap: styleMap,
                                                    parentStyle: boxed?.style ?? ResolvedStyle(),
                                                    marginsCanEscape: marginsCanEscape)
        var height = contentHeight - escapedBottom
        clearanceCutBottom.remove(node.id)
        if escapedBottom > 0,
           let lastIdx = groups.lastIndex(where: { !groupGeneratesNoBoxes($0, styleMap: styleMap) }),
           case .block(let last) = groups[lastIdx].group,
           clearanceByNode[last.id] != nil,
           let lb = styleMap[last.id],
           isEmptyCollapsibleBlock(last, style: lb.style, styleMap: styleMap) {
            height += escapedBottom
            clearanceCutBottom.insert(node.id)
        }
        if flow.ownsContext {
            height = endFloatContext(node, previous: flow.previousContext,
                                     contentTop: contentTop, contentHeight: height)
        }
        return height
    }

    /// A float with `width: auto` is shrink-to-fit (CSS 2.2 §10.3.5), already
    /// clamped by min/max-width against the real containing block.
    @inline(never)
    func applyFloatShrinkToFit(_ node: HNode, contentWidth: inout CGFloat) {
        if let stf = shrinkToFitContentWidth[node.id] { contentWidth = stf }
    }

    /// `layoutElement`'s float hook: lays a floating box out of the flow and
    /// returns true, or returns false when `float` does not apply.
    @inline(never)
    func layoutFloatIfFloating(_ node: HNode, boxed: BoxedStyle?, availableWidth: CGFloat,
                               parentContentOrigin: CGPoint, depth: Int) -> Bool {
        guard let boxed, boxed.style.cssFloat != .none,
              boxed.style.isFloatingBox, !floatLayoutInProgress.contains(node.id),
              floatApplies(node, style: boxed.style) else { return false }
        layoutFloatInFlow(node, boxed: boxed, cbLeft: parentContentOrigin.x,
                          containingWidth: availableWidth, minY: parentContentOrigin.y,
                          depth: depth)
        return true
    }

    /// Run members that keep their own box instead of the run's rect: atomic
    /// inlines and floats.
    @inline(never)
    func outOfRunIDs(_ atomics: [InlineAtomic], _ floats: [InlineRunFloat]) -> Set<UUID> {
        var ids = Set(atomics.map { $0.node.id })
        for f in floats { ids.insert(f.node.id) }
        return ids
    }

    /// A float met inside an inline run, laid out at the run's origin and
    /// waiting to be placed against a line box.
    struct InlineRunFloat {
        let node: HNode
        /// A reference, not a `ResolvedStyle`: this struct is read in the
        /// inline formatting context's (recursive) frame.
        let boxed: BoxedStyle
        /// Character index of its zero-width marker in the run's string.
        var index: Int
        /// Margin box size.
        let size: CGSize
        /// Abspos descendants queued while it was laid out (their static
        /// positions move with it).
        let absRange: Range<Int>
    }

    /// Block-level boxes that must not overlap floats (CSS 2.2 §9.5): the
    /// border box of a table, a block-level replaced element, or an element
    /// in the normal flow that establishes a new BFC.
    func avoidsFloats(_ node: HNode, style: ResolvedStyle) -> Bool {
        if style.isFlowRoot { return true }
        if establishesBFC(node, style: style, styleMap: styleMap) { return true }
        if let tag = node.tagName, CSSLayoutEngine.replacedElements.contains(tag) { return true }
        if node.tagName == "hr" { return true }
        return false
    }

    /// Where an in-flow block child goes when floats are in play, before it is
    /// laid out: `clear` (§9.5.2 — clearance puts the top border edge below
    /// the relevant floats and is inserted *above* the margin-top), then float
    /// avoidance for BFC roots (§9.5 — narrowed to the space beside the floats,
    /// or moved down until it fits). Returns the extra vertical advance and
    /// the (x, availableWidth) to lay the child out with.
    func floatAdjustedBlockPlacement(_ child: HNode, style cs: ResolvedStyle,
                                     container: HNode, contentOrigin: CGPoint,
                                     contentWidth: CGFloat, cursorY: CGFloat)
        -> (dy: CGFloat, x: CGFloat, availableWidth: CGFloat)
    {
        let noChange = (dy: CGFloat(0), x: contentOrigin.x, availableWidth: contentWidth)
        let ctx = floatContext(forContainer: container)
        guard !ctx.isEmpty else { return noChange }
        var dy: CGFloat = 0
        // The hypothetical top border edge: layoutNode adds the child's own
        // margin-top to the cursor; the collapse offset is already in it.
        let hypotheticalTop = contentOrigin.y + cursorY + cs.margin.top
        if cs.clear != .none, let edge = ctx.clearanceEdge(cs.clear), edge > hypotheticalTop + 0.001 {
            dy = edge - hypotheticalTop
            clearanceByNode[child.id] = dy
        }
        guard contentWidth.isFinite, avoidsFloats(child, style: cs) else {
            return (dy, contentOrigin.x, contentWidth)
        }
        let cbLeft = contentOrigin.x
        let cbRight = contentOrigin.x + contentWidth
        var top = hypotheticalTop + dy
        let box = resolveBoxModel(style: cs, availableWidth: contentWidth)
        let edgesH = box.borderLeft + box.paddingLeft + box.paddingRight + box.borderRight
        let edgesV = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        // A declared width must fit; an auto width takes whatever is left.
        let needed: CGFloat = box.hasDeclaredWidth
            ? box.contentWidth + edgesH
            : box.minContentWidth + edgesH
        var height: CGFloat = 0
        if let h = resolveHeightAgainstCB(style: cs) {
            height = cs.boxSizing == .borderBox ? h : h + edgesV
        }
        var left = cbLeft + box.marginLeft
        var right = cbRight - box.marginRight
        for _ in 0..<4096 {
            let b = ctx.band(y: top, height: height, left: cbLeft, right: cbRight)
            left = max(cbLeft + box.marginLeft, b.left)
            right = min(cbRight - box.marginRight, b.right)
            let narrowed = b.left > cbLeft + 0.001 || b.right < cbRight - 0.001
            if !narrowed || needed <= right - left + 0.01 { break }
            guard let next = ctx.nextFloatBottom(after: top) else { break }
            top = next
        }
        let push = top - (hypotheticalTop + dy)
        if push > 0.001 {
            dy += push
            clearanceByNode[child.id] = dy
        }
        let x = left - box.marginLeft
        let avail = max(0, (right + box.marginRight) - x)
        if abs(x - cbLeft) > 0.001 || abs(avail - contentWidth) > 0.001 {
            floatAvoidanceX[child.id] = x - cbLeft
        }
        return (dy, x, avail)
    }

    /// CSS 2.2 §9.5: a float met inside a run of inline content belongs to that
    /// inline formatting context (it is placed against the current line box).
    /// `groupChildren` makes a block-level float its own `.block` group, which
    /// cut the run in two; fold such floats back into an adjacent run that
    /// generates line boxes. The collapse offset of a run or a float group is 0.
    func mergeFloatsIntoInlineRuns(_ groups: [IdentifiedChildGroup]) -> [IdentifiedChildGroup] {
        guard groups.count > 1 else { return groups }
        func isFloatGroup(_ g: IdentifiedChildGroup) -> HNode? {
            guard case .block(let n) = g.group, let s = styleMap[n.id]?.style,
                  floatApplies(n, style: s) else { return nil }
            return n
        }
        func isContentRun(_ g: IdentifiedChildGroup) -> Bool {
            guard case .inlineRun(let nodes) = g.group else { return false }
            return !inlineRunGeneratesNoBoxes(nodes, styleMap: styleMap)
        }
        guard groups.contains(where: { isFloatGroup($0) != nil }) else { return groups }
        var out: [IdentifiedChildGroup] = []
        var i = 0
        while i < groups.count {
            let g = groups[i]
            if isFloatGroup(g) != nil || isContentRun(g) {
                // A maximal stretch of floats and runs; merge it when it holds
                // at least one run that makes line boxes.
                var j = i
                var hasRun = false
                while j < groups.count {
                    if isFloatGroup(groups[j]) != nil { j += 1; continue }
                    if case .inlineRun = groups[j].group {
                        if isContentRun(groups[j]) { hasRun = true }
                        j += 1
                        continue
                    }
                    break
                }
                if hasRun && j - i > 1 {
                    var nodes: [HNode] = []
                    var offset: CGFloat = 0
                    for k in i..<j {
                        offset += groups[k].collapseOffset
                        switch groups[k].group {
                        case .block(let n): nodes.append(n)
                        case .inlineRun(let ns): nodes.append(contentsOf: ns)
                        }
                    }
                    var merged = IdentifiedChildGroup(id: groups[i].id, group: .inlineRun(nodes))
                    merged.collapseOffset = offset
                    out.append(merged)
                    i = j
                    continue
                }
                for k in i..<max(j, i + 1) { out.append(groups[k]) }
                i = max(j, i + 1)
                continue
            }
            out.append(g)
            i += 1
        }
        return out
    }

    /// CSS 2.2 §9.4.2 / §9.2.1.1: an inline element with no content that
    /// generates a line box — no text, no preserved white space, no atomic
    /// inline, no non-zero inline margin/padding/border, no generated content
    /// — contributes nothing, and a line box holding only such boxes is
    /// treated as zero-height (it does not exist for margin collapsing).
    func inlineElementGeneratesNoLineBox(_ node: HNode, depth: Int = 0) -> Bool {
        inlineElementIsEmpty(node, styleMap: styleMap, depth: depth)
    }
}

/// Free-function form of `inlineElementGeneratesNoLineBox` for the margin
/// collapsing helpers, which only have the style map.
func inlineElementIsEmpty(_ node: HNode, styleMap: BoxedStyleMap, depth: Int = 0) -> Bool {
    guard depth < 16, node.nodeType == .element else { return false }
    guard let s = styleMap[node.id]?.style else { return false }
    if s.display == .none { return true }
    if s.position == .absolute || s.position == .fixed { return true }
    if s.isFloatingBox { return true }
    guard s.display == .inline, let tag = node.tagName else { return false }
    if tag == "br" || _atomicInlineTags.contains(tag) { return false }
    if CSSLayoutEngine.replacedElements.contains(tag) { return false }
    let b = s.border
    if s.padding.left != 0 || s.padding.right != 0 || s.padding.top != 0 || s.padding.bottom != 0 { return false }
    if (b.leftWidth ?? b.width) > 0 || (b.rightWidth ?? b.width) > 0
        || (b.topWidth ?? b.width) > 0 || (b.bottomWidth ?? b.width) > 0 { return false }
    if s.margin.left != 0 || s.margin.right != 0 { return false }
    if !s.paddingPercent.isEmpty || !s.marginPercent.isEmpty { return false }
    let ws = s.whiteSpace
    for child in PseudoElementStore.shared.flowChildren(of: node) {
        switch child.nodeType {
        case .comment: continue
        case .text:
            if ws == .pre || ws == .preWrap || ws == .breakSpaces { return false }
            if !isHTMLWhitespaceOnly(child.textContent ?? "") { return false }
        case .element:
            if !inlineElementIsEmpty(child, styleMap: styleMap, depth: depth + 1) { return false }
        default:
            return false
        }
    }
    return true
}
