import Foundation
import CoreGraphics
import CoreText
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Form-control intrinsic sizes (HTML §15.5)
//
// The intrinsic *content* size of a form control is a function of the control kind and its font, like WebKit's
// `RenderTextControlSingleLine:: preferredContentLogicalWidth`, `RenderMenuList`, `RenderFileUploadControl` and
// `RenderThemeIOS`. The box around it (padding, border, `min-height`, a date field's `min-width`, `box-sizing`) is
// style — the UA sheet and `StyleResolver.applyControlTheme` (`Style/UAFormControlTheme.swift`) — so every layout path
// (block, atomic inline, abspos, flex/grid intrinsic contributions) asks this one function and then applies the box
// like for any other element. Numbers are WebKit iOS's, measured at 6/8/11/16/20 px fonts.
extension CSSLayoutEngine {

    /// Content-box intrinsic size of an `input`/`select`/`textarea` (nil for
    /// anything else, and for a `<button>`, whose content is its children).
    func formControlIntrinsicContentSize(_ node: HNode, style: ResolvedStyle, box: BoxModel) -> CGSize? {
        guard let tag = node.tagName else { return nil }
        let edgeH = box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight
        let edgeV = box.paddingTop + box.paddingBottom + box.borderTop + box.borderBottom
        switch tag {
        case "input":
            let type = StyleResolver.uaInputType(node)
            switch type {
            case "hidden":
                return .zero
            case "checkbox", "radio":
                // WebKit paints both at a fixed 16x16 border box.
                return CGSize(width: max(0, 16 - edgeH), height: max(0, 16 - edgeV))
            case "button", "submit", "reset":
                // The value label (`white-space: pre`), unrounded.
                let label = node.attributes["value"]
                    ?? (type == "submit" ? "Submit" : type == "reset" ? "Reset" : "")
                return CGSize(width: label.isEmpty ? 0 : controlAdvance(label, node: node),
                              height: controlLineHeight(style))
            case "date", "month", "week", "time", "datetime-local":
                // The field's width is its UA `min-width` (the widest formatted
                // value, `applyControlTheme`); `appearance: none` leaves an
                // empty inline-flex box (WebKit: 0x0 content).
                if style.appearanceNone { return .zero }
                return CGSize(width: 0, height: controlLineHeight(style))
            case "color":
                // A 28x28 border box at every font size.
                return CGSize(width: max(0, 28 - edgeH), height: max(0, 28 - edgeV))
            case "range":
                return CGSize(width: 129, height: 16)
            case "file":
                // `RenderFileUploadControl`: ceil(38 x the advance of "0");
                // height max(20, ceil(ascent + descent) + 2).
                let zero = controlAdvance("0", node: node)
                return CGSize(width: (38 * zero - 0.01).rounded(.up),
                              height: max(20, controlFontAscentDescent(style).rounded(.up) + 2))
            case "image":
                // An image button is a replaced image of its resource's size.
                let natural = replacedNaturalSize(node)
                return CGSize(width: natural.width ?? 0, height: natural.height ?? 0)
            default:
                // Text fields: `size` (default 20) average character widths, ceiled to a LayoutUnit, plus the inner
                // text block's 1 px padding each side (`RenderTextControlSingleLine:: preferredContentLogicalWidth`;
                // iOS adds no max-char-width extra)..
                let size = htmlPositiveInteger(node.attributes["size"]) ?? 20
                let width = Self.ceilToLayoutUnit(textControlAverageCharWidth(node, style: style) * CGFloat(size))
                return CGSize(width: width + Self.textControlInnerPadding,
                              height: controlLineHeight(style))
            }
        case "textarea":
            // `ceilf(cols x average character width)` (default 20 cols) x `rows` (default 2) line boxes of the
            // control's own font (`RenderTextControlMultiLine::preferredContentLogicalWidth`); iOS reserves no
            // scrollbar..
            let cols = htmlPositiveInteger(node.attributes["cols"]) ?? 20
            let width = (textControlAverageCharWidth(node, style: style) * CGFloat(cols) - 0.0001).rounded(.up)
            return CGSize(width: max(0, width), height: textareaIntrinsicContentHeight(node, style: style))
        case "select":
            // `RenderMenuList`: the widest option label, rounded up, plus the
            // popup arrow the menulist theme reserves after it (fs + 1 px:
            // 7/9/12/17/21 at 6/8/11/16/20 px); `appearance: none` has none.
            var widest: CGFloat = 0
            var stack = node.flatTreeChildren
            while let child = stack.popLast() {
                if child.tagName == "option" {
                    let label = (child.attributes["label"] ?? child.textDescendants)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !label.isEmpty else { continue }
                    // Measured with the *select's* font: an `<option>` renders
                    // in the menulist's.
                    widest = max(widest, controlAdvance(label, node: node))
                } else if child.tagName == "optgroup" {
                    stack.append(contentsOf: child.flatTreeChildren)
                }
            }
            let fs = style.fontSize ?? 11
            let arrow: CGFloat = style.appearanceNone ? 0 : fs + 1
            return CGSize(width: (widest - 0.01).rounded(.up) + arrow, height: controlLineHeight(style))
        default:
            return nil
        }
    }

