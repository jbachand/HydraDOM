import Foundation

/// Replaced / form / media tags. Their UA `display` is inline-level
/// (`inline-block` here), and the inline formatting context lays them out as
/// *atomic* inline boxes, so a toolbar of buttons shares a line exactly the way
/// WebKit puts them on one. A box of one of these tags is only forced out of the
/// inline flow when its computed `display` is block-level.
let _atomicInlineTags: Set<String> = [
    "input", "select", "textarea", "button",
    "img", "svg", "canvas", "video", "audio",
    "iframe", "object", "embed", "picture",
    "progress", "meter"
]

// MARK: - Child Grouping Types

enum ChildGroup {
    case block(HNode)
    case inlineRun([HNode])
}

struct IdentifiedChildGroup: Identifiable {
    let id: String
    let group: ChildGroup
    var collapseOffset: CGFloat = 0
}

// MARK: - Layout Helper Functions

/// Groups children and bakes in margin collapse offsets in a single pass.
/// When `parentStyle` is provided, also performs parent-child margin collapse
/// for the first and last block children (CSS spec: margins collapse when no
/// padding or border separates the parent and child margins).
func groupChildrenWithOffsets(_ children: [HNode], styleMap: BoxedStyleMap, parentStyle: ResolvedStyle? = nil,
                              marginsCanEscape: Bool = true) -> [IdentifiedChildGroup] {
    var groups = groupChildren(children, styleMap: styleMap)
    let offsets = computeMarginCollapseOffsets(groups, styleMap: styleMap)
    for i in groups.indices {
        groups[i].collapseOffset = offsets[i]
    }

    // Parent-child margin collapse: when the parent has no top padding/border,
    // the first block child's top margin collapses with the parent's top margin.
    // Similarly for the last child's bottom margin with the parent's bottom margin.
    if let parentStyle {
        let parentDisplay = parentStyle.display
        // Only collapse in block flow context (not flex, grid, etc.)
        let isBlockFlow = parentDisplay == .block || parentDisplay == .listItem
        if isBlockFlow {
            let parentBorder = parentStyle.border

            // First child top margin collapse
            let hasTopBarrier = parentStyle.padding.top > 0 ||
                (parentBorder.topWidth ?? parentBorder.width) > 0 ||
                parentStyle.isScrollContainer /* clip is no BFC */ ||
                // A flow-root or a float is a BFC root: its children's margins never collapse with its own (§8.3.1)
                parentStyle.isFlowRoot || parentStyle.isFloatingBox
            if !hasTopBarrier {
                // §8.3.1 only collapses the parent's top margin with its
                // *first in-flow child*. If a real inline run comes first, the
                // first child box is a non-empty anonymous block (margin 0) and
                // nothing collapses — so skip only the groups that make no box
                // and the out-of-flow boxes (they are not in flow; their margins
                // never collapse).
                let firstInFlowIdx = parentTopCollapsesWithChildren(
                    groups, styleMap: styleMap, parentStyle: parentStyle, marginsCanEscape: true)
                if let firstIdx = firstInFlowIdx, case .block = groups[firstIdx].group {
                    // Every margin adjoining the parent's top: leading
                    // self-collapsing blocks' whole sets plus the first real
                    // box's top set. `computeMarginCollapseOffsets` put that
                    // first real box `leading.value` below the content edge.
                    let leading = leadingChildMargins(of: children, styleMap: styleMap)
                    // A block formatting context root (an absolutely positioned box, a float, `display: flow-root`…)
                    // never collapses its margins with its children's (§8.3.1), so the first child's margin stays
                    // *inside* it. The positioned-box path calls this without `marginsCanEscape: false`, so it has to
                    // be read off the parent's own style: `position:absolute` with a `margin-top:12px` first child lost
                    // the 12 px entirely (box 6 tall where WebKit has 18).
                    let parentIsBFCRoot = styleEstablishesBFC(parentStyle)
                    // `marginsCanEscape` is false for the root element and table
                    // cells: nothing collapses there either (§8.3.1 "margins of
                    // the root element's box do not collapse"). The old
                    // `min(parent, child)` compromise for `<html>`/`<body>`/`<td>`
                    // left the first child's margin partly inside and put
                    // `<body>`'s border box at y 8 where WebKit has 20.
                    if marginsCanEscape && !parentIsBFCRoot {
                        // The margins collapse with the parent's own, so the
                        // *whole* set is outside the parent's content box — the
                        // enclosing block already advanced by it (that is what
                        // `topMarginSet` hands it). Shifting the first box
                        // shifts every later sibling with it. Positive or
                        // negative alike (max(positives) + min(negatives)).
                        groups[firstIdx].collapseOffset -= leading.value
                    }
                }
            }

            // Last-child bottom margin collapse is applied by the layout engine
            // via `lastChildBottomCollapse` (it shortens the parent's content
            // height rather than shifting a child).
        }
    }

    return groups
}

