import Foundation
import CoreGraphics

// MARK: - Sticky constraint

/// The rect a `position: sticky` box may move within, plus its sticky insets.
/// The renderer/scroll code keeps the box at its flow position until the
/// scroll offset would push it past `top`/`bottom` (or `left`/`right`), then
/// pins it there, never leaving `containerRect`.
public struct LayoutStickyConstraint: Sendable, Hashable {
    /// Content box of the sticky box's containing block, in document coordinates.
    public let containerRect: CGRect
    /// The box's own position in normal flow, in document coordinates.
    public let flowRect: CGRect
    public let top: CGFloat?
    public let right: CGFloat?
    public let bottom: CGFloat?
    public let left: CGFloat?
    /// The rect the box's border box may move within: the containing block's
    /// content box shrunk by the sticky box's own margins (Position 3 §3.4 —
    /// the margin box stays inside the containing block).
    public var limitRect: CGRect = .zero
    /// The sticky view rectangle at scroll offset 0, document coordinates: the
    /// nearest scrollport (an `overflow` scroll container's padding-box origin
    /// with its content-box size, as WebKit's `constrainingRectForStickyPosition`),
    /// or the viewport.
    public var scrollportRect: CGRect = .zero
    /// The scroll container whose scrollport it is; nil = the viewport.
    public var scrollerID: UUID? = nil
    /// The offset already applied to the layout rect (the stuck position at
    /// scroll offset 0). The renderer's scroll-time offset replaces it.
    public var layoutOffset: CGSize = .zero

    /// Position 3 §3.4, WebKit `StickyPositionViewportConstraints::
    /// computeStickyOffset`: the offset of the box from its normal-flow
    /// position when its scrollport has scrolled by `scroll`.
    public func stickyOffset(scroll: CGPoint) -> CGSize {
        let port = scrollportRect.offsetBy(dx: scroll.x, dy: scroll.y)
        let box = flowRect
        var dx: CGFloat = 0, dy: CGFloat = 0
        if let right {
            var delta = min(0, port.maxX - right - box.maxX)
            let available = min(0, limitRect.minX - box.minX)
            if delta < available { delta = available }
            dx += delta
        }
        if let left {
            var delta = max(0, port.minX + left - box.minX)
            let available = max(0, limitRect.maxX - box.maxX)
            if delta > available { delta = available }
            dx += delta
        }
        if let bottom {
            var delta = min(0, port.maxY - bottom - box.maxY)
            let available = min(0, limitRect.minY - box.minY)
            if delta < available { delta = available }
            dy += delta
        }
        if let top {
            var delta = max(0, port.minY + top - box.minY)
            let available = max(0, limitRect.maxY - box.maxY)
            if delta > available { delta = available }
            dy += delta
        }
        return CGSize(width: dx, height: dy)
    }
}

extension LayoutStickyConstraint {
    /// perf fix (flush layout, 1b): the constraint after the boxes below a boundary moved by `flowDY` and the
    /// containing block moved by `containerDY` / grew by `containerGrowth`.
    func adjusted(flowDY: CGFloat, containerDY: CGFloat, containerGrowth: CGFloat, scrollportDY: CGFloat) -> LayoutStickyConstraint {
        var cont = containerRect.offsetBy(dx: 0, dy: containerDY); cont.size.height += containerGrowth
        var limit = limitRect.offsetBy(dx: 0, dy: containerDY); limit.size.height += containerGrowth
        var c = LayoutStickyConstraint(containerRect: cont, flowRect: flowRect.offsetBy(dx: 0, dy: flowDY),
                                       top: top, right: right, bottom: bottom, left: left)
        c.limitRect = limit
        c.scrollportRect = scrollportRect.offsetBy(dx: 0, dy: scrollportDY)
        c.scrollerID = scrollerID
        c.layoutOffset = layoutOffset
        return c
    }
}

// MARK: - Containing blocks, absolute / fixed / sticky positioning

extension CSSLayoutEngine {

    /// A box establishes a containing block for absolutely positioned descendants when it is positioned, or has a
    /// transform or filter (CSS Position §4, CSS Transforms §3). CSS 2.2 §10.3.7: `width: auto` with `left` or `right`
    /// auto is shrink-to-fit, min(max(preferred minimum, available), preferred), where the *available* width is the
    /// containing block's width with the other offset (or the static position, when both are auto) and the margins
    /// taken out — `left: 40px` in a 100 px containing block leaves 60. Both measurements are unrounded (WebKit keeps
    /// 1/64 px; the `measureIntrinsicSize` path ceils). `nil` for replaced content, which keeps its intrinsic-size
    /// path. Out of line: `layoutPositionedChild` is on the layout recursion path.
    @inline(never)
    func absoluteShrinkToFitWidth(_ child: HNode, style: ResolvedStyle, box: BoxModel,
                                  containingOrigin: CGPoint, containingSize: CGSize,
                                  staticOrigin: CGPoint?, left: CGFloat?, right: CGFloat?,
                                  depth: Int) -> CGFloat? {
        if isEmptyReplacedElement(child) { return nil }
        if let tag = child.tagName, CSSLayoutEngine.replacedElements.contains(tag) { return nil }
        let edgesH = box.borderLeft + box.paddingLeft + box.paddingRight + box.borderRight
        let staticLeft = (staticOrigin?.x ?? containingOrigin.x) - containingOrigin.x
        let leftUsed: CGFloat = left ?? (right != nil ? 0 : staticLeft)
        let rightUsed: CGFloat = right ?? 0
        let available = max(0, containingSize.width - leftUsed - rightUsed
            - box.marginLeft - box.marginRight - edgesH)
        let preferredMinimum = max(0, measureMinContentWidth(
            child, style: style, depth: depth, ignoringSpecifiedWidth: true) - edgesH)
        let preferred = max(preferredMinimum, measureMaxContentWidth(
            child, style: style, depth: depth, ignoringSpecifiedWidth: true) - edgesH)
        var w = min(max(preferredMinimum, available), preferred)
        var minW = resolveMinWidth(style: style, availableWidth: containingSize.width)
        var maxW = resolveMaxWidth(style: style, availableWidth: containingSize.width)
        if style.boxSizing == .borderBox {
            if minW > 0 { minW = max(0, minW - edgesH) }
            if maxW < .greatestFiniteMagnitude { maxW = max(0, maxW - edgesH) }
        }
        w = clampDimension(w, min: minW, max: maxW)
        return w
    }

    nonisolated static let absHeightSizingLegacy = ProcessInfo.processInfo.environment["HYDRADOM_ABS_HEIGHT_SIZING_LEGACY"] == "1"

    func establishesAbsoluteContainingBlock(_ style: ResolvedStyle) -> Bool {
        if style.position != .static { return true }
        // "transform/filter is not `none`" (an identity `translate(0)` counts) and `will-change: transform|filter|…` —
        // Transforms 1 §3, Filter Effects 1 §3, Will Change 1 §and `contain: layout | paint` (also `content` /
        // `strict`), Containment 2 §3.2/§3.4 — folded into `establishesFixedContainingBlock`, so fixed boxes follow
        // too.
        return style.establishesFixedContainingBlock
    }

    /// Route absolutely/fixed positioned children of a just-finalized container.
    ///
    /// - `fixed` boxes go to the initial containing block (the viewport).
    /// - `absolute` boxes are laid out here when this container establishes a
    ///   containing block; otherwise they are deferred so the *nearest
    ///   positioned ancestor* resolves them (C2 / plan §7 item 2).
    ///   Any boxes deferred by descendants are drained at the same time.
    /// `queueMark` is the size of `deferredAbsolutes` when this container began
    /// laying out its children: only entries added after that point belong to
    /// this subtree (an earlier sibling's deferred boxes must not be stolen).
    func placeAbsoluteChildren(
        _ children: [(HNode, ResolvedStyle, CGPoint)],
        containerStyle: ResolvedStyle,
        containingOrigin: CGPoint,
        containingSize: CGSize,
        containerFrame: CGRect,
        queueMark: Int = 0,
        containerNode: HNode? = nil,
        depth: Int
    ) {
        var queued: [PendingAbsolute] = []
        for (node, style, staticOrigin) in children {
            // `display: none` generates no box at all (CSS 2.1 §9.2.4) — the out-of-flow collectors in
            // `CSSLayoutEngine` only test `position`, so a hidden `position: fixed` box was still laid out and still
            // got a rect. a product site's `aside#globalmessage-segment` is `display: none` and was reporting 402x44 at
            // y=-44 (and its `<ul>` 402x724) against WebKit's 0x0.
            if style.display == .none { continue }
            let pending = PendingAbsolute(node: node, style: style,
                                          staticOrigin: staticOrigin, depth: depth)
            if style.position == .fixed {
                fixedBoxes.append(pending)
            } else {
                queued.append(pending)
            }
        }

        guard establishesAbsoluteContainingBlock(containerStyle) else {
            deferredAbsolutes.append(contentsOf: queued)
            return
        }

        // Descendants deferred theirs to us; ours come after so document order
        // is roughly preserved for equal z-index.
        let mark = min(max(0, queueMark), deferredAbsolutes.count)
        let inherited = Array(deferredAbsolutes[mark...])
        deferredAbsolutes.removeSubrange(mark...)
        for pending in inherited + queued {
            // An out-of-flow box's containing block is this positioned
            // ancestor, so its percentage margin/padding and intrinsic width
            // keywords resolve against `containingSize.width` (§8.4).
            resolveWidthDependentValues(pending.node, containingWidth: containingSize.width,
                                        depth: pending.depth)
            let pendingStyle = styleMap[pending.node.id]?.style ?? pending.style
            layoutPositionedChild(
                pending.node, style: pendingStyle,
                containingOrigin: containingOrigin,
                containingSize: containingSize,
                containerFrame: containerFrame,
                staticOrigin: pending.staticOrigin,
                depth: pending.depth
            )
        }
        if let containerNode, !fixedBoxes.isEmpty {
            captureFixedDescendants(of: containerNode, containerStyle: containerStyle,
                                    containingOrigin: containingOrigin,
                                    containingSize: containingSize, containerFrame: containerFrame)
        }
    }