    /// CSS 2.2 §10.3.2 / §10.4 for a control whose `width` is `auto`: its
    /// intrinsic content width clamped by `min-width`/`max-width` (content
    /// box). A control is never shrunk to its containing block (WebKit: a
    /// 153.9 px text field overflows a 100 px box). nil for non-controls.
    func formControlUsedContentWidth(_ node: HNode, style: ResolvedStyle, box: BoxModel,
                                     availableWidth: CGFloat) -> CGFloat? {
        guard isSizedFormControl(node),
              let size = formControlIntrinsicContentSize(node, style: style, box: box) else { return nil }
        let edges = box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight
        var minW = resolveMinWidth(style: style, availableWidth: availableWidth)
        var maxW = resolveMaxWidth(style: style, availableWidth: availableWidth)
        if style.boxSizing == .borderBox {
            if minW > 0 { minW = max(0, minW - edges) }
            if maxW < .greatestFiniteMagnitude { maxW = max(0, maxW - edges) }
        }
        return clampDimension(size.width, min: minW, max: maxW)
    }

    /// `measureIntrinsicSize` of a control: the margin box of its used size
    /// (explicit `w`/`h` when given, else the intrinsic size), with min/max.
    @inline(never)
    func formControlMeasuredSize(_ node: HNode, style: ResolvedStyle, w: CGFloat?, h: CGFloat?,
                                 availableWidth: CGFloat) -> CGSize? {
        let box = resolveBoxModel(style: style, availableWidth: availableWidth)
        guard let size = formControlIntrinsicContentSize(node, style: style, box: box) else { return nil }
        let edgesH = box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight
        let edgesV = box.paddingTop + box.paddingBottom + box.borderTop + box.borderBottom
        let borderBox = style.boxSizing == .borderBox
        let contentW = w != nil ? box.contentWidth
            : (formControlUsedContentWidth(node, style: style, box: box, availableWidth: availableWidth) ?? size.width)
        var contentH = h.map { borderBox ? max(0, $0 - edgesV) : $0 } ?? size.height
        var minH = resolveMinHeightAgainstCB(style: style)
        var maxH = resolveMaxHeightAgainstCB(style: style)
        if borderBox {
            if minH > 0 { minH = max(0, minH - edgesV) }
            if maxH < .greatestFiniteMagnitude { maxH = max(0, maxH - edgesV) }
        }
        contentH = clampDimension(contentH, min: minH, max: maxH)
        return CGSize(width: contentW + edgesH + box.marginLeft + box.marginRight,
                      height: contentH + edgesV + box.marginTop + box.marginBottom)
    }