/// CSS 2.2 §8.3.1 / §10.6.3: how much of the cursor the engine advanced past
/// the parent's last in-flow child is *not* the parent's content height.
/// Returns how much to subtract from the parent's content height.
///
/// The engine advances by every child's own margins. Replaying the sibling
/// collapsing over the trailing run — the last box that ends a collapsing run
/// (a line box or a block that is not self-collapsing), then the
/// self-collapsing blocks after it — gives `excess` (how far the cursor went
/// past that box's bottom border edge) and `pending` (the set of margins
/// adjoining it). When the parent's bottom margin adjoins them, they all
/// collapse out of it and the content ends at that box's border edge;
/// otherwise the content ends at the bottom of their collapsed margin.
///
/// An empty **last** child counts: `<div><div class="b"></div><div style="margin-top:20px"></div></div>` used to keep
/// the 20 px inside the parent (parent 26 tall where WebKit has 6) because only the last child's own `margin-bottom`
/// (0) was ever taken out.
func lastChildBottomCollapse(
    _ groups: [IdentifiedChildGroup],
    styleMap: BoxedStyleMap,
    parentStyle: ResolvedStyle,
    marginsCanEscape: Bool = true
) -> CGFloat {
    let parentDisplay = parentStyle.display
    guard parentDisplay == .block || parentDisplay == .listItem else { return 0 }
    // A definite height ignores the content height anyway.
    guard parentStyle.height == nil, parentStyle.heightPercent == nil,
          parentStyle.heightCalcExpr == nil else { return 0 }
    let border = parentStyle.border
    let hasBottomBarrier = parentStyle.padding.bottom > 0 ||
        (border.bottomWidth ?? border.width) > 0 ||
        parentStyle.isScrollContainer /* clip is no BFC */
    let bottomEscapes = marginsCanEscape && !hasBottomBarrier && !styleEstablishesBFC(parentStyle)

    func inFlowBlock(_ group: IdentifiedChildGroup) -> (HNode, ResolvedStyle)? {
        guard case .block(let child) = group.group else { return nil }
        let s = styleMap[child.id]?.style ?? ResolvedStyle()
        if s.display == .none || s.position == .absolute || s.position == .fixed { return nil }
        // A float is not in flow (§9.5), so it is never the last in-flow child.
        if s.isFloatingBox { return nil }
        return (child, s)
    }
    func isSelfCollapsing(_ child: HNode, _ s: ResolvedStyle) -> Bool {
        !keepsDescendantMargins(child) && isEmptyCollapsibleBlock(child, style: s, styleMap: styleMap)
    }

    // The last group that ends a collapsing run. The trailing newline before
    // `</div>` is an inline run that makes no line box, so it is skipped.
    var runEnder: Int?
    scan: for i in groups.indices.reversed() {
        switch groups[i].group {
        case .inlineRun(let nodes):
            if inlineRunGeneratesNoBoxes(nodes, styleMap: styleMap) { continue scan }
            runEnder = i
            break scan
        case .block:
            guard let (child, s) = inFlowBlock(groups[i]) else { continue scan }
            if isSelfCollapsing(child, s) { continue scan }
            runEnder = i
            break scan
        }
    }

    var pending = AdjoiningMargins()
    var excess: CGFloat = 0
    if let runEnder {
        // A line box ends the content; nothing after it has a margin to lose.
        guard let (child, s) = inFlowBlock(groups[runEnder]) else { return 0 }
        pending = keepsDescendantMargins(child) ? AdjoiningMargins(s.margin.bottom)
            : bottomMarginSet(child, style: s, styleMap: styleMap)
        excess = s.margin.bottom
    }
    // The self-collapsing blocks after it — the same arithmetic as
    // `computeMarginCollapseOffsets`.
    var cursor: CGFloat = 0
    var sawBlock = false
    for i in ((runEnder ?? -1) + 1)..<groups.count {
        cursor += groups[i].collapseOffset
        guard let (child, s) = inFlowBlock(groups[i]) else { continue }
        sawBlock = true
        cursor += s.margin.top + s.margin.bottom
        let collapsedAbove = pending.union(topMarginSet(child, style: s, styleMap: styleMap))
        pending = collapsedAbove.union(selfCollapsingMargins(child, style: s, styleMap: styleMap))
        excess = collapsedAbove.value + s.margin.bottom
    }

    if runEnder != nil {
        return bottomEscapes ? excess : excess - pending.value
    }
    // No child ends a run: every in-flow child is self-collapsing (or there is
    // none). If they collapsed out through the parent's top, the content is
    // empty; `cursor` is where the engine left it.
    guard sawBlock else { return 0 }
    // If their margins leave through the parent's top or bottom, the content
    // is empty: WebKit makes `<div style="padding-top:1px"><div
    // style="margin:10px 0"></div></div>` 1 px tall and puts the 10 px below
    // it. Only a parent that keeps them (a BFC root, bottom padding/border)
    // holds their collapsed margin.
    if bottomEscapes || parentTopCollapsesWithChildren(groups, styleMap: styleMap, parentStyle: parentStyle,
                                                       marginsCanEscape: marginsCanEscape) != nil {
        return cursor
    }
    return excess - pending.value
}

/// The index of the group whose offset carries the parent/first-child top
/// collapse, or `nil` when the parent's top margin does not collapse with its
/// children's: a block container with no top padding/border/scroll box, whose
/// first in-flow child is a block (a real line box first means an anonymous
/// block with a zero margin is the first child). Groups that make no box and
/// out-of-flow boxes are skipped — they are not in flow.
func parentTopCollapsesWithChildren(_ groups: [IdentifiedChildGroup], styleMap: BoxedStyleMap,
                                    parentStyle: ResolvedStyle, marginsCanEscape: Bool) -> Int? {
    guard marginsCanEscape, !styleEstablishesBFC(parentStyle) else { return nil }
    guard parentStyle.display == .block || parentStyle.display == .listItem else { return nil }
    let border = parentStyle.border
    if parentStyle.padding.top > 0
        || (border.topWidth ?? border.width) > 0
        || parentStyle.isScrollContainer /* clip is no BFC */ { return nil }
    let first = groups.firstIndex(where: { group in
        if groupGeneratesNoBoxes(group, styleMap: styleMap) { return false }
        if case .block(let node) = group.group,
           let s = styleMap[node.id]?.style,
           s.position == .absolute || s.position == .fixed { return false }
        return true
    })
    guard let first, case .block = groups[first].group else { return nil }
    return first
}

/// A box that establishes a new block formatting context: the margins of its
/// in-flow children never collapse through its edges (CSS 2.1 §9.4.1, CSS
/// Flexbox §4 "a flex item establishes an independent formatting context").
func establishesBFC(_ node: HNode, style: ResolvedStyle, styleMap: BoxedStyleMap) -> Bool {
    if styleEstablishesBFC(style) { return true }
    // HTML §15.3.13: a fieldset establishes a new block formatting context.
    if node.tagName == "fieldset", style.display == .block || style.display == .listItem { return true }
    // A flex/grid *item* — the box itself is usually a plain block.
    if let parent = node.parent, let ps = styleMap[parent.id]?.style {
        switch ps.display {
        case .flex, .grid, .inlineFlex, .inlineGrid: return true
        default: break
        }
    }
    return false
}

/// The part of `establishesBFC` that the box's own style decides (everything
/// but "is a flex/grid item"): floats, absolutely positioned boxes, inline
/// blocks, table cells, `display: flow-root`, non-`visible` overflow (§9.4.1).
/// Margin collapsing asks this of a *parent* it has only the style of: an
/// out-of-flow or floating box never lets its children's margins through.
func styleEstablishesBFC(_ style: ResolvedStyle) -> Bool {
    switch style.display {
    case .inlineBlock, .flex, .grid, .table, .inlineFlex, .inlineGrid, .tableCell:
        return true
    default: break
    }
    if style.cssFloat != .none { return true }
    if style.isFlowRoot { return true }   // Display 3 §2.3
    if style.position == .absolute || style.position == .fixed { return true }
    if style.isScrollContainer /* clip is no BFC */ { return true }
    // layout/paint containment make an independent formatting context (Containment 2 §3.2/§3.4).
    if style.containsLayoutOrPaint { return true }
    return false
}

