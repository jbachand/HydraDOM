import Foundation
import CoreGraphics
import Darwin

// MARK: - Layout depth (search results page stack overflow, 2026-09-28)
//
// Layout recurses once per box level (`layoutNode` → `layoutElement` →
// `layoutBlockContainer` → `layoutNode` …), so how deep a document can be is
// set by what one level costs on the layout thread's stack. The rule:
//
//  1. Keep the recursive frames flat. Everything a level does before or after
//     its child loop lives in the out-of-line helpers below; the recursive
//     functions hold only references and scalars, never a `ResolvedStyle`
//     (2.7 KB, and Debug gives every temporary its own slot).
//  2. The layout threads get `CSSLayoutEngine.layoutStackSize` (64 MB of
//     virtual memory, touched only as deep as a page goes).
//  3. Depth is bounded by the stack that is left, not by a node count:
//     `maxDepth` is `layoutDepthCeiling` while at least `layoutStackReserve`
//     bytes of the current thread's stack remain, 0 once they do not, so every
//     `depth < maxDepth` guard (layout, measurers, tables, IFC) stops before
//     the guard page. `layoutNode` then lays the box out as one empty block
//     (no descendants) and logs `[Layout] depth limit` once per engine.

extension CSSLayoutEngine {

    /// A depth no document reaches; the real bound is the stack
    /// (`layoutStackReserve`).
    static let layoutDepthCeiling = 1 << 20

    /// Stack a layout level may still need below a `depth < maxDepth` check:
    /// the deepest unguarded stretch (a table or flex level plus the text
    /// measurement at a leaf) in a Debug build, with a margin.
    static let layoutStackReserve = 2 * 1024 * 1024

    /// Bytes left between this frame and the bottom of the current thread's
    /// stack (0 if unknown).
    @inline(never)
    nonisolated static func layoutStackHeadroom() -> Int {
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let size = UInt(pthread_get_stacksize_np(thread))
        guard top > size else { return 0 }
        var marker: UInt8 = 0
        let here = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        let bottom = top - size
        return here > bottom ? Int(here - bottom) : 0
    }

    /// `layoutNode`'s degraded path once the stack is short: the box keeps its
    /// margins, borders, padding, used width and specified height, its
    /// descendants are not laid out.
    @inline(never)
    func layoutBeyondStackLimit(_ node: HNode, availableWidth: CGFloat,
                                parentContentOrigin: CGPoint, depth: Int) -> CGSize {
        if !depthLimitReported {
            depthLimitReported = true
            let tag = node.tagName ?? (node.nodeType == .text ? "#text" : "node")
            let id = node.attributes["id"].map { "#" + $0 } ?? ""
            RenderPerfLog.sentinel("[Layout] depth limit: \(tag)\(id) at depth \(depth), "
                + "stack headroom \(Self.layoutStackHeadroom() / 1024) KB < reserve "
                + "\(Self.layoutStackReserve / 1024) KB; its subtree is laid out as one empty block")
        }
        guard node.nodeType == .element, let boxed = styleMap[node.id] else { return .zero }
        let display = boxed.style.display
        let position = boxed.style.position
        if display == .none || display == .contents || position == .absolute || position == .fixed {
            return .zero
        }
        if let tag = node.tagName, Self.skipTags.contains(tag) { return .zero }
        let box = resolveBoxModel(boxed: boxed, availableWidth: availableWidth)
        let horizontalEdge = box.borderLeft + box.paddingLeft + box.paddingRight + box.borderRight
        let verticalEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        var contentHeight: CGFloat = 0
        if let h = boxed.style.height {
            contentHeight = boxed.style.boxSizing == .borderBox ? max(0, h - verticalEdge) : h
        }
        let frame = CGRect(x: parentContentOrigin.x + box.marginLeft,
                           y: parentContentOrigin.y + box.marginTop,
                           width: box.contentWidth + horizontalEdge,
                           height: contentHeight + verticalEdge)
        results[node.id] = frame
        return CGSize(width: frame.width + box.marginLeft + box.marginRight,
                      height: frame.height + box.marginTop + box.marginBottom)
    }