    /// Transforms 1 §3 / Position 3 §2.1 — a box whose `transform` (or `filter`, `will-change: transform`, …) is not
    /// `none` is the containing block of its `position: fixed` descendants too. They were queued for the viewport
    /// (`fixedBoxes`) as they were met; the ones inside this box are taken back and laid out against its padding box,
    /// like an abspos. They are then not in `fixedNodeIDs`, so the renderer leaves them in the transformed ancestor's
    /// view instead of pinning them to the viewport overlay. Loops because laying out a captured box can queue fixed
    /// boxes nested in it. Out of line: callers are on the recursion path.
    @inline(never)
    private func captureFixedDescendants(of containerNode: HNode, containerStyle: ResolvedStyle,
                                         containingOrigin: CGPoint,
                                         containingSize: CGSize, containerFrame: CGRect) {
        guard containerStyle.establishesFixedContainingBlock else { return }
        func isInside(_ node: HNode) -> Bool {
            var p = node.parent
            while let a = p {
                if a == containerNode { return true }
                p = a.parent
            }
            return false
        }
        var rounds = 0
        while rounds < 8 {
            rounds += 1
            var captured: [PendingAbsolute] = []
            var kept: [PendingAbsolute] = []
            for box in fixedBoxes {
                // A top-layer box's containing block is the viewport, whatever its ancestors (HydraTopLayer.swift).
                if isInside(box.node), !HydraTopLayer.isInTopLayer(box.node) { captured.append(box) } else { kept.append(box) }
            }
            guard !captured.isEmpty else { return }
            fixedBoxes = kept
            for pending in captured {
                resolveWidthDependentValues(pending.node, containingWidth: containingSize.width,
                                            depth: pending.depth)
                let savedBase = percentHeightBase
                percentHeightBase = containingSize.height
                layoutPositionedChild(
                    pending.node, style: styleMap[pending.node.id]?.style ?? pending.style,
                    containingOrigin: containingOrigin, containingSize: containingSize,
                    containerFrame: containerFrame, staticOrigin: pending.staticOrigin,
                    depth: pending.depth)
                percentHeightBase = savedBase
            }
        }
    }

    /// Lay out everything whose containing block is the viewport: leftover
    /// absolutes (no positioned ancestor) and every `position: fixed` box.
    func finalizeViewportPositionedBoxes() {
        let icbSize = CGSize(width: viewport.width, height: viewport.height)
        let icbFrame = CGRect(origin: .zero, size: icbSize)

        var guardCount = 0
        while !deferredAbsolutes.isEmpty && guardCount < 8 {
            let pending = deferredAbsolutes
            deferredAbsolutes = []
            for box in pending {
                let savedBase = percentHeightBase
                percentHeightBase = icbSize.height
                resolveWidthDependentValues(box.node, containingWidth: icbSize.width, depth: box.depth)
                layoutPositionedChild(
                    box.node, style: styleMap[box.node.id]?.style ?? box.style,
                    containingOrigin: .zero, containingSize: icbSize,
                    containerFrame: icbFrame,
                    staticOrigin: box.staticOrigin,
                    depth: box.depth
                )
                percentHeightBase = savedBase
            }
            guardCount += 1
        }

        guardCount = 0
        while !fixedBoxes.isEmpty && guardCount < 8 {
            let pending = fixedBoxes
            fixedBoxes = []
            for box in pending {
                let savedBase = percentHeightBase
                percentHeightBase = icbSize.height
                // Document coordinates: a fixed box sits at the viewport-relative
                // offset, which equals the document offset at scroll position 0.
                resolveWidthDependentValues(box.node, containingWidth: icbSize.width, depth: box.depth)
                layoutPositionedChild(
                    box.node, style: styleMap[box.node.id]?.style ?? box.style,
                    containingOrigin: .zero, containingSize: icbSize,
                    containerFrame: icbFrame,
                    staticOrigin: box.staticOrigin,
                    depth: box.depth
                )
                percentHeightBase = savedBase
                fixedNodeIDs.insert(box.node.id)
                markFixedSubtree(box.node)
            }
            // Absolutes nested inside a fixed box resolve against it, not the ICB.
            deferredAbsolutes = []
            guardCount += 1
        }
    }

    /// The renderer pins a whole fixed subtree, so every descendant is flagged — `::before`/`::after` boxes too
    /// (`flowChildren`, so they kept the scrollable document 17 000 px tall under the modal).
    private func markFixedSubtree(_ node: HNode) {
        for child in PseudoElementStore.shared.flowChildren(of: node) {
            fixedNodeIDs.insert(child.id)
            markFixedSubtree(child)
        }
    }

    /// Overflow 3 §3.3 — the viewport takes the root element's `overflow` unless it is `visible` (both axes), in which
    /// case it takes the first `<body>` child's; the element it came from then has a **used** `overflow` of `visible`.
    /// `<html>`'s used value is therefore always `visible`, and `<body>`'s whenever `<html>`'s is. Layout reads used
    /// values, so the engine's own style copies are rewritten here (the computed value `getComputedStyle` reports is
    /// untouched); a propagated `overflow-x: hidden` no longer makes `<body>` a BFC that grows around its last float.
    /// The renderer already never clips either root box.
    func applyViewportOverflowPropagation(root: HNode) {
        func firstElement(_ node: HNode, tag: String) -> HNode? {
            node.flatTreeChildren.first { $0.nodeType == .element && $0.tagName?.lowercased() == tag }
        }
        let html: HNode? = root.tagName?.lowercased() == "html" ? root : firstElement(root, tag: "html")
        guard let html, let htmlBoxed = styleMap[html.id] else { return }
        let htmlOverflow = htmlBoxed.style.computedOverflow
        func makeVisible(_ boxed: BoxedStyle) {
            guard boxed.style.overflow != .visible || boxed.style.overflowX != nil
                    || boxed.style.overflowY != nil else { return }
            boxed.style.overflow = .visible
            boxed.style.overflowX = nil
            boxed.style.overflowY = nil
        }
        let htmlIsVisible = htmlOverflow.x == .visible && htmlOverflow.y == .visible
        makeVisible(htmlBoxed)
        if htmlIsVisible, let body = firstElement(html, tag: "body"), let bodyBoxed = styleMap[body.id] {
            makeVisible(bodyBoxed)
        }
    }

    /// Record a sticky box; its constraint rect is computed once layout is done
    /// (the containing block's height is only known then).
    func noteStickyBox(_ node: HNode, style: ResolvedStyle) {
        guard style.position == .sticky else { return }
        stickyBoxes.append((node, style))
    }