/// CSS 2.1 §8.3.1: "the collapsed margin is the maximum of the adjoining margins" only when they are all non-negative.
/// With negative margins in the set the collapsed value is *the maximum of the positive ones plus the minimum of the
/// negative ones* — a plain `max()` silently throws a negative margin away, which is how a page's hero wrapper
/// (`margin: -30px 0 0 0` whose own first child has `margin-top: 0`) lost its offset and put the whole header 30 px too
/// low.
@inline(__always)
func collapseMarginPair(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
    let maxPositive = max(max(a, 0), max(b, 0))
    let minNegative = min(min(a, 0), min(b, 0))
    return maxPositive + minNegative
}

/// A set of adjoining vertical margins (CSS 2.2 §8.3.1). The set collapses to
/// *the largest positive margin plus the most negative one*, so it has to be
/// carried as those two halves: folding it pair by pair into a single number
/// drops a negative margin the moment a larger positive one joins after it —
/// the chain 4, 12, 3, -5, 16, 7, 2 is 16 - 5 = 11, but
/// `collapseMarginPair(collapseMarginPair(12, -5), 16)` is `collapse(7, 16)` = 16.
struct AdjoiningMargins {
    private(set) var positive: CGFloat = 0
    private(set) var negative: CGFloat = 0

    init() {}
    init(_ margin: CGFloat) {
        positive = max(margin, 0)
        negative = min(margin, 0)
    }

    /// The collapsed margin of the set.
    var value: CGFloat { positive + negative }

    func adding(_ margin: CGFloat) -> AdjoiningMargins { union(AdjoiningMargins(margin)) }

    func union(_ other: AdjoiningMargins) -> AdjoiningMargins {
        var r = AdjoiningMargins()
        r.positive = max(positive, other.positive)
        r.negative = min(negative, other.negative)
        return r
    }
}

/// How one child node takes part in the collapsing of its parent's margins.
enum MarginCollapseItem {
    /// Generates no box (collapsible white space, a comment, `display: none`,
    /// an out-of-flow box): margins adjoin straight across it.
    case skip
    /// Separates the margins on either side (a line box, a float, a box that is
    /// not a block container).
    case stop
    /// An in-flow block-level box (for a split inline, the block inside it).
    case block(HNode, ResolvedStyle, splitInline: Bool)
}

func marginCollapseItem(_ child: HNode, fromEnd: Bool, styleMap: BoxedStyleMap) -> MarginCollapseItem {
    if child.nodeType == .text {
        return isHTMLWhitespaceOnly(child.textContent ?? "") ? .skip : .stop
    }
    guard child.nodeType == .element else { return .skip }
    let s = styleMap[child.id]?.style ?? ResolvedStyle()
    if s.display == .none { return .skip }
    if s.position == .absolute || s.position == .fixed { return .skip }
    // A float is out of flow (§9.5): margins adjoin straight across it
    if s.isFloatingBox { return .skip }
    // §9.4.2: a line box holding only an empty inline (no text, no margins/padding/ borders) is "treated as not
    // existing for margin collapsing": a search site's results put an empty `<span id="z9PoV">` after the AI Overview
    // card, whose 8px bottom margin must still collapse through the parent (it was lost: the next card sat 8px high).
    // `inlineRunGeneratesNoBoxes`/`isEmptyCollapsibleBlock` already skip it.
    if s.display == .inline, inlineElementIsEmpty(child, styleMap: styleMap) { return .skip }
    var block = child
    var style = s
    var split = false
    if style.display == .inline {
        // Block-in-inline splitting (§9.2.1.1): the anonymous block is the
        // real first (last) in-flow child.
        guard let b = blockThroughSplitInline(child, styleMap: styleMap, fromEnd: fromEnd) else { return .stop }
        block = b
        style = styleMap[b.id]?.style ?? ResolvedStyle()
        split = true
    }
    // Any block-level box's own margins adjoin its siblings' and parent's; a
    // flex/grid/table box just never lets its *children's* through (that is
    // `topMarginAdjoinsFirstChild`). Stopping here lost a `display:flex`
    // first child's `margin-top` from its parent's collapsed margin.
    switch style.display {
    case .block, .listItem, .flex, .grid, .table: break
    default: return .stop
    }
    guard style.cssFloat == .none else { return .stop }
    return .block(block, style, splitInline: split)
}

/// A node's children with `display: contents` elements replaced by their own
/// children (Display 3 §2.5): they generate no box, so their children's
/// margins adjoin the parent's exactly as `groupChildren` lays them out.
func marginCollapseChildren(_ children: [HNode], styleMap: BoxedStyleMap, depth: Int = 0) -> [HNode] {
    guard depth < 8, children.contains(where: { $0.nodeType == .element
        && styleMap[$0.id]?.style.display == .contents }) else { return children }
    var out: [HNode] = []
    for child in children {
        if child.nodeType == .element, styleMap[child.id]?.style.display == .contents {
            out.append(contentsOf: marginCollapseChildren(child.flatTreeChildren, styleMap: styleMap, depth: depth + 1))
        } else {
            out.append(child)
        }
    }
    return out
}

/// §8.3.1: the box's top margin is adjoining its first in-flow child's top
/// margin — block container in this BFC, no top padding/border/scroll box.
func topMarginAdjoinsFirstChild(_ node: HNode, style: ResolvedStyle, styleMap: BoxedStyleMap) -> Bool {
    guard style.display == .block || style.display == .listItem else { return false }
    if keepsDescendantMargins(node) { return false }
    // A block formatting context root keeps its children's margins inside
    // (a flex item, a float, an `overflow` box…).
    if establishesBFC(node, style: style, styleMap: styleMap) { return false }
    let border = style.border
    if style.padding.top > 0
        || (border.topWidth ?? border.width) > 0
        || style.isScrollContainer /* clip is no BFC */ { return false }
    return true
}