    /// A closed `details`' content slot adds no height to the flow. Out of line: the getter copies the style in Debug.
    @inline(never)
    func skippedContentCollapsesHeight(_ node: HNode) -> Bool {
        styleMap[node.id]?.style.skippedContentCollapsesHeight == true
    }

    // MARK: layoutElement's non-block formatting contexts
    //
    // Each materialises the one `ResolvedStyle` its layout function takes, in
    // its own frame, so `layoutElement` itself holds none. They are still on
    // the recursion path of their formatting context (a flex item's children
    // are laid out under `layoutFlexElement`), so the style is built by
    // `materializedStyle` straight into one slot: `boxed?.style ??
    // ResolvedStyle()` in place gave each helper ten 2.7 KB Debug temporaries.

    /// The box's style (or the initial one), returned into the caller's slot.
    @inline(never)
    func materializedStyle(_ boxed: BoxedStyle?) -> ResolvedStyle {
        boxed?.style ?? ResolvedStyle()
    }

    @inline(never)
    func layoutTableElement(_ node: HNode, boxed: BoxedStyle?, availableWidth: CGFloat,
                            parentContentOrigin: CGPoint, depth: Int) -> CGSize {
        let style = materializedStyle(boxed)
        return layoutTable(node, style: style, availableWidth: availableWidth,
                           parentContentOrigin: parentContentOrigin, depth: depth)
    }

    @inline(never)
    func layoutInlineBlockElement(_ node: HNode, boxed: BoxedStyle?, availableWidth: CGFloat,
                                  parentContentOrigin: CGPoint, depth: Int) -> CGSize {
        let style = materializedStyle(boxed)
        return layoutInlineBlock(node, style: style, availableWidth: availableWidth,
                                 parentContentOrigin: parentContentOrigin, depth: depth)
    }

    /// `flex` / `inline-flex` (inline-flex: shrink-to-fit like inline-block,
    /// then flex layout of the children).
    @inline(never)
    func layoutFlexElement(_ node: HNode, boxed: BoxedStyle?, inline: Bool, availableWidth: CGFloat,
                           parentContentOrigin: CGPoint, depth: Int) -> CGSize {
        let style = materializedStyle(boxed)
        let width = inline ? shrinkToFitInlineLevelWidth(node, style: style, availableWidth: availableWidth,
                                                         depth: depth) : availableWidth
        return layoutFlexContainer(node, style: style, availableWidth: width,
                                   parentContentOrigin: parentContentOrigin, depth: depth)
    }

    /// `grid` / `inline-grid` (inline-grid: shrink-to-fit like inline-flex).
    @inline(never)
    func layoutGridElement(_ node: HNode, boxed: BoxedStyle?, inline: Bool, availableWidth: CGFloat,
                           parentContentOrigin: CGPoint, depth: Int) -> CGSize {
        let style = materializedStyle(boxed)
        let width = inline ? shrinkToFitInlineLevelWidth(node, style: style, availableWidth: availableWidth,
                                                         depth: depth) : availableWidth
        return layoutGridContainer(node, style: style, availableWidth: width,
                                   parentContentOrigin: parentContentOrigin, depth: depth)
    }

    /// The available width an `inline-flex` / `inline-grid` box is laid out in:
    /// its intrinsic width when `width` is auto, capped by the containing
    /// block minus its margins.
    @inline(never)
    private func shrinkToFitInlineLevelWidth(_ node: HNode, style: ResolvedStyle,
                                             availableWidth: CGFloat, depth: Int) -> CGFloat {
        guard resolveWidth(style: style, availableWidth: availableWidth) == nil else { return availableWidth }
        let intrinsic = measureIntrinsicSize(node, style: style, availableWidth: availableWidth, depth: depth)
        let box = resolveBoxModel(style: style, availableWidth: availableWidth)
        return min(intrinsic.width, availableWidth - box.marginLeft - box.marginRight)
    }

    // MARK: layoutBlockContainer's state and phases