    /// Build one `LayoutStickyConstraint` per sticky box, and apply the offset
    /// the box has at scroll offset 0 to its layout rect.
    ///
    /// Position 3 §3.4: a sticky box is offset from its normal-flow position so that it stays inside
    /// the *sticky view rectangle* — the nearest scrollport (an `overflow` scroll container's, else the viewport's)
    /// inset by its `top`/`right`/`bottom`/ `left` — without its margin box leaving its containing block. At the
    /// initial scroll position that offset is part of the layout result: the layout rect (and so
    /// `getBoundingClientRect`, the element diff and every descendant's rect) carries it. The renderer re-solves on
    /// scroll from the natural `flowRect` and replaces `layoutOffset`, so nothing double-applies. Outer boxes first, so
    /// a nested sticky box is solved at its moved place.
    @inline(never)
    func finalizeStickyConstraints() {
        func depth(_ n: HNode) -> Int {
            var d = 0; var p = n.parent
            while let a = p { d += 1; p = a.parent }
            return d
        }
        let ordered = stickyBoxes.map { ($0.node, $0.style, depth($0.node)) }.sorted { $0.2 < $1.2 }
        let viewportRect = CGRect(origin: .zero, size: CGSize(width: viewport.width, height: viewport.height))
        for (node, _, _) in ordered {
            guard stickyConstraints[node.id] == nil, let flowRect = results[node.id] else { continue }
            let style = styleMap[node.id]?.style ?? ResolvedStyle()

            // Containing block = the content box of the nearest ancestor with a rect.
            var containerRect = viewportRect
            var containerNode: HNode?
            var ancestor = node.parent
            while let a = ancestor {
                if let rect = results[a.id] {
                    containerRect = contentBoxRect(of: a, rect: rect)
                    containerNode = a
                    break
                }
                ancestor = a.parent
            }

            // The nearest scrollport: a scroll container ancestor (used values —
            // a propagated `<body>`/`<html>` overflow belongs to the viewport).
            var scrollport = viewportRect
            var scrollerID: UUID?
            ancestor = node.parent
            while let a = ancestor {
                if let aStyle = styleMap[a.id]?.style, aStyle.isScrollContainer, let rect = results[a.id] {
                    let b = resolveBoxModel(style: aStyle, availableWidth: rect.width)
                    let content = contentBoxRect(of: a, rect: rect)
                    scrollport = CGRect(x: rect.minX + b.borderLeft, y: rect.minY + b.borderTop,
                                        width: content.width, height: content.height)
                    scrollerID = a.id
                    // A containing block that *is* the scroller spans its
                    // scrollable content, not just its box.
                    if containerNode == a {
                        var bottom = containerRect.maxY
                        for c in a.flatTreeChildren { if let r = results[c.id] { bottom = max(bottom, r.maxY) } }
                        containerRect.size.height = bottom - containerRect.minY
                    }
                    break
                }
                if a.tagName?.lowercased() == "html" { break }
                ancestor = a.parent
            }

            let own = resolveBoxModel(style: style, availableWidth: containerRect.width)
            let limit = CGRect(x: containerRect.minX + own.marginLeft,
                               y: containerRect.minY + own.marginTop,
                               width: containerRect.width - own.marginLeft - own.marginRight,
                               height: containerRect.height - own.marginTop - own.marginBottom)
            // Percentages of the sticky view rectangle's size (Position 3 §3.4).
            let w = scrollport.width
            let h = scrollport.height
            var constraint = LayoutStickyConstraint(
                containerRect: containerRect,
                flowRect: flowRect,
                top: style.top ?? style.topPercent.map { $0 * h },
                right: style.right ?? style.rightPercent.map { $0 * w },
                bottom: style.bottom ?? style.bottomPercent.map { $0 * h },
                left: style.left ?? style.leftPercent.map { $0 * w }
            )
            constraint.limitRect = limit
            constraint.scrollportRect = scrollport
            constraint.scrollerID = scrollerID
            let offset = constraint.stickyOffset(scroll: .zero)
            constraint.layoutOffset = offset
            stickyConstraints[node.id] = constraint
            if offset != .zero { offsetStickySubtree(node, dx: offset.width, dy: offset.height) }
        }
    }

    /// Content box of an already laid-out box, document coordinates.
    private func contentBoxRect(of node: HNode, rect: CGRect) -> CGRect {
        let st = styleMap[node.id]?.style ?? ResolvedStyle()
        let box = resolveBoxModel(style: st, availableWidth: rect.width)
        return CGRect(
            x: rect.origin.x + box.borderLeft + box.paddingLeft,
            y: rect.origin.y + box.borderTop + box.paddingTop,
            width: max(0, rect.width - box.borderLeft - box.paddingLeft - box.paddingRight - box.borderRight),
            height: max(0, rect.height - box.borderTop - box.paddingTop - box.paddingBottom - box.borderBottom))
    }

    /// `offsetSubtree` for a stuck box: everything inside travels with it except
    /// viewport-anchored fixed boxes (their containing block did not move).
    private func offsetStickySubtree(_ node: HNode, dx: CGFloat, dy: CGFloat) {
        if fixedNodeIDs.contains(node.id) { return }
        if var rect = results[node.id] {
            rect.origin.x += dx; rect.origin.y += dy
            results[node.id] = rect
        }
        if var frags = fragmentRects[node.id] {
            for i in frags.indices { frags[i] = frags[i].offsetBy(dx: dx, dy: dy) }
            fragmentRects[node.id] = frags
        }
        if var boxes = inlinePaintBoxes[node.id] {
            for i in boxes.indices { boxes[i] = boxes[i].offsetBy(dx: dx, dy: dy) }
            inlinePaintBoxes[node.id] = boxes
        }
        if let run = runFrames[node.id] { runFrames[node.id] = run.offsetBy(dx: dx, dy: dy) }
        for child in PseudoElementStore.shared.flowChildren(of: node) {
            offsetStickySubtree(child, dx: dx, dy: dy)
        }
    }

    // MARK: - Percentage heights

    /// The specified height, with percentages resolved against the containing
    /// block's *definite* height. Returns nil when the height is `auto` or when
    /// a percentage cannot resolve because the containing block's height is auto.
    func resolveHeightAgainstCB(style: ResolvedStyle) -> CGFloat? {
        if style.heightPercent != nil || style.heightCalcExpr != nil {
            guard let base = percentHeightBase else { return nil }
            return resolveHeight(style: style, availableHeight: base)
        }
        return style.height
    }

    func resolveMinHeightAgainstCB(style: ResolvedStyle) -> CGFloat {
        if style.minHeightPercent != nil || style.minHeightCalcExpr != nil {
            guard let base = percentHeightBase else { return 0 }
            return resolveMinHeight(style: style, availableHeight: base)
        }
        return style.minHeight ?? 0
    }

    func resolveMaxHeightAgainstCB(style: ResolvedStyle) -> CGFloat {
        if style.maxHeightPercent != nil || style.maxHeightCalcExpr != nil {
            guard let base = percentHeightBase else { return CGFloat.greatestFiniteMagnitude }
            return resolveMaxHeight(style: style, availableHeight: base)
        }
        return style.maxHeight ?? CGFloat.greatestFiniteMagnitude
    }

    /// The definite content height a container offers its children as the
    /// percentage base, or nil when the container's own height is auto.
    ///
    /// `contentWidth` is the box's used content width when the caller knows it: with `height: auto` (or a percentage
    /// that cannot resolve) and an `aspect-ratio`, the height the ratio gives that definite width is definite too
    /// (Sizing 4 §5.2 / §4.1 "definite size"); before, this was nil and a child's `height: 100%` laid out as auto (an
    /// img left at its natural 40x30). `forPercentages` picks which height, measured against WKWebView:
    ///   - true (a child's percentage base in a block, inline-block or flex
    ///     container): WebKit's `availableLogicalHeightForPercentageComputation`
    ///     takes `blockSizeFromAspectRatio` as is: the ratio's *border-box*
    ///     height, padding and borders not removed and min/max-height not
    ///     applied (padding 10, 120 wide, 4/3: a 50% child is 55, not 45);
    ///   - false (a column flex container's main size, grid row sizing, gaps):
    ///     the used content height, `aspectRatioContentHeight` clamped by
    ///     min/max-height like `finalizeBlockFrame`.
    /// `HYDRADOM_ASPECT_PERCENT_BASE_LEGACY=1` = the old nil.
    func definiteContentHeight(style: ResolvedStyle, box: BoxModel, contentWidth: CGFloat? = nil,
                               forPercentages: Bool = true) -> CGFloat? {
        let vertEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        guard let h = resolveHeightAgainstCB(style: style) else {
            guard let contentWidth else { return nil }
            return aspectRatioDefiniteHeight(style: style, box: box, contentWidth: contentWidth,
                                             forPercentages: forPercentages)
        }
        return style.boxSizing == .borderBox ? max(0, h - vertEdge) : h
    }

    /// `definiteContentHeight`'s `aspect-ratio` case (out of line: no extra
    /// frame on the layout recursion).
    @inline(never)
    func aspectRatioDefiniteHeight(style: ResolvedStyle, box: BoxModel, contentWidth: CGFloat,
                                   forPercentages: Bool) -> CGFloat? {
        guard let ar = style.aspectRatio, ar > 0, !Self.aspectPercentBaseLegacy else { return nil }
        let vertEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        let contentH = aspectRatioContentHeight(style: style, box: box, contentWidth: contentWidth)
        let result: CGFloat
        if forPercentages {
            result = contentH + vertEdge
        } else {
            var minH = resolveMinHeightAgainstCB(style: style)
            var maxH = resolveMaxHeightAgainstCB(style: style)
            if style.boxSizing == .borderBox {
                if minH > 0 { minH = max(0, minH - vertEdge) }
                if maxH < .greatestFiniteMagnitude { maxH = max(0, maxH - vertEdge) }
            }
            result = clampDimension(contentH, min: minH, max: maxH)
        }
        if Self.aspectPercentBaseDebug {
            print("[AspectPercentBase] width=\(contentWidth) ratio=\(ar) percentages=\(forPercentages) -> \(result)")
        }
        return result
    }

    nonisolated static let aspectPercentBaseLegacy =
        ProcessInfo.processInfo.environment["HYDRADOM_ASPECT_PERCENT_BASE_LEGACY"] == "1"
    nonisolated static let aspectPercentBaseDebug =
        ProcessInfo.processInfo.environment["HYDRADOM_ASPECT_PERCENT_BASE_DEBUG"] == "1"

    // MARK: - Replaced element intrinsic sizing (plan §7 item 1 / C17)