    /// Content height of an empty form control, for the layout paths that
    /// only need the block size (abspos, block, atomic inline).
    @inline(never)
    func formControlIntrinsicContentHeight(_ node: HNode, style: ResolvedStyle, box: BoxModel) -> CGFloat? {
        formControlIntrinsicContentSize(node, style: style, box: box)?.height
    }

    /// True for the controls `formControlIntrinsicContentSize` sizes.
    func isSizedFormControl(_ node: HNode) -> Bool {
        switch node.tagName {
        case "input", "select", "textarea": return true
        default: return false
        }
    }

    /// HTML "rules for parsing non-negative integers", > 0.
    private func htmlPositiveInteger(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let digits = raw.trimmingCharacters(in: .whitespaces).prefix { $0.isASCII && $0.isNumber }
        guard let n = Int(digits), n > 0 else { return nil }
        return n
    }

    /// `RenderTextControl::getAverageCharWidth`: the primary font's rounded average character width
    /// (`FontMetrics.textControlAverageCharWidth`: OS/2 `xAvgCharWidth`, or the `0` advance without one) when WebKit
    /// trusts it, else the advance of a `0` text run in the control's font. Courier 16 px: `monospace` 10 (a 20-char
    /// field 200 + 2), `Courier` by name 9.60 (192.03 + 2).
    private func textControlAverageCharWidth(_ node: HNode, style: ResolvedStyle) -> CGFloat {
        #if canImport(UIKit)
        if textMeasurer is CoreTextMeasurer {
            let font = CoreTextMeasurer.resolvedFace(style, size: max(0.01, style.fontSize ?? 11)).font as CTFont
            if let width = FontMetrics.textControlAverageCharWidth(familyList: style.fontFamily, primaryFont: font) {
                return width
            }
        }
        #endif
        return controlAdvance("0", node: node)
    }

    /// `LayoutUnit::fromFloatCeil`: up to the next 1/64 px.
    static func ceilToLayoutUnit(_ value: CGFloat) -> CGFloat {
        ((value * 64) - 0.0001).rounded(.up) / 64
    }

    /// Unrounded advance of `text` in the control's own font.
    private func controlAdvance(_ text: String, node: HNode) -> CGFloat {
        if let measurer = textMeasurer as? CoreTextMeasurer {
            return measurer.advanceWidth(text, boxedStyle: styleMap[node.id])
        }
        return textMeasurer.measureText(text, boxedStyle: styleMap[node.id],
                                        maxWidth: .greatestFiniteMagnitude).width
    }

    /// Typographic ascent + descent of the control's primary font.
    private func controlFontAscentDescent(_ style: ResolvedStyle) -> CGFloat {
        let size = max(0.01, style.fontSize ?? 11)
        #if canImport(UIKit)
        if let measurer = textMeasurer as? CoreTextMeasurer {
            let font = measurer.buildFont(fontFamily: style.fontFamily, fontWeight: style.fontWeight,
                                          fontStyle: style.fontStyle, size: size)
            return font.ascender - font.descender
        }
        #endif
        return size * 1.2
    }

    /// HTML §15.5.3: a block-level `<button>` whose `inline-size` is `auto` is fit-content wide, not the containing
    /// block's width: min(max(min-content, available), max-content). Flex and grid items keep their container's sizing.
    /// The same for a fieldset's rendered legend (HTML §15.3.13: its `inline-size: auto` is fit-content).
    @inline(never)
    func applyButtonFitContent(_ node: HNode, boxed: BoxedStyle?, box: BoxModel,
                               contentWidth: inout CGFloat, depth: Int) {
        guard node.tagName == "button" || isRenderedLegend(node), let style = boxed?.style,
              !box.hasDeclaredWidth, style.cssFloat == .none,
              style.display == .block || style.display == .listItem,
              !isFlexItem(node), !isGridItemForButton(node) else { return }
        let edges = box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight
        let minContent = max(0, measureMinContentWidth(node, style: style, depth: depth,
                                                       ignoringSpecifiedWidth: true) - edges)
        let maxContent = max(minContent, measureMaxContentWidth(node, style: style, depth: depth,
                                                                ignoringSpecifiedWidth: true) - edges)
        contentWidth = max(box.minContentWidth, min(max(minContent, contentWidth), maxContent))
    }