    /// One block container's layout, shared by the phases below. A class, so
    /// the recursive `layoutBlockContainer` frame holds one reference.
    nonisolated final class BlockContainerLayout {
        let node: HNode
        let boxed: BoxedStyle?
        let box: BoxModel
        let contentWidth: CGFloat
        let contentOrigin: CGPoint
        let isDocumentEdgeBox: Bool
        let inFlowChildren: [HNode]
        let groups: [IdentifiedChildGroup]
        let flow: FlowFloatState
        let absQueueMark: Int
        let savedPercentBase: CGFloat?
        var absoluteChildren: [(HNode, ResolvedStyle, CGPoint)] = []

        init(node: HNode, boxed: BoxedStyle?, box: BoxModel, contentWidth: CGFloat,
             contentOrigin: CGPoint, isDocumentEdgeBox: Bool, inFlowChildren: [HNode],
             groups: [IdentifiedChildGroup], flow: FlowFloatState, absQueueMark: Int,
             savedPercentBase: CGFloat?) {
            self.node = node
            self.boxed = boxed
            self.box = box
            self.contentWidth = contentWidth
            self.contentOrigin = contentOrigin
            self.isDocumentEdgeBox = isDocumentEdgeBox
            self.inFlowChildren = inFlowChildren
            self.groups = groups
            self.flow = flow
            self.absQueueMark = absQueueMark
            self.savedPercentBase = savedPercentBase
        }
    }