/// §8.3.1: the box's bottom margin is adjoining its last in-flow child's bottom margin — as above, plus an `auto`
/// height. (WebKit does not apply the "min-height of zero" condition here)
func bottomMarginAdjoinsLastChild(_ node: HNode, style: ResolvedStyle, styleMap: BoxedStyleMap) -> Bool {
    guard style.display == .block || style.display == .listItem else { return false }
    if keepsDescendantMargins(node) { return false }
    if establishesBFC(node, style: style, styleMap: styleMap) { return false }
    guard style.height == nil, style.heightPercent == nil, style.heightCalcExpr == nil else { return false }
    let border = style.border
    if style.padding.bottom > 0
        || (border.bottomWidth ?? border.width) > 0
        || style.isScrollContainer /* clip is no BFC */ { return false }
    return true
}

/// Every margin of a self-collapsing block (`isEmptyCollapsibleBlock`): its
/// own top and bottom and, recursively, those of all its in-flow children —
/// they all collapse through it into one set (§8.3.1).
func selfCollapsingMargins(_ node: HNode, style: ResolvedStyle, styleMap: BoxedStyleMap,
                           depth: Int = 0) -> AdjoiningMargins {
    var result = AdjoiningMargins(style.margin.top).adding(style.margin.bottom)
    guard depth < 12 else { return result }
    for child in marginCollapseChildren(node.flatTreeChildren, styleMap: styleMap) {
        if case .block(let block, let s, _) = marginCollapseItem(child, fromEnd: false, styleMap: styleMap) {
            result = result.union(selfCollapsingMargins(block, style: s, styleMap: styleMap, depth: depth + 1))
        }
    }
    return result
}

/// The margins at the top of a list of siblings that adjoin their parent's top
/// margin (§8.3.1): every leading self-collapsing block contributes its whole
/// set (its top and bottom margins adjoin each other, so the next sibling's
/// top margin adjoins them too), then the first other in-flow block its top
/// set. Real inline content first ends it with nothing.
func leadingChildMargins(of children: [HNode], styleMap: BoxedStyleMap,
                         depth: Int = 0) -> AdjoiningMargins {
    var result = AdjoiningMargins()
    guard depth < 12 else { return result }
    for child in marginCollapseChildren(children, styleMap: styleMap) {
        switch marginCollapseItem(child, fromEnd: false, styleMap: styleMap) {
        case .skip:
            continue
        case .stop:
            return result
        case .block(let block, let s, let split):
            if !split, isEmptyCollapsibleBlock(block, style: s, styleMap: styleMap) {
                result = result.union(selfCollapsingMargins(block, style: s, styleMap: styleMap, depth: depth + 1))
                continue
            }
            return result.union(topMarginSet(block, style: s, styleMap: styleMap, depth: depth + 1))
        }
    }
    return result
}

/// The set of margins that collapse at the box's top edge: its own
/// `margin-top` and, when they adjoin, its leading children's.
func topMarginSet(_ node: HNode, style: ResolvedStyle, styleMap: BoxedStyleMap,
                  depth: Int = 0) -> AdjoiningMargins {
    let own = AdjoiningMargins(style.margin.top)
    guard depth < 12, topMarginAdjoinsFirstChild(node, style: style, styleMap: styleMap) else { return own }
    return own.union(leadingChildMargins(of: node.flatTreeChildren, styleMap: styleMap, depth: depth + 1))
}

/// The set of margins that collapse at the box's bottom edge: its own
/// `margin-bottom` and, when they adjoin, its trailing children's.
func bottomMarginSet(_ node: HNode, style: ResolvedStyle, styleMap: BoxedStyleMap,
                     depth: Int = 0) -> AdjoiningMargins {
    let own = AdjoiningMargins(style.margin.bottom)
    guard depth < 12, bottomMarginAdjoinsLastChild(node, style: style, styleMap: styleMap) else { return own }
    return own.union(trailingChildMargins(of: node.flatTreeChildren, styleMap: styleMap, depth: depth + 1))
}

/// The mirror of `leadingChildMargins`: every trailing self-collapsing block's
/// whole set, then the last other in-flow block's bottom set.
func trailingChildMargins(of children: [HNode], styleMap: BoxedStyleMap,
                          depth: Int = 0) -> AdjoiningMargins {
    var result = AdjoiningMargins()
    guard depth < 12 else { return result }
    for child in marginCollapseChildren(children, styleMap: styleMap).reversed() {
        switch marginCollapseItem(child, fromEnd: true, styleMap: styleMap) {
        case .skip:
            continue
        case .stop:
            return result
        case .block(let block, let s, let split):
            if !split, isEmptyCollapsibleBlock(block, style: s, styleMap: styleMap) {
                result = result.union(selfCollapsingMargins(block, style: s, styleMap: styleMap, depth: depth + 1))
                continue
            }
            return result.union(bottomMarginSet(block, style: s, styleMap: styleMap, depth: depth + 1))
        }
    }
    return result
}

/// The mirror of `collapsedThroughTopMargin` for the bottom edge.
func collapsedThroughBottomMargin(_ node: HNode, style: ResolvedStyle,
                                  styleMap: BoxedStyleMap) -> CGFloat {
    bottomMarginSet(node, style: style, styleMap: styleMap).value
}

/// CSS 2.1 §9.2.1.1: an inline box containing a block-level box is split, and
/// that block becomes an anonymous *block-level* box in the parent's block
/// formatting context. For margin collapsing the parent's first (or last)
/// in-flow child is therefore that block, not the inline box — provided no
/// inline content of the split box comes before (resp. after) it. Returns the
/// block to collapse against, or `nil` when something separates them.
func blockThroughSplitInline(_ node: HNode, styleMap: BoxedStyleMap,
                             fromEnd: Bool, depth: Int = 0) -> HNode? {
    guard depth < 8 else { return nil }
    let kids = fromEnd ? Array(node.flatTreeChildren.reversed()) : node.flatTreeChildren
    for child in kids {
        if child.nodeType == .text {
            if isHTMLWhitespaceOnly(child.textContent ?? "") { continue }
            return nil
        }
        guard child.nodeType == .element else { continue }
        let s = styleMap[child.id]?.style ?? ResolvedStyle()
        if s.display == .none { continue }
        if s.position == .absolute || s.position == .fixed { continue }
        if s.display == .block || s.display == .listItem {
            return s.cssFloat == .none ? child : nil
        }
        if s.display == .inline {
            return blockThroughSplitInline(child, styleMap: styleMap, fromEnd: fromEnd, depth: depth + 1)
        }
        return nil
    }
    return nil
}