    /// Intrinsic size of a replaced element (`<img>`, `<video>`, `<canvas>`, …).
    ///
    /// Sources, in order:
    ///   1. `__intrinsicWidth` / `__intrinsicHeight` attributes — written by the
    ///      renderer's image-decode callback (`DOMNode` lives in Vendor/JeffJS,
    ///      so the slot is an attribute rather than a stored property).
    ///   2. the HTML `width` / `height` attributes,
    ///   3. one of those plus `aspect-ratio`,
    ///   4. nothing: width = container width, height 0 (not `contentWidth / 2`).
    /// The intrinsic pixel size the renderer stamped on this node after decoding
    /// its bytes (`__intrinsicwidth`/`__intrinsicheight`), falling back to the
    /// HTML `width`/`height` attributes. `nil` when nothing is known yet.
    func replacedStampedIntrinsicSize(_ node: HNode) -> CGSize? {
        func attr(_ name: String) -> CGFloat? {
            guard let raw = node.attributes[name] else { return nil }
            let cleaned = raw.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "px", with: "")
            guard let v = Double(cleaned), v.isFinite, v > 0 else { return nil }
            return CGFloat(v)
        }
        let w = attr("__intrinsicwidth") ?? attr("width")
        let h = attr("__intrinsicheight") ?? attr("height")
        guard let w, let h else { return nil }
        return CGSize(width: w, height: h)
    }

    /// width / height of the intrinsic ratio: the decoded image's, `aspect-ratio`,
    /// or the HTML attributes'.
    func replacedIntrinsicRatio(_ node: HNode, style: ResolvedStyle) -> CGFloat? {
        if let size = replacedStampedIntrinsicSize(node), size.height > 0 {
            return size.width / size.height
        }
        if let ar = style.aspectRatio, ar > 0 { return ar }
        return nil
    }

    func replacedIntrinsicSize(
        _ node: HNode,
        style: ResolvedStyle,
        containerWidth: CGFloat
    ) -> CGSize {
        func attr(_ name: String) -> CGFloat? {
            // `DOMNode.setAttribute` lower-cases every name, so the renderer's
            // `__intrinsicWidth` stamp is stored as `__intrinsicwidth`; look under
            // both spellings rather than silently missing it.
            guard let raw = node.attributes[name] ?? node.attributes[name.lowercased()] else { return nil }
            let cleaned = raw.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "px", with: "")
            guard let v = Double(cleaned), v.isFinite, v >= 0 else { return nil }
            return CGFloat(v)
        }

        var w = attr("__intrinsicWidth") ?? attr("width")
        var h = attr("__intrinsicHeight") ?? attr("height")
        let ratio: CGFloat?
        if let iw = attr("__intrinsicWidth"), let ih = attr("__intrinsicHeight"), ih > 0 {
            ratio = iw / ih
        } else if let ar = style.aspectRatio, ar > 0 {
            ratio = ar
        } else if let aw = attr("width"), let ah = attr("height"), ah > 0 {
            ratio = aw / ah
        } else {
            ratio = nil
        }

        // CSS sizing of replaced elements: an explicit CSS width/height wins.
        let cssWidth = resolveWidth(style: style, availableWidth: containerWidth)
        let cssHeight = resolveHeightAgainstCB(style: style)
        if let cssW = cssWidth { w = cssW }
        if let cssH = cssHeight { h = cssH }
        // CSS 2.2 §10.6.2 / §10.3.2: with one specified dimension the other comes from the ratio, not the natural size.
        // The ratio maps *content* sizes: a border-box length loses its edges first, and a percentage is left alone
        // (the height callers pass the resolved content width as `containerWidth`, so it would resolve twice).
        if let ratio, ratio > 0 {
            let borderBox = style.boxSizing == .borderBox
            if let cssW = cssWidth, cssHeight == nil, style.widthPercent == nil, style.widthCalcExpr == nil {
                let edges = borderBox ? style.padding.left + style.padding.right
                    + (style.border.leftWidth ?? style.border.width)
                    + (style.border.rightWidth ?? style.border.width) : 0
                h = Swift.max(0, cssW - edges) / ratio
            }
            if let cssH = cssHeight, cssWidth == nil, style.heightPercent == nil, style.heightCalcExpr == nil {
                let edges = borderBox ? style.padding.top + style.padding.bottom
                    + (style.border.topWidth ?? style.border.width)
                    + (style.border.bottomWidth ?? style.border.width) : 0
                w = Swift.max(0, cssH - edges) * ratio
            }
        }

        if w == nil, let h, let ratio, ratio > 0 { w = h * ratio }
        if h == nil, let w, let ratio, ratio > 0 { h = w / ratio }

        // Responsive clamp: an image with no declared width shrinks to its container and keeps its ratio. A *declared*
        // width (CSS or the HTML attribute) is honoured and allowed to overflow, which is what CSS says and what WebKit
        // does — clamping it shrank a table-layout site's `<img width="18">` to the 14 px content box of the
        // `width:18px;padding-right:4px` cell it sits in, and that fed straight back into the column width.
        let widthIsDeclared = resolveWidth(style: style, availableWidth: containerWidth) != nil
            || node.attributes["width"] != nil
        if let ww = w, ww > containerWidth, containerWidth > 0, !widthIsDeclared {
            let scale = containerWidth / ww
            w = containerWidth
            if let hh = h { h = hh * scale }
        }
        // `max-width` on a replaced element shrinks it *and* its height, keeping
        // the ratio (CSS 2.1 §10.4). This is the rule (`img { max-width: 100% }`)
        // that keeps a declared-width image inside its column on real pages, so it
        // has to exist before the clamp above can be limited to undeclared widths.
        let maxW = resolveMaxWidth(style: style, availableWidth: containerWidth)
        if maxW.isFinite, maxW > 0, let ww = w, ww > maxW {
            let scale = maxW / ww
            w = maxW
            if let hh = h, resolveHeightAgainstCB(style: style) == nil { h = hh * scale }
        }

        // Form controls have an intrinsic width from `size`/`cols`; without it an
        // unstyled <input> filled its container (402 px vs WebKit's 154 px).
        if w == nil {
            let controlBox = resolveBoxModel(style: style, availableWidth: containerWidth)
            if let cw = controlIntrinsicContentWidth(node, style: style, box: controlBox) {
                // Never shrunk to the containing block.
                w = cw
            }
        }

        return CGSize(width: w ?? containerWidth, height: h ?? 0)
    }

    /// A `<button>` centres its content box vertically: WebKit's `RenderButton` puts the children in an anonymous block
    /// it keeps centred, so a one-line button stretched next to a two-line one has its label in the middle, not at the
    /// top. Everything else (a `<div>`) leaves the content at the top. CSS Transforms §3: `transform` never affects
    /// layout, but every geometry API (`getBoundingClientRect`, `getClientRects`, hit testing) reports the
    /// *transformed* border box, and a transform on an ancestor applies to every descendant. This post-pass walks the
    /// tree once with the accumulated matrix and records the mapped bounds for every box under a transform. a
    /// table-layout site's `.votearrow { transform: scale(1.3) }` is the canonical case: a 10x10 box that WebKit
    /// reports as 13x13.
    func computeVisualRects(_ root: HNode) {
        // the full Transforms 1/2 model (Style/CSSTransform.swift). Each box's current transformation matrix in
        // document coordinates is its parent's matrix for children · the box's own
        // T(origin)·translate·rotate·scale·<transform>·T(−origin); a parent's matrix for children adds its
        // `perspective` (about `perspective-origin`) and, unless it is `preserve-3d`, flattens (Transforms 2 §6). `nil`
        // = identity (nothing above is transformed).
        computeVisualRects(root, inherited: nil, active: false)
    }

    /// `computeVisualRects` from `root` down, starting from the matrix and the
    /// "a transformed ancestor exists" state its parent hands down (perf fix:
    /// flush cost — an incremental relayout recomputes only the subtrees it
    /// laid out, `computeVisualRects(subtree:)`).
    private func computeVisualRects(_ root: HNode, inherited rootInherited: CSSMatrix3D?, active rootActive: Bool) {
        typealias M = CSSMatrix3D
        var stack: [(HNode, M?, Bool)] = [(root, rootInherited, rootActive)]
        var visited = 0
        while let (node, inherited, active) = stack.popLast() {
            visited += 1
            if visited > 200_000 { break }
            let step = visualRectStep(node, inherited: inherited, active: active)
            if let rect = step.visualRect { visualRects[node.id] = rect }
            for child in node.flatTreeChildren { stack.append((child, step.forChildren, step.active)) }
        }
    }

    /// The visual rects of `subtree` (a box of a finished layout, `results`
    /// holding every box) exactly as `computeVisualRects(documentRoot)` gives
    /// them: the state handed to `subtree` is folded down its ancestor chain.
    func computeVisualRects(subtree: HNode) {
        var chain: [HNode] = []
        var cur = subtree.parent
        while let c = cur { chain.append(c); cur = c.parent }
        var inherited: CSSMatrix3D?
        var active = false
        for a in chain.reversed() {
            let step = visualRectStep(a, inherited: inherited, active: active)
            inherited = step.forChildren
            active = step.active
        }
        computeVisualRects(subtree, inherited: inherited, active: active)
    }

    /// One node of the `computeVisualRects` walk: its transformed bounds (if a
    /// transform applies at or above it) and the state for its children.
    private func visualRectStep(_ node: HNode, inherited: CSSMatrix3D?, active: Bool)
        -> (visualRect: CGRect?, forChildren: CSSMatrix3D?, active: Bool) {
        typealias M = CSSMatrix3D
        var forChildren = inherited
        var isActive = active
        var visual: CGRect?
        if node.nodeType == .element, let rect = results[node.id] {
            var own = inherited
            if let style = styleMap[node.id]?.style {
                if CSSTransformGeometry.isTransformable(style, tag: node.tagName),
                   let local = style.transformMatrix(borderBox: rect.size) {
                    let abs = M.translate(Double(rect.minX), Double(rect.minY)) * local
                        * M.translate(-Double(rect.minX), -Double(rect.minY))
                    own = (inherited ?? .identity) * abs
                    isActive = true
                }
                forChildren = own
                let preserves = style.usedPreserve3D
                if let pp = style.perspectiveMatrix(borderBox: rect.size) {
                    let abs = M.translate(Double(rect.minX), Double(rect.minY)) * pp
                        * M.translate(-Double(rect.minX), -Double(rect.minY))
                    forChildren = (forChildren ?? .identity) * (preserves ? .identity : .flatten) * abs
                } else if let f = forChildren, !preserves {
                    forChildren = f * .flatten
                }
            }
            if isActive, let g = own { visual = g.bounds(of: rect) }
        } else if isActive, let g = inherited, let rect = results[node.id] {
            visual = g.bounds(of: rect)
        }
        return (visual, forChildren, isActive)
    }

    /// Post-layout pass: every `<button>` in the tree, whatever path sized it
    /// (block, inline-block, flex item stretched in phase 4), centres its
    /// content box. Doing it once at the end means the flex stretch has already
    /// happened, which is exactly the case that shows — a one-line button in a
    /// row with a two-line one.
    func centreButtonContents(_ root: HNode) {
        var stack: [HNode] = [root]
        var visited = 0
        while let node = stack.popLast() {
            visited += 1
            if visited > 200_000 { break }
            if node.tagName == "button", let frame = results[node.id] {
                let style = styleMap[node.id]?.style ?? ResolvedStyle()
                let box = resolveBoxModel(style: style, availableWidth: frame.width)
                centreButtonContent(
                    node,
                    contentTop: frame.minY + box.borderTop + box.paddingTop,
                    contentHeight: max(0, frame.height - box.borderTop - box.paddingTop
                                          - box.paddingBottom - box.borderBottom))
                continue
            }
            for child in node.flatTreeChildren where child.nodeType == .element { stack.append(child) }
        }
    }

    func centreButtonContent(_ node: HNode, contentTop: CGFloat, contentHeight: CGFloat) {
        guard node.tagName == "button", contentHeight > 0 else { return }
        // The inner block's shift (`buttonInnerBlockShift`, shared with the baseline): whole pixels for content with
        // height, the exact middle for an empty inner block.
        let dy = buttonInnerBlockShift(node, contentTop: contentTop, contentHeight: contentHeight)
        guard dy > 0 else { return }
        for child in PseudoElementStore.shared.flowChildren(of: node) { offsetSubtree(child, dx: 0, dy: dy) }
    }

    /// `<textarea>`'s intrinsic content height: `rows` (HTML default 2) line
    /// boxes of the control's own font.
    func textareaIntrinsicContentHeight(_ node: HNode, style: ResolvedStyle) -> CGFloat {
        let rows = max(1, Int(node.attributes["rows"]?.trimmingCharacters(in: .whitespaces) ?? "") ?? 2)
        var lineH = style.lineHeight
        #if canImport(UIKit)
        if lineH == nil, let measurer = textMeasurer as? CoreTextMeasurer {
            lineH = CoreTextMeasurer.normalLineHeight(measurer.buildFont(
                fontFamily: style.fontFamily, fontWeight: style.fontWeight,
                fontStyle: style.fontStyle, size: max(0.01, style.fontSize ?? 16)))
        }
        #endif
        return (lineH ?? ((style.fontSize ?? 16) * 1.4)) * CGFloat(rows)
    }

    /// True when the node is a replaced element with no laid-out children.
    ///
    /// A `<select>` always qualifies: its `<option>`s are the control's data,
    /// so the closed menulist is sized from its own intrinsics whatever the DOM
    /// under it looks like.
    ///
    /// Media, canvas, frame and image elements are replaced whatever DOM children they have: `<source>`/`<track>`,
    /// canvas fallback and legacy iframe text are never rendered. An `<object>` is replaced only while it shows its
    /// resource.
    nonisolated static let textareaChildrenLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_TEXTAREA_CHILDREN_LEGACY"] == "1"
        if on { print("[Layout] textarea text children laid out as boxes (HYDRADOM_TEXTAREA_CHILDREN_LEGACY=1)") }
        return on
    }()

    func isEmptyReplacedElement(_ node: HNode) -> Bool {
        guard let tag = node.tagName else { return false }
        if tag == "select" { return true }
        // A `<textarea>`'s text children are its default value, never boxes (HTML §4.10.11): it is sized from
        // `rows` / `cols` with or without text (WebKit: `rows=2` with "area" is two lines tall, as an empty one).
        // Was: a textarea with text laid out its text as a block, one line tall. `HYDRADOM_TEXTAREA_CHILDREN_LEGACY=1` = old.
        if tag == "textarea", !Self.textareaChildrenLegacy { return true }
        if CSSLayoutEngine.childlessReplacedTags.contains(tag) { return true }
        if tag == "object" { return StyleResolver.objectIsReplaced(node) }
        return CSSLayoutEngine.replacedElements.contains(tag) && node.flatTreeChildren.isEmpty
    }

    // MARK: - Invalidation

    /// Layout is a pure function of (DOM, styles, viewport), so there is no
    /// per-node cache to drop: after the renderer writes `__intrinsicWidth` /
    /// `__intrinsicHeight` onto a decoded `<img>` (or any other intrinsic size
    /// changes), the app re-runs `computeLayoutOnLargeStack` and the new rects
    /// flow through. This entry point exists so call sites read clearly and so a
    /// future incremental engine can hook in without touching callers.
    func invalidateNode(_ id: UUID) {
        results.removeValue(forKey: id)
        fragmentRects.removeValue(forKey: id)
    }
}