    /// Before the child loop: box model and used content width, the children
    /// grouped with their collapse offsets, the float state and the children's
    /// percentage-height base (which stays set until `finishBlockContainer`).
    @inline(never)
    func beginBlockContainer(_ node: HNode, boxed: BoxedStyle?, availableWidth: CGFloat,
                             parentContentOrigin: CGPoint, depth: Int) -> BlockContainerLayout {
        let box = resolveBoxModel(boxed: boxed, availableWidth: availableWidth)

        // Clamp block content width to fit within the parent's available width.
        // This provides a responsive fallback when desktop CSS explicit widths
        // exceed the mobile viewport (common when media queries aren't matched).
        let fitWidth = max(0, availableWidth - box.marginLeft - box.marginRight
            - box.borderLeft - box.borderRight - box.paddingLeft - box.paddingRight)
        // ...but only when the width is `auto`. CSS 2.1 §10.3.3: a *declared*
        // width is never shrunk to fit its containing block; the box overflows
        // (and is clipped only if an ancestor's `overflow` says so). Clamping it
        // made `<div style="width:280px">` measure 92 in a 92 px cell where
        // WebKit reports 280.
        var contentWidth = box.hasDeclaredWidth
            ? box.contentWidth
            : max(box.minContentWidth, min(box.contentWidth, fitWidth))
        // A float with `width: auto` is shrink-to-fit (CSS 2.2 §10.3.5), already
        // clamped by min/max-width against the real containing block.
        applyFloatShrinkToFit(node, contentWidth: &contentWidth)

        // Replaced elements (<img> etc.) shrink to their intrinsic width instead of filling the line box (C17).
        // Image/media/frame/svg boxes: CSS 2.2 §10.3.2 through the one replaced-sizing model.
        if usesReplacedSizing(node) {
            contentWidth = replacedBlockContentSize(node, boxed: boxed, availableWidth: availableWidth).width
        } else if !box.hasDeclaredWidth,
                  let w = aspectRatioTransferredWidth(boxed: boxed, box: box, availableWidth: availableWidth) {
            // Sizing 4 §5.1: `width: auto` + a definite height → the ratio
            // gives the width (a02: height 20, ratio 3 → 60).
            contentWidth = w
        } else if isEmptyReplacedElement(node) {
            let rStyle = boxed?.style ?? ResolvedStyle()
            if resolveWidth(style: rStyle, availableWidth: availableWidth) == nil {
                if let control = formControlUsedContentWidth(node, style: rStyle, box: box,
                                                             availableWidth: availableWidth) {
                    contentWidth = control
                } else {
                    let intrinsic = replacedIntrinsicSize(node, style: rStyle, containerWidth: contentWidth)
                    if intrinsic.width > 0 { contentWidth = min(intrinsic.width, contentWidth) }
                }
            }
        } else {
            applyButtonFitContent(node, boxed: boxed, box: box, contentWidth: &contentWidth, depth: depth)
        }

        // Content area origin (after padding + border)
        let contentOrigin = CGPoint(
            x: parentContentOrigin.x + box.marginLeft + box.borderLeft + box.paddingLeft,
            y: parentContentOrigin.y + box.marginTop + box.borderTop + box.paddingTop)

        // Group children into block elements and inline runs (with parent-child margin collapse)
        let style = boxed?.style ?? ResolvedStyle()
        // A table cell establishes a block formatting context (CSS 2.1 §9.4.1), so its children's margins never escape
        // it. a table-layout site's vote arrow (`div.votearrow { margin: 3px 2px 6px }` inside a `display: block`
        // `<a>`) pushed its 3 px top margin out of the cell, and every story row came out 3 px shorter than WebKit's.
        // `<body>` is not in this set: only the root element's margins never collapse (CSS 2.2 §8.3.1) — body's
        // collapse with its first/last child's like any block's.
        let isDocumentEdgeBox = node.nodeType == .document || node.nodeType == .documentFragment
            || node.tagName == "html"
            || node.tagName == "td" || node.tagName == "th"
            || (boxed?.style.display).map { $0 == .tableCell } == true
            || establishesBlockFormattingContext(node, style: style)
        // `flowChildren` = the element's children plus the `::before` / `::after`
        // boxes it generates (CSS Generated Content §2 puts them first and last).
        // A replaced box's DOM children (`<source>`, canvas fallback, …) are not
        // rendered (HTML §15.4).
        let inFlowChildren = replacedSkipsChildren(node) ? []
            : PseudoElementStore.shared.flowChildren(of: node)
        // Margin collapsing reads the children's margins *before* they are laid
        // out, so their percentages have to be used values by now (§8.3).
        resolveWidthDependentValues(ofChildren: inFlowChildren, containingWidth: contentWidth,
                                    depth: depth + 1)
        let groups = mergeFloatsIntoInlineRuns(
            groupChildrenWithOffsets(inFlowChildren, styleMap: styleMap, parentStyle: style,
                                     marginsCanEscape: !isDocumentEdgeBox))

        // Floats, `clear` and float avoidance (CSS 2.2 §9.5): all the per-child
        // work lives in out-of-line helpers on this small state object.
        let flow = beginFlowFloats(node, boxed: boxed, isDocumentEdgeBox: isDocumentEdgeBox)

        let absQueueMark = deferredAbsolutes.count

        // Percentage heights of children resolve against this container's definite content height; `nil` means auto.
        let savedPercentBase = percentHeightBase
        percentHeightBase = definiteContentHeight(style: style, box: box, contentWidth: contentWidth)
            ?? (node.nodeType == .document || node.nodeType == .documentFragment ? viewport.height
                : quirksPercentHeightPassesThrough(style) ? savedPercentBase : nil)

        return BlockContainerLayout(
            node: node, boxed: boxed, box: box, contentWidth: contentWidth,
            contentOrigin: contentOrigin, isDocumentEdgeBox: isDocumentEdgeBox,
            inFlowChildren: inFlowChildren, groups: groups, flow: flow,
            absQueueMark: absQueueMark, savedPercentBase: savedPercentBase)
    }

    /// A `.block` group whose child is not an in-flow block: an absolutely /
    /// fixed positioned child is queued with its static position (where it
    /// would sit in normal flow); a `display: contents` child's children are
    /// laid out as if they were the container's. Returns false for an in-flow
    /// block, which the caller lays out.
    @inline(never)
    func blockChildLeavesFlow(_ child: HNode, childBoxed: BoxedStyle?, block: BlockContainerLayout,
                              cursorY: inout CGFloat, depth: Int) -> Bool {
        let childPos = childBoxed?.style.position ?? .static
        if childPos == .absolute || childPos == .fixed {
            if let childBoxed {
                queueBlockAbsoluteChild(child, boxed: childBoxed, block: block,
                                        staticOrigin: CGPoint(x: block.contentOrigin.x,
                                                              y: block.contentOrigin.y + cursorY))
            }
            return true
        }
        guard childBoxed?.style.display == .contents else { return false }
        // display:contents — recurse into its children as if they were ours
        for grandchild in child.flatTreeChildren {
            let gcSize = layoutNode(
                grandchild,
                availableWidth: block.contentWidth,
                parentContentOrigin: CGPoint(x: block.contentOrigin.x, y: block.contentOrigin.y + cursorY),
                depth: depth + 1
            )
            cursorY += gcSize.height
        }
        return true
    }