/// A block that has no in-flow content, no padding/border and no definite
/// height: its top and bottom margins collapse through it (CSS 2.1 §8.3.1).
func isEmptyCollapsibleBlock(_ node: HNode, style: ResolvedStyle, styleMap: BoxedStyleMap,
                             depth: Int = 0) -> Bool {
    if style.display == .none || style.display == .flex || style.display == .grid
        || style.display == .table { return false }
    if style.position == .absolute || style.position == .fixed { return false }
    if style.padding.top > 0 || style.padding.bottom > 0 { return false }
    let b = style.border
    if (b.topWidth ?? b.width) > 0 || (b.bottomWidth ?? b.width) > 0 { return false }
    // §8.3.1: "zero or 'auto' computed 'height'" — an explicit `height: 0` (a search site's `.yhAwj { height: 0 }`
    // clearfix between two paragraphs) collapses through too; WebKit (`RenderBlockFlow::isSelfCollapsingBlock`) then
    // asks the children, as for auto.
    if let h = style.height, h != 0 { return false }
    if let p = style.heightPercent, p != 0 { return false }
    if style.heightCalcExpr != nil { return false }
    if let minH = style.minHeight, minH > 0 { return false }
    if style.minHeightPercent != nil { return false }
    if style.isScrollContainer /* clip is no BFC */ { return false }
    if let tag = node.tagName,
       ["img", "video", "canvas", "input", "textarea", "select", "svg", "iframe", "br", "hr"].contains(tag) {
        return false
    }
    for child in node.flatTreeChildren {
        switch child.nodeType {
        case .text:
            if !isHTMLWhitespaceOnly(child.textContent ?? "") { return false }
        case .element:
            let cs = styleMap[child.id]?.style ?? ResolvedStyle()
            if cs.display == .none { continue }
            // Out-of-flow children generate no line box in this formatting
            // context, so they do not stop the margins collapsing through.
            if cs.position == .absolute || cs.position == .fixed { continue }
            // Floats are not in-flow; an empty inline makes no line box (§9.4.2)
            if cs.isFloatingBox || inlineElementIsEmpty(child, styleMap: styleMap) { continue }
            // CSS 2.1 §8.3.1: a box's own margins collapse through it when it
            // has no border, no padding, no line boxes, no height/min-height
            // **and every in-flow child's margins also collapse through**. The
            // flat version stopped at the first element child, so
            // `<div style="margin:9px 0"><div style="margin:17px 0"></div></div>`
            // between two siblings contributed 17 px of height and pushed the
            // next sibling 34 px down where WebKit collapses the whole chain
            // to a single 17 px margin.
            guard depth < 12,
                  cs.display == .block || cs.display == .listItem,
                  cs.cssFloat == .none,
                  !establishesBFC(child, style: cs, styleMap: styleMap),
                  isEmptyCollapsibleBlock(child, style: cs, styleMap: styleMap, depth: depth + 1)
            else { return false }
        default:
            break
        }
    }
    return true
}

/// CSS 2.1 §9.2.1.1: an inline run made only of comments, `display: none`
/// elements, out-of-flow boxes and *collapsible* white space produces no
/// anonymous block box at all ("white space content that would subsequently be
/// collapsed away ... is not rendered"). Such a run therefore does **not**
/// separate the block siblings around it: their vertical margins are still
/// adjoining and must collapse (§8.3.1).
///
/// This is the whole of defect 00-5: every rung-00 case is separated from the
/// next by a newline and an HTML comment, which used to land in an `.inlineRun`
/// group and reset the running bottom margin to 0, so no two siblings ever
/// collapsed.
func inlineRunGeneratesNoBoxes(_ nodes: [HNode], styleMap: BoxedStyleMap) -> Bool {
    for node in nodes {
        switch node.nodeType {
        case .comment:
            continue
        case .text:
            // `white-space: pre` (and friends) preserve the white space, so the
            // run *does* make a line box.
            let ws = node.parent.flatMap { styleMap[$0.id]?.style.whiteSpace } ?? .normal
            if ws == .pre || ws == .preWrap || ws == .breakSpaces { return false }
            if !isHTMLWhitespaceOnly(node.textContent ?? "") { return false }
        case .element:
            let s = styleMap[node.id]?.style ?? ResolvedStyle()
            if s.display == .none { continue }
            if s.position == .absolute || s.position == .fixed { continue }
            // Floats are out of flow, and an empty inline with no margin, padding or border makes no line box (§9.4.2)
            if s.isFloatingBox || inlineElementIsEmpty(node, styleMap: styleMap) { continue }
            return false
        default:
            return false
        }
    }
    return true
}

/// True when a child group contributes nothing to the block formatting
/// context — neither a box nor a margin. Used so margin collapsing can see
/// straight through it.
func groupGeneratesNoBoxes(_ group: IdentifiedChildGroup, styleMap: BoxedStyleMap) -> Bool {
    switch group.group {
    case .block(let node):
        let s = styleMap[node.id]?.style ?? ResolvedStyle()
        // A float is out of flow (§9.5): not a first/last in-flow child.
        return s.display == .none || s.isFloatingBox
    case .inlineRun(let nodes):
        return inlineRunGeneratesNoBoxes(nodes, styleMap: styleMap)
    }
}