// MARK: - Used insets (CSS 2.2 §9.3.2, Values 4 §10.1)

enum CSSInsetSide { case top, right, bottom, left }

extension ResolvedStyle {
    /// The used px of one inset, nil when it is `auto`. A percentage — plain or inside a `calc()` (`calc(10% + 5px)`,
    /// 06-7) — resolves against `base`; with `base == nil` (a containing block height that depends on content, §9.3.2)
    /// it behaves as `
    func usedInset(_ side: CSSInsetSide, base: CGFloat?) -> CGFloat? {
        let px: CGFloat?, percent: CGFloat?, calc: CSSCalcValue?
        switch side {
        case .top: px = top; percent = topPercent; calc = insetCalc?.top
        case .right: px = right; percent = rightPercent; calc = insetCalc?.right
        case .bottom: px = bottom; percent = bottomPercent; calc = insetCalc?.bottom
        case .left: px = left; percent = leftPercent; calc = insetCalc?.left
        }
        if let px { return px }
        guard let base else { return nil }
        if let calc { return calc.evaluate(percentBase: Double(base)).map { CGFloat($0) } ?? 0 }
        return percent.map { $0 * base }
    }

    /// True when the inset is not `auto`.
    func hasInset(_ side: CSSInsetSide) -> Bool {
        switch side {
        case .top: return top != nil || topPercent != nil || insetCalc?.top != nil
        case .right: return right != nil || rightPercent != nil || insetCalc?.right != nil
        case .bottom: return bottom != nil || bottomPercent != nil || insetCalc?.bottom != nil
        case .left: return left != nil || leftPercent != nil || insetCalc?.left != nil
        }
    }
}

// MARK: - Relative offsets of flex items and table cells

extension CSSLayoutEngine {

    /// True when the node's box parent (skipping `display: contents`) is a
    /// flex container.
    func isFlexItem(_ node: HNode) -> Bool {
        var ancestor = node.parent
        while let a = ancestor {
            guard let boxed = styleMap[a.id] else { return false }
            switch boxed.style.display {
            case .contents: ancestor = a.parent
            case .flex, .inlineFlex: return true
            default: return false
            }
        }
        return false
    }

    /// Position 3 §3.1: relative offsets of flex items, after phase 4 placed
    /// them (percentages against the container's content box).
    @inline(never)
    func applyFlexItemRelativeOffsets(_ nodes: [HNode], containerWidth: CGFloat) {
        for node in nodes {
            guard let boxed = styleMap[node.id], boxed.style.position == .relative else { continue }
            let off = relativeOffset(style: boxed.style, availableWidth: containerWidth,
                                     rtl: containingBlockIsRTL(of: node))
            if off != .zero { offsetSubtree(node, dx: off.width, dy: off.height) }
        }
    }
}