    @inline(never)
    private func queueBlockAbsoluteChild(_ child: HNode, boxed: BoxedStyle, block: BlockContainerLayout,
                                         staticOrigin: CGPoint) {
        block.absoluteChildren.append((child, boxed.style, staticOrigin))
    }

    /// An `.inlineRun` group: its line boxes (or, for a run that makes no line
    /// box, the static positions of its out-of-flow members). Returns the
    /// height the run adds to the flow.
    @inline(never)
    func layoutBlockInlineRunGroup(_ nodes: [HNode], block: BlockContainerLayout,
                                   cursorY: CGFloat, depth: Int) -> CGFloat {
        // An inline-level out-of-flow box (`<img style="position:absolute">`) lands in a run, not in a `.block` group,
        // so it used to miss the branch above and be swept up by `collectBlockAbsoluteChildren` below — which runs
        // after the loop and therefore records the *bottom* of the container as its static position. That is how a
        // page's `right: 0` jersey (no `top`) ended up 270 px down the page, over "No Games Today", instead of at the
        // top of the header.
        var flowNodes: [HNode] = []
        for member in nodes where !isOutOfFlowElement(member) {
            flowNodes.append(member)
        }
        if flowNodes.isEmpty || isWhitespaceOnlyInlineRun(flowNodes) {
            // No line box: the static position is where the empty line would put it — the run origin shifted by
            // `text-align` (WebKit: a centred line puts an abspos `<video>` at the middle).
            appendRunOutOfFlowMembers(nodes, to: &block.absoluteChildren,
                                      at: CGPoint(x: block.contentOrigin.x
                                                    + emptyLineStaticOffset(block.boxed,
                                                                            contentWidth: block.contentWidth),
                                                  y: block.contentOrigin.y + cursorY))
            return 0
        }
        // Out-of-flow members stay in the run: the inline formatting context queues them with their place on the line
        // as the static position.
        let runSize = layoutInlineRun(
            nodes,
            availableWidth: block.contentWidth,
            origin: CGPoint(x: block.contentOrigin.x, y: block.contentOrigin.y + cursorY),
            parentNode: block.node,
            depth: depth
        )
        flowNoteInlineRun(flowNodes, flow: block.flow)
        return runSize.height
    }