/// Groups a flat list of child DOM nodes into block elements and inline runs.
/// Inline runs are consecutive inline nodes that should be rendered together as text.
func groupChildren(_ children: [HNode], styleMap: BoxedStyleMap) -> [IdentifiedChildGroup] {
    var groups: [IdentifiedChildGroup] = []
    var currentInlineRun: [HNode] = []
    var runHasContent = false

    func inlineGroupID(_ inlineNodes: [HNode]) -> String {
        var hasher = Hasher()
        for node in inlineNodes {
            hasher.combine(node.id)
        }
        return "inline:\(hasher.finalize())"
    }

    // Flatten display:contents elements so their children participate directly in the parent's formatting context. An
    // explicit stack, same order as the recursion it replaces (nesting-depth cap fix, this runs on the main thread, and
    // the recursive `flatten` cost 11.6 KB of stack per nested `display: contents` in the Release-simulator build).
    var flatChildren: [HNode] = []
    var pending: [(nodes: [HNode], next: Int)] = [(children, 0)]
    while let top = pending.last {
        guard top.next < top.nodes.count else { pending.removeLast(); continue }
        let child = top.nodes[top.next]
        pending[pending.count - 1].next += 1
        // Absolute/fixed children should NOT be skipped — they need to be
        // included so the parent's layout pass can collect and position them.
        if child.nodeType == .element, styleMap[child.id]?.style.display == CSSDisplay.contents {
            pending.append((child.flatTreeChildren, 0))
            continue
        }
        flatChildren.append(child)
    }

    for child in flatChildren {
        // A `display: none` element generates no box (Display 3 §2.5), so it must not end the inline run it sits in:
        // `aa<span hidden>x</span>bb` is one line, and so is (`img { display: contents }` computes to `none`). Only a
        // run that already holds content is extended, so the `<script>`/`<style>` between two blocks keep their old
        // grouping.
        let childIsNone = child.nodeType == .element
            && styleMap[child.id]?.style.display == CSSDisplay.none
        if isChildInline(child, styleMap: styleMap) || (childIsNone && runHasContent) {
            currentInlineRun.append(child)
            if !runHasContent {
                runHasContent = child.nodeType == .text
                    ? !isHTMLWhitespaceOnly(child.textContent ?? "")
                    : (child.nodeType == .element && !childIsNone)
            }
        } else {
            runHasContent = false
            if !currentInlineRun.isEmpty {
                groups.append(
                    IdentifiedChildGroup(
                        id: inlineGroupID(currentInlineRun),
                        group: .inlineRun(currentInlineRun)
                    )
                )
                currentInlineRun = []
            }
            groups.append(IdentifiedChildGroup(id: "block:\(child.id.uuidString)", group: .block(child)))
        }
    }

    if !currentInlineRun.isEmpty {
        groups.append(
            IdentifiedChildGroup(
                id: inlineGroupID(currentInlineRun),
                group: .inlineRun(currentInlineRun)
            )
        )
    }

    return groups
}

/// CSS 2.1 §8.3.1: a block's top margin collapses **through** it into its first
/// in-flow block child when nothing separates them, so the margin that actually
/// sits above the box is the collapsed value of the whole leading chain.
///
/// The layout engine positions a child by its own `margin.top` alone, and the parent-child collapse below then negates
/// the child's margin *inside* the parent — so a margin that collapsed out of a nested box simply vanished. a
/// table-layout site's `<td><center><a><div class="votearrow" style="margin: 3px 2px 6px">` lost its 3 px top margin
/// that way and every story row was 3 px short.
func collapsedThroughTopMargin(_ node: HNode, style: ResolvedStyle,
                               styleMap: BoxedStyleMap) -> CGFloat {
    topMarginSet(node, style: style, styleMap: styleMap).value
}

/// The root element and `<td>`/`<th>`: their children's margins never collapse out of them (the layout engine's
/// `isDocumentEdgeBox` passes `marginsCanEscape: false`), so a sibling or parent sees only their own. CSS 2.2 §8.3.1:
/// "Margins of the root element's box do not collapse." — `<body>` is *not* in this set: its margins collapse with its
/// first and last in-flow children's like any other block's (so body's border box starts at y 20, not 8).
func keepsDescendantMargins(_ node: HNode) -> Bool {
    if node.parent?.nodeType == .document { return true }
    guard let tag = node.tagName?.lowercased() else { return false }
    return tag == "html" || tag == "td" || tag == "th"
}

/// Computes the offsets that turn the engine's "advance by every margin"
/// cursor into CSS 2.2 §8.3.1 margin collapsing between siblings.
func computeMarginCollapseOffsets(_ groups: [IdentifiedChildGroup], styleMap: BoxedStyleMap) -> [CGFloat] {
    var offsets = Array(repeating: CGFloat(0), count: groups.count)
    // Two running values, both measured from the border-box bottom of the last
    // box that *ended* a collapsing run:
    //   `pending` — the set of adjoining margins accumulated since then (§8.3.1).
    //   `excess`  — how far the layout cursor has already been advanced past it.
    // For an ordinary block the two are equal (its own bottom margin). They only
    // diverge across a **self-collapsing** block, whose top and bottom margins
    // collapse through it and join the same set, while the engine still advances
    // the cursor by both of them plus the box.
    //
    // `pending` is a *set* (max positive, min negative), not a number: a chain of empty blocks 4, 12, 3, -5, 16, 7, 2
    // collapses to 16 - 5 = 11, and a running `collapseMarginPair` loses the -5 once 16 joins.
    var pending = AdjoiningMargins()
    var excess: CGFloat = 0

    for i in 0..<groups.count {
        guard case .block(let child) = groups[i].group else {
            // A run that makes no line box leaves the blocks on either side of
            // it adjoining (§9.2.1.1), so the collapsing run continues through it.
            if case .inlineRun(let nodes) = groups[i].group,
               inlineRunGeneratesNoBoxes(nodes, styleMap: styleMap) { continue }
            pending = AdjoiningMargins()
            excess = 0
            continue
        }
        let childStyle = styleMap[child.id]?.style ?? ResolvedStyle()
        // `display: none` generates no box; an out-of-flow box's margins never
        // collapse (§8.3.1). Neither interrupts the siblings around it.
        if childStyle.display == .none { continue }
        if childStyle.position == .absolute || childStyle.position == .fixed { continue }
        // A float is not in-flow; it does not interrupt adjoining margins (§8.3.1)
        if childStyle.isFloatingBox { continue }

        // The margins above the box are its whole collapsed-through top set;
        // the engine only adds the box's own `margin-top`.
        //
        // A box whose descendants' margins CANNOT escape it — the
        // `<html>`/`<body>`/`<td>` set `CSSLayoutEngine.isDocumentEdgeBox`
        // passes `marginsCanEscape: false` for — contributes only its own.
        // Otherwise `<body>`'s 8 px UA top margin is carried once here and
        // applied a second time by `<body>`'s own `contentOriginY`: every page
        // that keeps the UA body margin had its whole document 8 px too low.
        let keeps = keepsDescendantMargins(child)
        let ownTop = childStyle.margin.top
        let topSet = keeps ? AdjoiningMargins(ownTop)
            : topMarginSet(child, style: childStyle, styleMap: styleMap)

        // Where §8.3.1 wants this box's top border edge, relative to the last
        // box that ended a run.
        let collapsedAbove = pending.union(topSet)
        offsets[i] = collapsedAbove.value - excess - ownTop

        let ownBottom = childStyle.margin.bottom
        if !keeps, isEmptyCollapsibleBlock(child, style: childStyle, styleMap: styleMap) {
            // Self-collapsing: all of its margins (and its children's) join the
            // set above it, and the next sibling is positioned from the *same*
            // base box. WebKit leaves the zero-height box itself sitting at the
            // end of the already-collapsed margin above it, which is where
            // `offsets[i]` just put it.
            pending = collapsedAbove.union(selfCollapsingMargins(child, style: childStyle, styleMap: styleMap))
            excess = collapsedAbove.value + ownBottom
        } else {
            // What the *next* sibling sees below this box is the whole
            // collapsed-through bottom set; `lastChildBottomCollapse` already
            // took the escaping part out of the box's height, so the cursor only
            // advanced by the box's own `margin-bottom`.
            pending = keeps ? AdjoiningMargins(ownBottom)
                : bottomMarginSet(child, style: childStyle, styleMap: styleMap)
            excess = ownBottom
        }
    }
    return offsets
}