// MARK: - Cross-axis auto margins of flex items (Flexbox §8.1)

extension CSSLayoutEngine {
    /// (start, end) cross-axis margins that are `auto`. Out of line and read
    /// through the boxed style, so the flex frame does not copy a style.
    @inline(never)
    func crossAxisAutoMargins(_ node: HNode, isRow: Bool) -> (Bool, Bool) {
        guard let boxed = styleMap[node.id] else { return (false, false) }
        return isRow ? (boxed.style.marginAutoTop, boxed.style.marginAutoBottom)
                     : (boxed.style.marginAutoLeft, boxed.style.marginAutoRight)
    }
}

// MARK: - Inline-axis margins of block-level boxes (CSS 2.2 §10.3.3)

extension CSSLayoutEngine {

    /// True when the containing block of an in-flow box (its nearest ancestor that is not `display: contents`) is
    /// right-to-left. CSS 2.2 §10.3.3 and §10.3.7 resolve over-constrained margins by *the containing block's*
    func containingBlockIsRTL(of node: HNode) -> Bool {
        var ancestor = node.parent
        while let a = ancestor {
            if let boxed = styleMap[a.id] {
                if boxed.style.display == .contents { ancestor = a.parent; continue }
                return boxed.style.direction == .rtl
            }
            ancestor = a.parent
        }
        return false
    }

    /// The x of a block-level box's border box, relative to its containing
    /// block's content left, or nil when it stays at `margin-left`.
    ///
    /// CSS 2.2 §10.3.3 as WebKit implements it (`RenderBox::
    /// computeInlineDirectionMargins`), in the containing block's inline
    /// direction (start = left in ltr, right in rtl), with `W` the border-box
    /// width and `C` the containing block width:
    /// 1. both margins `auto` and W < C (or `text-align: -webkit-center` on
    ///    the parent with neither auto): the margin box is centred;
    /// 2. only margin-end `auto` and W < C: margin-start is used, the end absorbs;
    /// 3. only margin-start `auto` and W < C: margin-end is used, the start
    ///    absorbs all the free space (`margin-left: auto; margin-right: 0`
    ///    pushes the box to the right edge — c)
    /// 4. otherwise (no auto margin, or W ≥ C) `auto` is 0, margin-start is
    ///    used and margin-end is ignored — so in an **rtl** containing block an
    ///    over-constrained box is placed from the right. Boxes that are not block-level (`display: inline`, table
    ///    cells, the inline-level containers) keep the old both-auto centring. Out of line: `layoutBlockContainer` is
    ///    on the recursion path.
    @inline(never)
    func blockInlineAxisOffset(_ node: HNode, style: ResolvedStyle, box: BoxModel,
                               borderBoxWidth: CGFloat, contentWidth: CGFloat,
                               availableWidth: CGFloat) -> CGFloat? {
        if isFloatingNode(node) { return nil }
        let webkitCentred = !style.marginAutoLeft && !style.marginAutoRight
            && isWebkitCentredBlockChild(node, style: style)
        switch style.display {
        case .block, .listItem, .flex, .grid, .table:
            break
        default:
            guard (style.marginAutoX || webkitCentred), contentWidth < availableWidth else { return nil }
            return style.marginAutoX
                ? (availableWidth - borderBoxWidth) / 2
                : max(0, (availableWidth - borderBoxWidth - box.marginLeft - box.marginRight) / 2) + box.marginLeft
        }
        let rtl = containingBlockIsRTL(of: node)
        let startAuto = rtl ? style.marginAutoRight : style.marginAutoLeft
        let endAuto = rtl ? style.marginAutoLeft : style.marginAutoRight
        // An `auto` side's px field is 0.
        let startW = startAuto ? 0 : (rtl ? box.marginRight : box.marginLeft)
        let endW = endAuto ? 0 : (rtl ? box.marginLeft : box.marginRight)
        let fits = borderBoxWidth < availableWidth
        let marginStart: CGFloat
        if (startAuto && endAuto && fits) || webkitCentred {
            marginStart = max(0, (availableWidth - borderBoxWidth - startW - endW) / 2) + startW
        } else if endAuto && fits {
            marginStart = startW
        } else if startAuto && fits {
            marginStart = availableWidth - borderBoxWidth - endW
        } else {
            marginStart = startW
        }
        let x = rtl ? availableWidth - borderBoxWidth - marginStart : marginStart
        return abs(x - box.marginLeft) > 0.001 ? x : nil
    }
}

// MARK: - Baselines

extension CSSLayoutEngine {

    /// Distance from a box's margin-box top to the baseline of its first line
    /// of text, using the CoreText ascent of the first text-bearing descendant.
    /// Returns the box's bottom margin edge when it has no text (CSS Flexbox
    /// §8.5: a box with no baseline uses its bottom margin edge).
    func firstBaselineOffset(_ node: HNode, style: ResolvedStyle) -> CGFloat {
        let box = resolveBoxModel(style: style, availableWidth: results[node.id]?.width ?? 0)
        let top = box.marginTop + box.borderTop + box.paddingTop

        if let measurer = textMeasurer as? CoreTextMeasurer,
           let textOwner = firstTextBearingNode(node) {
            let boxed = styleMap[textOwner.id]
            let ascent = measurer.firstLineAscent(boxedStyle: boxed)
            if ascent > 0 {
                // Text that starts below this box's own content top (e.g. inside
                // a nested block) contributes that extra offset too.
                var extra: CGFloat = 0
                if let ownerRect = results[textOwner.id], let selfRect = results[node.id] {
                    extra = max(0, ownerRect.origin.y - (selfRect.origin.y + box.borderTop + box.paddingTop))
                }
                return top + extra + ascent
            }
        }
        return (results[node.id]?.height ?? 0) + box.marginTop + box.marginBottom
    }

    /// The nearest descendant (in document order) whose parent styles the first
    /// run of non-whitespace text.
    private func firstTextBearingNode(_ node: HNode) -> HNode? {
        var stack: [HNode] = [node]
        while let current = stack.popLast() {
            if current.nodeType == .text,
               let t = current.textContent, !t.allSatisfy({ $0.isWhitespace }) {
                return current.parent ?? current
            }
            if current.nodeType == .element,
               let tag = current.tagName,
               CSSLayoutEngine.skipTags.contains(tag) { continue }
            for child in current.flatTreeChildren.reversed() { stack.append(child) }
        }
        return nil
    }
}

// MARK: - Absolutely positioned boxes: §10.3.7 / §10.3.8 / §10.6.4 / §10.6.5
// Out of line: `layoutPositionedChild` is on the layout recursion path.

/// One axis of an absolutely positioned box, in the containing block's
/// coordinates (0 = the CB's padding edge). `nil` = `auto`.
struct AbsAxisInput {
    var cb: CGFloat
    var start: CGFloat?          // left / top
    var end: CGFloat?            // right / bottom
    var size: CGFloat?           // content width / height
    var marginStart: CGFloat?
    var marginEnd: CGFloat?
    var edges: CGFloat           // border + padding on the axis
    var staticStart: CGFloat     // static position of the margin edge
    /// Over-constrained: `end` wins and `start` is ignored (the inline axis of
    /// an rtl containing block, CSS 2.2 §10.3.7).
    var endWins: Bool
    /// Two `auto` margins with negative free space: the inline axis sets the start-side margin to 0 (§10.3.7); the
    /// block axis keeps them equal even when negative.
    var inlineAxis: Bool
}

struct AbsAxisResult {
    /// Border-box start, relative to the containing block's origin.
    var offset: CGFloat
    /// Content size.
    var size: CGFloat
    /// The size came from both insets (§10.3.7 rule 5 / §10.6.4 rule 5).
    var fromInsets: Bool
}

extension CSSLayoutEngine {

    /// The constraint equation `start + margin-start + edges + size +
    /// margin-end + end = cb` for one axis. `autoSize(available)` gives the
    /// shrink-to-fit width (inline axis) or the content height (block axis).
    static func solveAbsoluteAxis(_ i: AbsAxisInput, autoSize: (CGFloat) -> CGFloat) -> AbsAxisResult {
        if i.start == nil && i.end == nil {
            // Both insets auto: the static position (auto margins are 0).
            let ms = i.marginStart ?? 0, me = i.marginEnd ?? 0
            let size = i.size ?? autoSize(max(0, i.cb - i.staticStart - ms - me - i.edges))
            return AbsAxisResult(offset: i.staticStart + ms, size: size, fromInsets: false)
        }
        if let s = i.start, let e = i.end, let size = i.size {
            // Nothing auto but (maybe) the margins.
            let free = i.cb - s - e - size - i.edges - (i.marginStart ?? 0) - (i.marginEnd ?? 0)
            let ms: CGFloat
            switch (i.marginStart, i.marginEnd) {
            case (nil, nil):
                if free >= 0 || !i.inlineAxis { ms = free / 2 }
                else { ms = i.endWins ? free : 0 }
            case (nil, _?):
                ms = free
            case (let m?, nil):
                ms = m
            case (let m?, let me?):
                // Over-constrained: ignore `end` (ltr, block axis) or `start` (rtl).
                if i.endWins {
                    return AbsAxisResult(offset: i.cb - e - me - size - i.edges, size: size, fromInsets: false)
                }
                ms = m
            }
            return AbsAxisResult(offset: s + ms, size: size, fromInsets: false)
        }
        // Otherwise `auto` margins are 0 (rules 1-6).
        let ms = i.marginStart ?? 0, me = i.marginEnd ?? 0
        if let s = i.start, let e = i.end {
            // Rule 5: the size is what the insets leave.
            return AbsAxisResult(offset: s + ms, size: max(0, i.cb - s - e - ms - me - i.edges),
                                 fromInsets: true)
        }
        if let e = i.end {
            // Rules 1 and 4: `start` is solved.
            let size = i.size ?? autoSize(max(0, i.cb - e - ms - me - i.edges))
            return AbsAxisResult(offset: i.cb - e - me - size - i.edges, size: size, fromInsets: false)
        }
        // Rules 3 and 6: `end` is solved.
        let s = i.start ?? 0
        let size = i.size ?? autoSize(max(0, i.cb - s - ms - me - i.edges))
        return AbsAxisResult(offset: s + ms, size: size, fromInsets: false)
    }