    private func isGridItemForButton(_ node: HNode) -> Bool {
        var ancestor = node.parent
        while let a = ancestor {
            guard let boxed = styleMap[a.id] else { return false }
            switch boxed.style.display {
            case .contents: ancestor = a.parent
            case .grid, .inlineGrid: return true
            default: return false
            }
        }
        return false
    }

    // MARK: fieldset / legend (HTML §15.3.13) —, 13-26

    /// The fieldset's first `legend` child that is neither floated nor out of
    /// flow ("rendered legend").
    func renderedLegend(of fieldset: HNode) -> HNode? {
        guard fieldset.tagName == "fieldset" else { return nil }
        for child in fieldset.flatTreeChildren where child.nodeType == .element && child.tagName == "legend" {
            guard let s = styleMap[child.id]?.style else { return nil }
            if s.display == .none || s.cssFloat != .none || s.position == .absolute || s.position == .fixed {
                return nil
            }
            return child
        }
        return nil
    }

    func isRenderedLegend(_ node: HNode) -> Bool {
        guard node.tagName == "legend", let parent = node.parent else { return false }
        return renderedLegend(of: parent) == node
    }

    /// After the fieldset's children were laid out in flow (legend first, at
    /// the content top): the rendered legend moves into the top border area —
    /// at the border-box top when its margin box is taller than the top
    /// border, else centred in it — and the rest of the content starts
    /// `max(border-top, legend) + padding-top` below the border-box top
    /// (WebKit `RenderBlock::layoutExcludedChildren`: u42l 16x12 at T, u42f
    /// 33.8 tall). Returns the corrected content height.
    @inline(never)
    func placeRenderedLegend(_ node: HNode, box: BoxModel, contentTop: CGFloat, cursorY: CGFloat) -> CGFloat {
        guard let legend = renderedLegend(of: node), let rect = results[legend.id] else { return cursorY }
        let lbox = resolveBoxModel(style: styleMap[legend.id]?.style ?? ResolvedStyle(), availableWidth: rect.width)
        let legendHeight = lbox.marginTop + rect.height + lbox.marginBottom
        let borderTop = box.borderTop
        let borderBoxTop = contentTop - box.paddingTop - borderTop
        let target = borderBoxTop + (legendHeight >= borderTop ? 0 : (borderTop - legendHeight) / 2)
        let dyLegend = target - (rect.minY - lbox.marginTop)
        if abs(dyLegend) > 0.001 { offsetSubtree(legend, dx: 0, dy: dyLegend) }
        let dyContent = -min(borderTop, legendHeight)
        FieldsetLegendArea.record(node.id, max(borderTop, legendHeight) - borderTop)
        guard dyContent != 0 else { return cursorY }
        for child in PseudoElementStore.shared.flowChildren(of: node) where child != legend {
            if child.nodeType == .element, let s = styleMap[child.id]?.style,
               s.position == .absolute || s.position == .fixed { continue }
            offsetSubtree(child, dx: 0, dy: dyContent)
        }
        return max(0, cursorY + dyContent)
    }

    /// The legend-adjusted top border area of a fieldset (for the serializer
    /// and paint): `max(border-top, legend margin box)`, or nil without a
    /// rendered legend.
    func fieldsetLegendBlockSize(_ node: HNode) -> CGFloat? {
        guard let legend = renderedLegend(of: node), let rect = results[legend.id] else { return nil }
        let lbox = resolveBoxModel(style: styleMap[legend.id]?.style ?? ResolvedStyle(), availableWidth: rect.width)
        return lbox.marginTop + rect.height + lbox.marginBottom
    }