/// Determines whether a child node should be treated as inline content.
func isChildInline(_ child: HNode, styleMap: BoxedStyleMap) -> Bool {
    if child.nodeType == .text || child.nodeType == .comment {
        return true
    }
    guard child.nodeType == .element else { return false }
    guard let tag = child.tagName else { return false }

    let childStyle = styleMap[child.id]?.style ?? ResolvedStyle()

    // A generated `::before` / `::after` box has no real tag, so it can never
    // be on the tag whitelist below. Its computed `display` is the whole
    // answer: `content: "ab"` with no `display` is an *inline* box that shares
    // the line with the element's own text, and grouping it as a block put the
    // generated text on a line of its own (case 419: 22 px against WebKit's 12).
    if tag == PseudoElementStore.tagName {
        return childStyle.display == .inline || childStyle.display.isAtomicInlineLevel
    }

    // Inline-block elements always participate in inline flow for grouping, regardless of tag name. They are positioned
    // within the inline run and the segmented layout path handles them. So do `inline-flex`, `inline-grid` and
    // `inline-table`: they used to be grouped as blocks and got a line of their own.
    if childStyle.display.isAtomicInlineLevel {
        return true
    }

    // Replaced elements and form controls are *atomic inline-level* boxes: an
    // `<img>`/`<button>`/`<input>` whose computed display is inline-level shares
    // a line with its siblings (WebKit puts three 120 px buttons on one 402 px
    // row; we used to give each its own line). The IFC's atomic path measures
    // them through `layoutInlineBlock`, so the rects are the ones the block path
    // produced. A block-level `display` override still routes them to the block
    // path below.
    if _atomicInlineTags.contains(tag) {
        return childStyle.display == .inline
    }

    // HTML §15.3.8 / WebKit `HTMLBRElement::createElementRenderer`: a `<br>` is always a line break on the line
    // (`RenderLineBreak`), whatever its computed `display` (`br { display: block }` still reports `block` but breaks
    // the line like any `<br>`: WebKit 0x20 at the end of `aa`, the block one line box shorter).
    if tag == "br" { return childStyle.display != .none }

    // Display 3 §2 / CSS 2.2 §9.2.2: a box is inline-level because its computed `display` is, never because of its tag.
    // The old text-tag whitelist laid `<div style="display:inline">` (and
    // `u`/`ins`/`del`/`font`/`tt`/`dfn`/`li{display:inline}` …) out as blocks.
    return childStyle.display == .inline
}

/// Returns true for HTML tags that are purely inline text formatting elements.
func isInlineTextElement(_ tag: String) -> Bool {
    switch tag {
    case "span", "strong", "em", "b", "i", "code", "small", "sub", "sup",
         "mark", "abbr", "cite", "q", "s", "u", "var", "kbd", "samp",
         "bdi", "bdo", "data", "time":
        return true
    default:
        return false
    }
}