    /// After the child loop: the remaining out-of-flow children, the parent's
    /// percentage base back, the §8.3.1 last-child margin, floats (§10.6.7),
    /// the rendered legend, then the container's own frame.
    @inline(never)
    func finishBlockContainer(_ block: BlockContainerLayout, cursorY: CGFloat, availableWidth: CGFloat,
                              parentContentOrigin: CGPoint, depth: Int) -> CGSize {
        let node = block.node
        noteTrailingStaticCursor(node, cursorY: cursorY)

        // Also collect absolute children that weren't in groups,
        // including those nested inside display:contents wrappers.
        let staticOrigin = CGPoint(x: block.contentOrigin.x, y: block.contentOrigin.y + cursorY)
        func collectBlockAbsoluteChildren(from nodes: [HNode]) {
            for child in nodes where child.nodeType == .element {
                let childBoxed = styleMap[child.id]
                let childDisplay = childBoxed?.style.display ?? .block
                if childDisplay == .contents {
                    collectBlockAbsoluteChildren(from: child.flatTreeChildren)
                    continue
                }
                let childPos = childBoxed?.style.position ?? .static
                if childPos == .absolute || childPos == .fixed {
                    if let cb = childBoxed, !block.absoluteChildren.contains(where: { $0.0.id == child.id }),
                       !isQueuedOutOfFlow(child) {
                        block.absoluteChildren.append((child, cb.style, staticOrigin))
                    }
                }
            }
        }
        collectBlockAbsoluteChildren(from: block.inFlowChildren)

        // Children are done: restore the parent's percentage base before this
        // container resolves its own height.
        percentHeightBase = block.savedPercentBase
        defer { percentHeightBase = block.savedPercentBase }

        // CSS 2.1 §8.3.1: the last in-flow child's bottom margin collapses out
        // of an auto-height parent instead of extending its content box.
        // (`endFlowFloats` subtracts it — `lastChildBottomCollapse` — then lets
        // clearance keep a self-collapsing last child's margins inside, §8.3.1,
        // and grows a BFC root's auto height to contain its floats, §10.6.7.)
        var cursorY = endFlowFloats(node, boxed: block.boxed, flow: block.flow, groups: block.groups,
                                    marginsCanEscape: !block.isDocumentEdgeBox,
                                    contentTop: block.contentOrigin.y, contentHeight: cursorY)
        if node.tagName == "fieldset" {   // HTML §15.3.13 rendered legend
            cursorY = placeRenderedLegend(node, box: block.box, contentTop: block.contentOrigin.y, cursorY: cursorY)
        }
        if let clamp = block.boxed?.style.lineClamp, clamp > 0 {
            cursorY = lineClampedContentHeight(node, clamp: clamp, contentTop: block.contentOrigin.y, cursorY: cursorY)
        }

        return finalizeBlockFrame(
            node: node, boxed: block.boxed, box: block.box,
            cursorY: cursorY, contentWidth: block.contentWidth,
            availableWidth: availableWidth,
            parentContentOrigin: parentContentOrigin,
            absoluteChildren: block.absoluteChildren,
            absQueueMark: block.absQueueMark,
            depth: depth
        )
    }

    /// Overflow 4 §5 legacy `-webkit-line-clamp` over **block** content (a social site's `line-clamp-3` preview holds
    /// several `<p>`s): WebKit counts the line boxes of the vertical `-webkit-box`'s block descendants in order
    /// (`RenderDeprecatedFlexibleBox::applyLineClamp`) and ends the box after the Nth one; later lines overflow. The
    /// box's own IFC already clamps itself (`CSSInlineFormatting`), which this reproduces. Lines are rebuilt from the
    /// laid-out text fragments / atomic inlines in flat-tree order (a new line starts below the previous one's bottom).
    /// Explicit stack.
    @inline(never)
    func lineClampedContentHeight(_ box: HNode, clamp: Int, contentTop: CGFloat, cursorY: CGFloat) -> CGFloat {
        var lines = 0
        var lineBottom: CGFloat = -.greatestFiniteMagnitude
        var clampBottom: CGFloat?
        var stack: [HNode] = box.flatTreeChildren.reversed()
        func note(_ r: CGRect) -> Bool {
            guard r.height > 0 else { return false }
            if r.minY >= lineBottom - 0.5 {
                if let _ = clampBottom { return true }   // line N + 1 started: done
                lines += 1
                lineBottom = r.maxY
            } else {
                lineBottom = max(lineBottom, r.maxY)
            }
            if lines == clamp { clampBottom = lineBottom }
            return false
        }
        walk: while let n = stack.popLast() {
            if n.nodeType == .text {
                for r in fragmentRects[n.id] ?? [] { if note(r) { break walk } }
                continue
            }
            guard n.nodeType == .element, let st = styleMap[n.id]?.style, st.display != .none else { continue }
            if st.position == .absolute || st.position == .fixed || st.cssFloat != .none { continue }
            if st.display == .inlineBlock || CSSLayoutEngine.replacedElements.contains(n.tagName ?? "") {
                if let r = results[n.id], note(r) { break walk }
                continue
            }
            stack.append(contentsOf: n.flatTreeChildren.reversed())
        }
        guard let bottom = clampBottom, lines >= clamp else { return cursorY }
        return min(cursorY, max(0, bottom - contentTop))
    }
}