    // MARK: button baseline

    /// The vertical shift `centreButtonContent` will give a `<button>`'s
    /// children (measured from the box's margin-box top, like
    /// `atomicBaselineOffset`'s results).
    func buttonContentCentringOffset(_ node: HNode, box: BoxModel, size: CGSize) -> CGFloat {
        let boxTop = (results[node.id]?.minY ?? box.marginTop) - box.marginTop
        let contentTop = boxTop + box.marginTop + box.borderTop + box.paddingTop
        let contentHeight = size.height - box.marginTop - box.marginBottom - box.borderTop
            - box.borderBottom - box.paddingTop - box.paddingBottom
        return buttonInnerBlockShift(node, contentTop: contentTop, contentHeight: contentHeight)
    }

    /// WebKit's `RenderButton` puts a button's children in an anonymous inner block that is centred in the content box.
    /// With content that has height the shift is whole pixels. An inner block with no line box and no height — only
    /// empty inline/block children, e.g. a reference article's `<button><span class="mf-icon"></span></button>` — is
    /// centred too: its zero-height box sits at the exact middle, and it is where the button's baseline is synthesized
    /// (probe `lay2-btn`: 16 px button line 24 not 23, 30 px baseline 27.25). A button with no rendered child at all
    /// has no inner block (content-box bottom).
    @inline(never)
    func buttonInnerBlockShift(_ node: HNode, contentTop: CGFloat, contentHeight: CGFloat) -> CGFloat {
        var minY = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for child in node.flatTreeChildren {
            guard let r = results[child.id], r.height > 0 else { continue }
            minY = min(minY, r.minY)
            maxY = max(maxY, r.maxY)
        }
        if minY < maxY {
            let dy = ((contentHeight - (maxY - minY)) / 2 - (minY - contentTop)).rounded(.down)
            return dy > 0.5 ? dy : 0
        }
        var emptyTop: CGFloat?
        for child in node.flatTreeChildren where child.nodeType == .element {
            // (Helpers, not a `ResolvedStyle` copy in this frame.)
            guard !isDisplayNoneElement(child), !isOutOfFlowElement(child),
                  let r = results[child.id] else { continue }
            emptyTop = min(emptyTop ?? r.minY, r.minY)
        }
        guard let emptyTop else { return 0 }
        let dy = contentHeight / 2 - (emptyTop - contentTop)
        return dy > 0.01 ? dy : 0
    }

    /// Bottom of the last in-flow element child's border box, from the
    /// button's margin-box top; nil when there is none.
    func buttonLastChildBottom(_ node: HNode, box: BoxModel) -> CGFloat? {
        let boxTop = (results[node.id]?.minY ?? box.marginTop) - box.marginTop
        var bottom: CGFloat?
        for child in node.flatTreeChildren where child.nodeType == .element {
            guard let s = styleMap[child.id]?.style, s.display != .none,
                  s.position != .absolute, s.position != .fixed,
                  let r = results[child.id] else { continue }
            bottom = r.maxY - boxTop
        }
        return bottom
    }
}

/// The extra block size a fieldset's rendered legend adds to its top border area (`max(border-top, legend) -
/// border-top`), per fieldset, for the computed-style instrument: CSSOM's used `height` of a content-box fieldset
/// excludes it (WebKit u42f: 10, not 20).
enum FieldsetLegendArea {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var store: [UUID: CGFloat] = [:]

    static func record(_ id: UUID, _ extra: CGFloat) {
        lock.lock()
        if store.count > 50_000 { store.removeAll(keepingCapacity: false) }
        store[id] = extra
        lock.unlock()
    }

    static func extra(of id: UUID) -> CGFloat {
        lock.lock()
        defer { lock.unlock() }
        return store[id] ?? 0
    }
}