    /// §10.4 / §10.7: a used size outside [min, max] runs the rules again with the clamped value as the specified size
    /// — so `left` + `right` + `min-width` becomes over-constrained.
    static func solveAbsoluteAxisClamped(_ i: AbsAxisInput, min minV: CGFloat, max maxV: CGFloat,
                                         clamp: (CGFloat, CGFloat, CGFloat) -> CGFloat,
                                         autoSize: (CGFloat) -> CGFloat) -> AbsAxisResult {
        let first = solveAbsoluteAxis(i, autoSize: autoSize)
        let clamped = clamp(first.size, minV, maxV)
        guard abs(clamped - first.size) > 0.0001 else { return first }
        var again = i
        again.size = clamped
        return solveAbsoluteAxis(again, autoSize: autoSize)
    }

    /// The direction of an out-of-flow box's containing block: the nearest
    /// ancestor that establishes it (positioned, or transformed for both
    /// absolute and fixed — `establishes*ContainingBlock`), else the root.
    func outOfFlowContainingBlockIsRTL(of node: HNode, fixed: Bool) -> Bool {
        var ancestor = node.parent
        var last: BoxedStyle?
        while let a = ancestor {
            if let boxed = styleMap[a.id] {
                last = boxed
                let establishes = fixed ? boxed.style.establishesFixedContainingBlock
                                        : establishesAbsoluteContainingBlock(boxed.style)
                if establishes { return boxed.style.direction == .rtl }
            }
            ancestor = a.parent
        }
        return last?.style.direction == .rtl
    }

    /// §10.3.2 / §10.6.2 sizes of an absolutely positioned replaced element,
    /// content box — the one replaced-sizing model (`replacedUsedContentSize`,
    /// `Layout/CSSReplacedSizing.swift`) against the positioned containing
    /// block. Insets never stretch it (§10.3.8: the margins absorb). `nil` for
    /// anything else (form controls keep their own path).
    @inline(never)
    func absoluteReplacedContentSize(_ node: HNode, style: ResolvedStyle, box: BoxModel,
                                     containingSize: CGSize) -> CGSize? {
        guard usesReplacedSizing(node) else { return nil }
        return replacedUsedContentSize(node, style: style, box: box,
                                       cbWidth: containingSize.width, cbHeight: containingSize.height)
    }

    /// §10.3.7 (non-replaced) / §10.3.8 (replaced): the used `left` + margin
    /// (border-box x relative to the containing block) and content width.
    @inline(never)
    func absoluteHorizontalPlacement(_ child: HNode, style: ResolvedStyle, box: BoxModel,
                                     containingOrigin: CGPoint, containingSize: CGSize,
                                     staticOrigin: CGPoint?, replacedWidth: CGFloat?,
                                     depth: Int) -> AbsAxisResult {
        let cbW = containingSize.width
        let edges = box.borderLeft + box.paddingLeft + box.paddingRight + box.borderRight
        let left = style.usedInset(.left, base: cbW)
        let right = style.usedInset(.right, base: cbW)
        var size = replacedWidth
        if size == nil, let w = resolveWidth(style: style, availableWidth: cbW) {
            size = style.boxSizing == .borderBox ? max(0, w - edges) : w
        }
        let input = AbsAxisInput(
            cb: cbW, start: left, end: right, size: size,
            marginStart: style.marginAutoLeft ? nil : box.marginLeft,
            marginEnd: style.marginAutoRight ? nil : box.marginRight,
            edges: edges,
            staticStart: (staticOrigin?.x ?? containingOrigin.x) - containingOrigin.x,
            endWins: outOfFlowContainingBlockIsRTL(of: child, fixed: style.position == .fixed),
            inlineAxis: true)
        let autoWidth: (CGFloat) -> CGFloat = { _ in
            if let w = self.absoluteShrinkToFitWidth(
                child, style: style, box: box, containingOrigin: containingOrigin,
                containingSize: containingSize, staticOrigin: staticOrigin,
                left: left, right: right, depth: depth) {
                return w
            }
            // Form controls: their intrinsic size path.
            let intrinsic = self.measureIntrinsicSize(child, style: style, availableWidth: cbW, depth: depth)
            let contentW = max(0, intrinsic.width - box.marginLeft - box.marginRight - edges)
            return min(contentW, cbW)
        }
        if replacedWidth != nil { return Self.solveAbsoluteAxis(input, autoSize: autoWidth) }
        var minW = resolveMinWidth(style: style, availableWidth: cbW)
        var maxW = resolveMaxWidth(style: style, availableWidth: cbW)
        if style.boxSizing == .borderBox {
            if minW > 0 { minW = max(0, minW - edges) }
            if maxW < .greatestFiniteMagnitude { maxW = max(0, maxW - edges) }
        }
        return Self.solveAbsoluteAxisClamped(input, min: minW, max: maxW,
                                             clamp: { self.clampDimension($0, min: $1, max: $2) },
                                             autoSize: autoWidth)
    }

    /// §10.6.4 (non-replaced) / §10.6.5 (replaced): the used `top` + margin
    /// (border-box y relative to the containing block) and content height.
    /// `contentHeight` is the laid-out content (or the replaced height).
    @inline(never)
    func absoluteVerticalPlacement(style: ResolvedStyle, box: BoxModel,
                                   containingOrigin: CGPoint, containingSize: CGSize,
                                   staticOrigin: CGPoint?, contentHeight: CGFloat,
                                   replaced: Bool) -> AbsAxisResult {
        let cbH = containingSize.height
        let edges = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        var size: CGFloat? = replaced ? contentHeight : nil
        if size == nil, let h = resolveHeight(style: style, availableHeight: cbH) {
            size = style.boxSizing == .borderBox ? max(0, h - edges) : h
        }
        // `height: fit-content | min-content | max-content` is the content height in the block axis (Sizing 3 §3.2),
        // so with both insets set the box keeps it and auto margins centre it (`[popover]`, a modal `<dialog>`);
        // it used to stretch between the insets like `auto`. `HYDRADOM_ABS_HEIGHT_SIZING_LEGACY=1` = stretch (old).
        if size == nil, style.heightSizing != nil, !Self.absHeightSizingLegacy { size = contentHeight }
        let input = AbsAxisInput(
            cb: cbH, start: style.usedInset(.top, base: cbH), end: style.usedInset(.bottom, base: cbH),
            size: size,
            marginStart: style.marginAutoTop ? nil : box.marginTop,
            marginEnd: style.marginAutoBottom ? nil : box.marginBottom,
            edges: edges,
            staticStart: (staticOrigin?.y ?? containingOrigin.y) - containingOrigin.y,
            endWins: false, inlineAxis: false)
        if replaced { return Self.solveAbsoluteAxis(input, autoSize: { _ in contentHeight }) }
        var minH = resolveMinHeight(style: style, availableHeight: cbH)
        var maxH = resolveMaxHeight(style: style, availableHeight: cbH)
        if style.boxSizing == .borderBox {
            if minH > 0 { minH = max(0, minH - edges) }
            if maxH < .greatestFiniteMagnitude { maxH = max(0, maxH - edges) }
        }
        return Self.solveAbsoluteAxisClamped(input, min: minH, max: maxH,
                                             clamp: { self.clampDimension($0, min: $1, max: $2) },
                                             autoSize: { _ in contentHeight })
    }
}

// MARK: - Out-of-flow boxes met in inline formatting contexts

extension CSSLayoutEngine {

    func isOutOfFlowElement(_ node: HNode) -> Bool {
        guard node.nodeType == .element, let p = styleMap[node.id]?.style.position else { return false }
        return p == .absolute || p == .fixed
    }

    /// True when the inline formatting context already queued `node` (it was
    /// met on a line, so its static position is known there).
    func isQueuedOutOfFlow(_ node: HNode, since start: Int = 0) -> Bool {
        let from = min(max(0, start), deferredAbsolutes.count)
        if deferredAbsolutes[from...].contains(where: { $0.node == node }) { return true }
        return fixedBoxes.contains(where: { $0.node == node })
    }