/// Returns true if the node should receive tap interactions.
func isTapInteractive(_ node: HNode) -> Bool {
    if node.attributes["onclick"] != nil || node.attributes["onClick"] != nil {
        return true
    }

    guard let tag = node.tagName else {
        return false
    }

    if tag == "button" {
        return true
    }

    if tag == "input" {
        let inputType = node.attributes["type"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? "text"
        return inputType == "button" || inputType == "submit" || inputType == "reset"
    }

    return false
}

/// Returns flex children sorted by CSS `order` property, optionally reversed.
func orderedFlexChildren(of node: HNode, styleMap: BoxedStyleMap, reversed: Bool = false) -> [HNode] {
    let indexed = PseudoElementStore.shared.flowChildren(of: node)
        .enumerated().map { (index: $0.offset, node: $0.element) }
    let sorted = indexed
        .sorted { lhs, rhs in
            let leftOrder = styleMap[lhs.node.id]?.style.order ?? 0
            let rightOrder = styleMap[rhs.node.id]?.style.order ?? 0
            if leftOrder == rightOrder {
                return lhs.index < rhs.index
            }
            return leftOrder < rightOrder
        }
        .map(\.node)
    return reversed ? sorted.reversed() : sorted
}

// MARK: - Flex Justify Helpers

func needsLeadingSpacer(_ justify: CSSJustifyContent) -> Bool {
    switch justify {
    case .flexEnd, .center, .spaceAround, .spaceEvenly:
        return true
    default:
        return false
    }
}

func needsTrailingSpacer(_ justify: CSSJustifyContent) -> Bool {
    switch justify {
    case .center, .spaceAround, .spaceEvenly:
        return true
    default:
        return false
    }
}

func shouldInsertSpacerAfterItem(index: Int, total: Int, justify: CSSJustifyContent) -> Bool {
    guard total > 0 else { return false }
    let notLast = index < total - 1

    switch justify {
    case .spaceBetween:
        return notLast
    case .spaceAround, .spaceEvenly:
        return notLast
    case .flexStart, .flexEnd, .center, .start, .end, .left, .right:
        return false
    }
}

// MARK: - Text Helpers

func normalizeWhitespace(_ text: String, whiteSpace: CSSWhiteSpace) -> String {
    switch whiteSpace {
    case .normal, .nowrap:
        return collapseWhitespace(text)
    case .pre, .preWrap, .breakSpaces:
        return text
    case .preLine:
        return collapseHorizontalWhitespace(text)
    }
}

/// CSS Text §4.1: only these characters are "collapsible white space" and are candidates for a soft wrap opportunity.
/// `Character.isWhitespace` is much wider — it also matches U+00A0 NO-BREAK SPACE, U+2007 FIGURE SPACE and U+202F
/// NARROW NO-BREAK SPACE, so every `&nbsp;` on a page was collapsed into an ordinary breakable space. That is why our
/// line breaks drifted from WebKit's on copy like a product site's "buy Mac&nbsp;or&nbsp;iPad".
@inline(__always) func isCollapsibleHTMLSpace(_ ch: Character) -> Bool {
    switch ch {
    case " ", "\t", "\n", "\r", "\u{000B}", "\u{000C}", "\u{2028}", "\u{2029}":
        return true
    default:
        return false
    }
}

/// True when a string is made only of collapsible white space, i.e. it generates
/// no line box of its own. Unlike `allSatisfy(\.isWhitespace)` this keeps a text
/// node consisting solely of `&nbsp;` alive.
@inline(__always) func isHTMLWhitespaceOnly(_ text: String) -> Bool {
    for ch in text where !isCollapsibleHTMLSpace(ch) { return false }
    return true
}

/// Collapse all consecutive collapsible white space to a single space.
private func collapseWhitespace(_ text: String) -> String {
    var result = ""
    result.reserveCapacity(text.count)
    var lastWasWhitespace = false
    for ch in text {
        if isCollapsibleHTMLSpace(ch) {
            if !lastWasWhitespace {
                result.append(" ")
                lastWasWhitespace = true
            }
        } else {
            result.append(ch)
            lastWasWhitespace = false
        }
    }
    return result
}

/// Collapse horizontal whitespace (spaces/tabs) to single space while preserving newlines.
/// Equivalent to `[ \t\f\r]+` → `" "` then capping consecutive newlines at 2.
private func collapseHorizontalWhitespace(_ text: String) -> String {
    var result = ""
    result.reserveCapacity(text.count)
    var lastWasHorizontalSpace = false
    var consecutiveNewlines = 0
    for ch in text {
        if ch == "\n" {
            lastWasHorizontalSpace = false
            consecutiveNewlines += 1
            if consecutiveNewlines <= 2 {
                result.append(ch)
            }
        } else if ch == " " || ch == "\t" || ch == "\r" || ch == "\u{000B}" || ch == "\u{000C}" {
            if !lastWasHorizontalSpace {
                result.append(" ")
                lastWasHorizontalSpace = true
            }
            consecutiveNewlines = 0
        } else {
            result.append(ch)
            lastWasHorizontalSpace = false
            consecutiveNewlines = 0
        }
    }
    return result
}

func applyTextTransform(_ text: String, transform: CSSTextTransform) -> String {
    switch transform {
    case .none:
        return text
    case .uppercase:
        return text.uppercased()
    case .lowercase:
        return text.lowercased()
    case .capitalize:
        return text.capitalized
    case .fullWidth:
        // Text 3 §2.1: every typographic character unit with a full-width form maps to it — U+0021…U+007E to
        // U+FF01…U+FF5E and the space to U+3000 IDEOGRAPHIC SPACE.
        var scalars = String.UnicodeScalarView()
        for u in text.unicodeScalars {
            if u.value >= 0x21, u.value <= 0x7E, let f = Unicode.Scalar(u.value + 0xFEE0) {
                scalars.append(f)
            } else if u.value == 0x20, let f = Unicode.Scalar(0x3000) {
                scalars.append(f)
            } else {
                scalars.append(u)
            }
        }
        return String(scalars)
    }
}

// MARK: - Overflow Helpers

/// Determines scroll axes from overflow style properties.
func overflowScrollAxes(style: ResolvedStyle) -> (scrollX: Bool, scrollY: Bool) {
    let (overflowX, overflowY) = style.computedOverflow
    return (
        scrollX: overflowX == .auto || overflowX == .scroll,
        scrollY: overflowY == .auto || overflowY == .scroll
    )
}

// MARK: - Inline white-space collapsing across a run

/// CSS Text §4.1.1–4.1.3, phase I + the line-box part of phase II, applied
/// *across* an inline formatting context.
///
/// `normalizeWhitespace` only collapses within a single text node, so two adjacent text nodes (`</a>\n<a>`) each
/// contributed their own space and the first text of a block kept the space the markup's indentation put in front of
/// it. That is what made every a reference site nav link paint as `_Home_`: the `<a>`'s own leading/trailing
/// collapsible space was inside its underlined range.
///
/// Callers feed each text chunk through `process` in document order; the state
/// machine drops a collapsible space that follows another collapsible space and
/// the one that starts the run. `trimTrailing` removes the one that ends it.
struct InlineWhitespaceCollapser {
    /// Start of the run == start of a line box: a leading space is removed.
    private var lastWasCollapsibleSpace = true

    mutating func process(_ text: String, whiteSpace: CSSWhiteSpace) -> String {
        switch whiteSpace {
        case .pre, .preWrap, .breakSpaces:
            if let last = text.last { lastWasCollapsibleSpace = isCollapsibleHTMLSpace(last) }
            return text
        case .normal, .nowrap, .preLine:
            break
        }
        var out = text
        if lastWasCollapsibleSpace, out.first == " " { out.removeFirst() }
        guard let last = out.last else { return out }
        lastWasCollapsibleSpace = (last == " " || last == "\n")
        return out
    }

    /// A forced break (`<br>`, a preserved newline) starts a new line box, so the
    /// white space that follows it is again leading white space.
    mutating func hardBreak() { lastWasCollapsibleSpace = true }

    /// An atomic inline (image, inline-block) is not white space.
    mutating func atomic() { lastWasCollapsibleSpace = false }
}

/// Number of collapsible spaces at the very end of `s` (CSS Text §4.1.3: white
/// space at the end of a line box is removed).
func trailingCollapsibleSpaceCount(_ s: String) -> Int {
    var n = 0
    for ch in s.reversed() {
        if isCollapsibleHTMLSpace(ch) { n += 1 } else { break }
    }
    return n
}

/// White-space processing for a text node that forms a line box on its own:
/// phase I collapsing plus the removal of the leading and trailing collapsible
/// space of the line (CSS Text §4.1.3). `<div>\n  hi\n</div>` is "hi", not
/// " hi ", which is worth a whole space of width on every indented markup.
func normalizeStandaloneWhitespace(_ text: String, whiteSpace: CSSWhiteSpace) -> String {
    let normalized = normalizeWhitespace(text, whiteSpace: whiteSpace)
    switch whiteSpace {
    case .normal, .nowrap, .preLine:
        var out = Substring(normalized)
        while out.first == " " { out = out.dropFirst() }
        while out.last == " " { out = out.dropLast() }
        return String(out)
    case .pre, .preWrap, .breakSpaces:
        return normalized
    }
}