    /// An atomic inline laid out at a provisional origin is moved onto its
    /// line: the static positions of the out-of-flow boxes queued inside it
    /// (still waiting for their containing block) move with it.
    @inline(never)
    func shiftQueuedStaticOrigins(inside ancestor: HNode, since start: Int, dx: CGFloat, dy: CGFloat) {
        func isInside(_ node: HNode) -> Bool {
            var p = node.parent
            var guardCount = 0
            while let a = p, guardCount < 256 {
                if a == ancestor { return true }
                p = a.parent
                guardCount += 1
            }
            return false
        }
        let from = min(max(0, start), deferredAbsolutes.count)
        for i in from..<deferredAbsolutes.count where isInside(deferredAbsolutes[i].node) {
            let p = deferredAbsolutes[i]
            deferredAbsolutes[i] = PendingAbsolute(
                node: p.node, style: p.style,
                staticOrigin: CGPoint(x: p.staticOrigin.x + dx, y: p.staticOrigin.y + dy), depth: p.depth)
        }
        for i in fixedBoxes.indices where isInside(fixedBoxes[i].node) {
            let p = fixedBoxes[i]
            fixedBoxes[i] = PendingAbsolute(
                node: p.node, style: p.style,
                staticOrigin: CGPoint(x: p.staticOrigin.x + dx, y: p.staticOrigin.y + dy), depth: p.depth)
        }
    }

    /// CSS 2.2 §10.1.4: a positioned *inline* box is the containing block of its absolutely positioned descendants; for
    /// a box split over lines it is formed from the first fragment's top-left and the last fragment's bottom-right
    /// padding edges (WebKit `RenderInline`). The inline formatting context queued them (`deferredAbsolutes`) as it met
    /// them; once its line boxes, fragments and relative offsets are final, the ones whose nearest containing-block
    /// ancestor is an inline box of this run are laid out against it and taken off the queue.
    @inline(never)
    func placeAbsolutesInPositionedInlines(since start: Int, parentNode: HNode) {
        var i = min(max(0, start), deferredAbsolutes.count)
        while i < deferredAbsolutes.count {
            let pending = deferredAbsolutes[i]
            var cbNode: HNode?
            var ancestor = pending.node.parent
            while let a = ancestor, a != parentNode {
                if let s = styleMap[a.id]?.style, establishesAbsoluteContainingBlock(s) { cbNode = a; break }
                ancestor = a.parent
            }
            guard let cb = cbNode, let cbBoxed = styleMap[cb.id], cbBoxed.style.display == .inline,
                  let boxes = inlinePaintBoxes[cb.id], let first = boxes.first, let last = boxes.last else {
                i += 1
                continue
            }
            let bm = resolveBoxModel(boxed: cbBoxed, availableWidth: 0)
            let x0 = first.minX + bm.borderLeft, y0 = first.minY + bm.borderTop
            let x1 = last.maxX - bm.borderRight, y1 = last.maxY - bm.borderBottom
            let rect = CGRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
            deferredAbsolutes.remove(at: i)
            resolveWidthDependentValues(pending.node, containingWidth: rect.width, depth: pending.depth)
            layoutPositionedChild(
                pending.node, style: styleMap[pending.node.id]?.style ?? pending.style,
                containingOrigin: rect.origin, containingSize: rect.size, containerFrame: rect,
                staticOrigin: pending.staticOrigin, depth: pending.depth)
        }
    }

    /// Block-level out-of-flow boxes in a block container's run that makes no
    /// line box: their static position is the run origin (as before).
    @inline(never)
    func appendRunOutOfFlowMembers(_ nodes: [HNode], to list: inout [(HNode, ResolvedStyle, CGPoint)],
                                   at origin: CGPoint) {
        for member in nodes where isOutOfFlowElement(member) {
            if let boxed = styleMap[member.id] { list.append((member, boxed.style, origin)) }
        }
    }

    /// CSS 2.2 §10.1.4 for an inline-block: its out-of-flow children — the ones its inline formatting context queued
    /// with their place on a line, and block-level ones at the content origin — are laid out against its padding box
    /// when it is positioned, else passed up. They used to be laid out as empty inline boxes on its line.
    @inline(never)
    func placeInlineBlockOutOfFlow(_ node: HNode, style: ResolvedStyle, box: BoxModel,
                                   queueMark: Int, depth: Int) {
        guard let frame = results[node.id] else { return }
        let contentOrigin = CGPoint(x: frame.minX + box.borderLeft + box.paddingLeft,
                                    y: frame.minY + box.borderTop + box.paddingTop)
        var direct: [(HNode, ResolvedStyle, CGPoint)] = []
        func collect(_ nodes: [HNode]) {
            for child in nodes where child.nodeType == .element {
                guard let boxed = styleMap[child.id] else { continue }
                if boxed.style.display == .none { continue }
                if boxed.style.display == .contents { collect(child.flatTreeChildren); continue }
                if isOutOfFlowElement(child), !isQueuedOutOfFlow(child) {
                    direct.append((child, boxed.style, contentOrigin))
                }
            }
        }
        collect(node.flatTreeChildren)
        guard !direct.isEmpty || deferredAbsolutes.count > queueMark || !fixedBoxes.isEmpty else { return }
        placeAbsoluteChildren(
            direct, containerStyle: style,
            containingOrigin: CGPoint(x: frame.minX + box.borderLeft, y: frame.minY + box.borderTop),
            containingSize: CGSize(width: max(0, frame.width - box.borderLeft - box.borderRight),
                                   height: max(0, frame.height - box.borderTop - box.borderBottom)),
            containerFrame: frame, queueMark: queueMark, containerNode: node, depth: depth + 1)
    }
}

// MARK: - Re-origin of inline runs and out-of-flow boxes

extension CSSLayoutEngine {

    /// `relayoutBlockChildren` moves an inline run from its provisional place
    /// to its final one. An out-of-flow box is only carried along when its
    /// containing block moves with it:
    /// - a direct out-of-flow member was placed by `placeAbsoluteChildren`
    ///   against the (final) positioned container, so it stays — unless the
    ///   container itself was laid out at a provisional origin
    ///   (`shiftOutOfFlow`, flex phase 4), when it moves with the content box;
    /// - an out-of-flow descendant moves only when its containing block is
    ///   inside the moved subtree (a relative span, a relative inline-block);
    ///   one whose containing block is the container or above keeps its place. Adding the container's offset a second
    ///   time sent an absolutely positioned `<button>` in an absolute/fixed container off-screen.
    @inline(never)
    func relayoutShiftRunMembers(_ nodes: [HNode], dx: CGFloat, dy: CGFloat,
                                 outOfFlowShift: CGPoint, shiftOutOfFlow: Bool) {
        for n in nodes {
            if isOutOfFlowElement(n) {
                if shiftOutOfFlow, abs(outOfFlowShift.x) > 0.1 || abs(outOfFlowShift.y) > 0.1 {
                    offsetSubtree(n, dx: outOfFlowShift.x, dy: outOfFlowShift.y)
                }
                continue
            }
            if shiftOutOfFlow {
                offsetSubtree(n, dx: dx, dy: dy)
            } else {
                offsetSubtreeKeepingOutsideOutOfFlow(n, dx: dx, dy: dy, absCB: false, fixedCB: false)
            }
        }
    }

    /// `offsetSubtree`, except that an absolutely (fixed) positioned
    /// descendant whose containing block is not inside the moved subtree is
    /// left where it is. `absCB` / `fixedCB`: an ancestor on the path from the
    /// subtree root establishes a containing block for absolute / fixed boxes.
    func offsetSubtreeKeepingOutsideOutOfFlow(_ node: HNode, dx: CGFloat, dy: CGFloat,
                                              absCB: Bool, fixedCB: Bool) {
        var absCB = absCB, fixedCB = fixedCB
        if node.nodeType == .element, let s = styleMap[node.id]?.style {
            if s.position == .absolute && !absCB { return }
            if s.position == .fixed && (!fixedCB || HydraTopLayer.isInTopLayer(node)) { return }
            if establishesAbsoluteContainingBlock(s) { absCB = true }
            if s.establishesFixedContainingBlock { fixedCB = true }
        }
        if var rect = results[node.id] {
            rect.origin.x += dx
            rect.origin.y += dy
            results[node.id] = rect
        }
        if var frags = fragmentRects[node.id] {
            for i in frags.indices { frags[i] = frags[i].offsetBy(dx: dx, dy: dy) }
            fragmentRects[node.id] = frags
        }
        if var boxes = inlinePaintBoxes[node.id] {
            for i in boxes.indices { boxes[i] = boxes[i].offsetBy(dx: dx, dy: dy) }
            inlinePaintBoxes[node.id] = boxes
        }
        if let run = runFrames[node.id] {
            runFrames[node.id] = run.offsetBy(dx: dx, dy: dy)
        }
        for child in PseudoElementStore.shared.flowChildren(of: node) {
            offsetSubtreeKeepingOutsideOutOfFlow(child, dx: dx, dy: dy, absCB: absCB, fixedCB: fixedCB)
        }
    }
}
