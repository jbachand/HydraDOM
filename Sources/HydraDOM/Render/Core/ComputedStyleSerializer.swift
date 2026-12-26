import UIKit
import SwiftUI

// MARK: - Computed-style serialisation (the "computed-style instrument")
//
// Turns a `ResolvedStyle` (+ the box geometry the layout produced for it) into the same strings CSSOM's
// `getComputedStyle()` hands back, so `VisualComparisonEngine` can diff our cascade against WKWebView's property by
// property and emit `computed-diff.json`. See.
//
// Three rules keep this honest:
//
//  * **Serialise, don't approximate.** Colours come out as `rgb(r, g, b)` /
//    `rgba(r, g, b, a)`, lengths as `<number>px` with WebKit's number
//    formatting, keywords as the keyword (`auto`, `normal`, `none`).
//  * **Say when a value is a used value.** CSSOM's *resolved* value is the used
//    value for `width`/`height`/`margin-*`/the inset properties, so those are
//    read back off the layout rect and tagged `used-value` in the JSON — a
//    mismatch there is a layout difference, not a cascade one.
//  * **Never fake a match.** Where we have no storage for a property at all
//    (`clear`), the initial value is emitted and the mismatch stands.
//
// This file is deliberately separate from `Style/ResolvedStyle.swift` — it is an extension point, not a change to the
// style model.

enum ComputedStyleSerializer {

    private static let radiusCorners = [
        "border-top-left-radius", "border-top-right-radius", "border-bottom-right-radius", "border-bottom-left-radius"
    ]

    /// The fixed longhand list the instrument compares, in report order.
    static let properties: [String] = [
        "display", "float", "clear", "position",
        "top", "right", "bottom", "left", "z-index",
        "width", "height", "min-width", "max-width", "min-height", "max-height",
        "margin-top", "margin-right", "margin-bottom", "margin-left",
        "padding-top", "padding-right", "padding-bottom", "padding-left",
        "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
        "border-top-style", "border-right-style", "border-bottom-style", "border-left-style",
        "border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
        "box-sizing", "overflow-x", "overflow-y", "visibility", "opacity",
        "color", "background-color", "background-image",
        "font-family", "font-size", "font-weight", "font-style", "line-height",
        "text-align", "text-indent", "text-transform", "text-decoration-line",
        "text-decoration-style", "text-decoration-color", "text-decoration-thickness",
        "text-underline-offset", "text-shadow",
        "white-space", "letter-spacing", "word-spacing", "vertical-align",
        "flex-direction", "flex-wrap", "flex-grow", "flex-shrink", "flex-basis",
        "justify-content", "align-items", "align-self", "order", "gap",
        // the gap longhands and the grid longhands
        "row-gap", "column-gap",
        "grid-template-columns", "grid-template-rows", "grid-template-areas",
        "grid-auto-columns", "grid-auto-rows", "grid-auto-flow",
        "grid-row-start", "grid-row-end", "grid-column-start", "grid-column-end",
        "transform"
    ] + radiusCorners

    /// Properties whose value we can only produce as a **used** value (read back off the layout rect) rather than a
    /// computed one. CSSOM resolves these to the used value too, so the comparison is still apples-to-apples — but a
    /// mismatch means "the box came out different", not "the cascade picked a different declaration", and the JSON says
    /// so. `grid-template-columns`/`-rows` of a grid container resolve to the used track sizes (Grid 2 §7.2.6), read
    /// off the last grid layout (`GridUsedTracks`) — each track compared with the ladder's 0.6 px.
    static let usedValueProperties: Set<String> = [
        "width", "height",
        "margin-top", "margin-right", "margin-bottom", "margin-left",
        "top", "right", "bottom", "left",
        "grid-template-columns", "grid-template-rows"
    ]

    /// Properties we can only approximate — flagged so they can be told apart from real cascade differences in a
    /// report. Empty since grid tracks are exact used values and
    static let approximateProperties: Set<String> = []

    /// Geometry for one element, as far as the serialiser needs it.
    struct BoxContext {
        /// Border box in document coordinates. `nil` = no box (display:none).
        var rect: CGRect?
        /// The containing block's *content* box, for resolving `auto` margins.
        var parentContentRect: CGRect?
        /// Lowercased tag name — only used to tell a replaced inline (`img`)
        /// from a plain one, which decides whether `width`/`height` resolve to a
        /// used value or stay `auto`.
        var tag: String = ""
        /// The containing block of an absolutely / fixed positioned box: the
        /// **padding** box of the nearest positioned (or transformed) ancestor,
        /// the initial containing block without one, the viewport for `fixed`.
        var positionedContainingBlock: CGRect?
        /// The containing block's height is `auto` (depends on content). Then a
        /// percentage `top`/`bottom` on a relatively positioned box does not move
        /// it (CSS 2.2 §9.3.2 / Position 3 §3.1)…
        var containingBlockHeightIsAuto = false
        /// …yet WebKit's `getComputedStyle` still resolves that percentage — against
        /// the containing block's *available* height, i.e. the nearest definite
        /// ancestor height (the viewport at the top) less every auto-height
        /// ancestor's vertical margins, borders and padding in between
        /// (`RenderBox::containingBlockLogicalHeightForContent`). Measured: `top:
        /// 50%` under auto-height blocks in a 724 px viewport with an 8 px body
        /// margin reports `354px`.
        var availableContainingBlockHeight: CGFloat?
        /// the sticky offset baked into `rect` at scroll offset 0 (`LayoutStickyConstraint.layoutOffset`); used margins
        /// are measured from the normal-flow position.
        var stickyOffset: CGSize = .zero
        /// a flex item's used margins as flex layout placed it (`FlexItemUsedMargins`; `auto` ones resolved by Flexbox
        /// §8.1). When set they are reported as is — the block-level §10.3.3 rules (rtl `margin-left`, the
        /// over-constrained end margin) do not apply to a flex item.
        var flexItemMargins: CSSEdgeInsets? = nil
        /// the border this box keeps in the collapsing border model (`CSSLayoutEngine.collapsedBorders`, the half of
        /// each resolved edge). CSSOM's used `width`/`height` of a content-box cell subtract these halves, not the
        /// author's border, and a collapsed table has no padding (CSS 2.2 §17.6.2).
        var collapsedBorder: CSSBorder? = nil
        /// a fieldset's legend-enlarged top border area beyond `border-top` (`FieldsetLegendArea`); CSSOM's used height
        /// of a content-box fieldset leaves it out.
        var legendBlockExtra: CGFloat = 0
        /// the used tracks the last grid layout gave this box (`GridUsedTracks`), for the resolved `grid-template-*`.
        var gridTracks: GridUsedTracks.Entry? = nil

        static let none = BoxContext()
    }

    /// The used `padding` / `margin`: a side given as a percentage resolves
    /// against the containing block's **width** (CSS 2.2 §8.3/§8.4); without a
    /// containing block (the root, or a box that was not laid out) the stored
    /// px — the last value layout resolved — is the best answer available.
    private static func usedEdges(_ insets: CSSEdgeInsets, percents: CSSEdgePercents,
                                  base: CGFloat?, clampToZero: Bool) -> CSSEdgeInsets {
        guard !percents.isEmpty, let base else { return insets }
        let r = percents.resolved(against: base)
        func side(_ used: CGFloat?, _ fallback: CGFloat) -> CGFloat {
            guard let used else { return fallback }
            return clampToZero ? max(0, used) : used
        }
        return CSSEdgeInsets(top: side(r.top, insets.top),
                             right: side(r.right, insets.right),
                             bottom: side(r.bottom, insets.bottom),
                             left: side(r.left, insets.left))
    }

    /// Elements whose `width`/`height` apply even when they are inline.
    private static let replacedTags: Set<String> = [
        "img", "video", "canvas", "input", "select", "textarea", "button",
        "iframe", "embed", "object", "svg", "progress", "meter", "audio"
    ]

    // MARK: - Entry point

    static func values(for style: ResolvedStyle, box: BoxContext) -> [String: String] {
        var v: [String: String] = [:]

        // --- display / box generation -------------------------------------
        v["display"] = style.computedDisplayCSS
        v["float"] = { switch style.cssFloat { case .none: "none"; case .left: "left"; case .right: "right" } }()
        // CSS 2.2 §9.5.2 (`ResolvedStyle.clear`).
        v["clear"] = style.clear.cssKeyword
        v["position"] = positionCSS(style.position)
        v["visibility"] = visibilityCSS(style.visibility)
        v["opacity"] = num(style.opacity)
        v["box-sizing"] = style.boxSizing == .borderBox ? "border-box" : "content-box"
        // Overflow 3 §3.1 computed pair.
        let computedOverflow = style.computedOverflow
        v["overflow-x"] = overflowCSS(computedOverflow.x)
        v["overflow-y"] = overflowCSS(computedOverflow.y)
        v["z-index"] = style.zIndex.map { String($0) } ?? "auto"

        // --- border (needed by the box-model used values) -------------------
        let bt = style.border.topWidth ?? style.border.width
        let br = style.border.rightWidth ?? style.border.width
        let bb = style.border.bottomWidth ?? style.border.width
        let bl = style.border.leftWidth ?? style.border.width
        v["border-top-width"] = px(bt)
        v["border-right-width"] = px(br)
        v["border-bottom-width"] = px(bb)
        v["border-left-width"] = px(bl)
        v["border-top-style"] = borderStyle(style.border.topStyle ?? style.border.style)
        v["border-right-style"] = borderStyle(style.border.rightStyle ?? style.border.style)
        v["border-bottom-style"] = borderStyle(style.border.bottomStyle ?? style.border.style)
        v["border-left-style"] = borderStyle(style.border.leftStyle ?? style.border.style)
        let currentColor = style.color ?? .black
        v["border-top-color"] = borderColor(style.border.topColor, style.border.color, currentColor)
        v["border-right-color"] = borderColor(style.border.rightColor, style.border.color, currentColor)
        v["border-bottom-color"] = borderColor(style.border.bottomColor, style.border.color, currentColor)
        v["border-left-color"] = borderColor(style.border.leftColor, style.border.color, currentColor)
        serializeBorderRadius(style.borderRadius, into: &v)

        // --- padding: used values ------------------------------------------
        // CSSOM reports the used px even for a percentage, and CSS 2.2 §8.4
        // resolves a percentage padding on *all four* sides against the
        // containing block's **width** — which only the geometry knows.
        let padding = usedEdges(style.padding, percents: style.paddingPercent,
                                base: box.parentContentRect?.width, clampToZero: true)
        v["padding-top"] = px(padding.top)
        v["padding-right"] = px(padding.right)
        v["padding-bottom"] = px(padding.bottom)
        v["padding-left"] = px(padding.left)

        // --- margins: used values --------------------------------------------
        // `margin-*: auto` resolves to 0 in the block axis (CSS 2.2 §10.3.3) and
        // to the leftover space in the inline axis, which only the geometry
        // knows — so read the inline ones back off the box.
        // An absolutely positioned box's percentages are of its containing
        // block, the positioned ancestor's *padding* box (CSS 2.2 §10.1.4).
        let isOutOfFlow = style.position == .absolute || style.position == .fixed
        let marginBase = isOutOfFlow
            ? (box.positionedContainingBlock?.width ?? box.parentContentRect?.width)
            : box.parentContentRect?.width
        let margin = usedEdges(style.margin, percents: style.marginPercent,
                               base: marginBase, clampToZero: false)
        let usedMargin = box.flexItemMargins ?? usedAutoMargins(style, box: box, margin: margin)
        v["margin-left"] = px(usedMargin.left)
        v["margin-right"] = px(usedMargin.right)
        v["margin-top"] = px(usedMargin.top)
        v["margin-bottom"] = px(usedMargin.bottom)
        // A box-less element keeps the computed `auto` (sheet: `dialog:not([open])`, whose UA margin is `auto`).
        if box.rect == nil {
            if style.marginAutoX { v["margin-left"] = "auto"; v["margin-right"] = "auto" }
            if style.marginAutoY { v["margin-top"] = "auto"; v["margin-bottom"] = "auto" }
        }

        // --- insets: resolved values (CSSOM §9, WebKit `positionOffsetValue`) ----
        let insets = insetValues(style, box: box, margin: usedMargin)
        v["top"] = insets.top
        v["right"] = insets.right
        v["bottom"] = insets.bottom
        v["left"] = insets.left

        // --- width / height: used values ------------------------------------- CSSOM resolves `width`/`height` to the
        // used value, expressed the way `box-sizing` would take it back (border box under `border-box`, content box
        // otherwise). A box-less element keeps the computed value. `width`/`height` do not apply to a non-replaced
        // inline box, so CSSOM hands back the computed value (`auto`) however big the line boxes came out — WebKit says
        // `auto` for every `<span>`.
        let inlineNonReplaced = (style.computedDisplayCSS == "inline" || style.computedDisplayCSS == "ruby"
                                 || box.tag == "br")
            && (!replacedTags.contains(box.tag) || (box.tag == "object" && style.display == .inline))
        if let rect = box.rect, !inlineNonReplaced {
            if style.boxSizing == .borderBox {
                v["width"] = px(max(0, rect.width))
                v["height"] = px(max(0, rect.height))
            } else if let cb = box.collapsedBorder, ["table", "inline-table", "table-cell"].contains(style.computedDisplayCSS) {
                // (Rows and row groups keep the author's border here, as WebKit's
                // `getComputedStyle` does — b16r, b21g, p04r.)
                let isTable = style.computedDisplayCSS == "table" || style.computedDisplayCSS == "inline-table"
                let p = isTable ? CSSEdgeInsets() : padding
                let cl = cb.leftWidth ?? cb.width, cr = cb.rightWidth ?? cb.width
                let ct = cb.topWidth ?? cb.width, cbm = cb.bottomWidth ?? cb.width
                v["width"] = px(max(0, rect.width - p.left - p.right - cl - cr))
                v["height"] = px(max(0, rect.height - p.top - p.bottom - ct - cbm))
            } else {
                v["width"] = px(max(0, rect.width - padding.left - padding.right - bl - br))
                v["height"] = px(max(0, rect.height - padding.top - padding.bottom - bt - bb - box.legendBlockExtra))
            }
        } else {
            v["width"] = lengthOrAuto(style.width, style.widthPercent)
            v["height"] = lengthOrAuto(style.height, style.heightPercent)
            // Intrinsic sizing keywords are the computed value too (height: fit-content }`).
            if style.width == nil, style.widthPercent == nil, let k = style.widthSizing {
                v["width"] = intrinsicKeywordCSS(k)
            }
            if style.height == nil, style.heightPercent == nil, let k = style.heightSizing {
                v["height"] = intrinsicKeywordCSS(k)
            }
        }
        // min/max resolve to the *computed* value: percentages stay percentages.
        v["min-width"] = minLength(style.minWidth, style.minWidthPercent)
        // sheet: `fieldset { min-inline-size: min-content }`.
        if style.minWidth == nil, style.minWidthPercent == nil, let k = style.minWidthSizing {
            v["min-width"] = intrinsicKeywordCSS(k)
        }
        v["min-height"] = minLength(style.minHeight, style.minHeightPercent)
        v["max-width"] = maxLength(style.maxWidth, style.maxWidthPercent)
        v["max-height"] = maxLength(style.maxHeight, style.maxHeightPercent)
        // A percentage-bearing math function stays one (CSS Values 4 §10.12:
        // computed `calc(100% - 54px)`); it used to read as `0px`/`none`.
        if let c = style.minWidthCalcExpr { v["min-width"] = calcSizeCSS(c) }
        if let c = style.minHeightCalcExpr { v["min-height"] = calcSizeCSS(c) }
        if let c = style.maxWidthCalcExpr { v["max-width"] = calcSizeCSS(c) }
        if let c = style.maxHeightCalcExpr { v["max-height"] = calcSizeCSS(c) }

        // --- colour / background ---------------------------------------------
        v["color"] = colorCSS(style.color ?? .black)
        v["background-color"] = style.backgroundColor.map(colorCSS) ?? "rgba(0, 0, 0, 0)"
        v["background-image"] = backgroundImageCSS(style)

        // --- typography --------------------------------------------------------
        v["font-family"] = style.fontFamily.map(fontFamilyCSS) ?? uaDefaultFontFamily
        v["font-size"] = px(style.fontSize ?? 16)
        v["font-weight"] = style.fontWeight == nil ? fontWeightCSS(nil) : String(style.cssFontWeight)   // 350 stays 350
        v["font-style"] = (style.fontStyle?.isEmpty == false ? style.fontStyle! : "normal")
        v["line-height"] = lineHeightCSS(style)
        // `start`/`end` stay flow-relative in the computed value (Text 3 §6.1), and `text-indent` keeps its keywords
        // (§7.1).
        v["text-align"] = style.textAlignLogical.map { $0 == .start ? "start" : "end" }
            ?? (style.textAlignWebkitCenter ? "-webkit-" + textAlignCSS(style.textAlign ?? .center) : nil)   // sheet; -webkit-left/right:
            ?? style.textAlign.map(textAlignCSS) ?? "start"
        v["text-indent"] = (style.textIndentPercent.map { pct($0) } ?? px(style.textIndent))
            + (style.textIndentHanging ? " hanging" : "") + (style.textIndentEachLine ? " each-line" : "")
        v["text-transform"] = textTransformCSS(style.textTransform ?? .none)
        v["text-decoration-line"] = textDecorationCSS(style.textDecoration)
        // the other longhands (TD3 §2.3/§2.4/§5, TD4 §4.1/§4.2).
        v["text-decoration-style"] = textDecorationStyleCSS(style.textDecoration.style)
        v["text-decoration-color"] = colorCSS(style.textDecoration.color ?? style.color ?? .black)
        v["text-decoration-thickness"] = textDecorationLengthCSS(style.textDecoration.thickness)
        v["text-underline-offset"] = textDecorationLengthCSS(style.textUnderlineOffset ?? .auto)
        v["text-shadow"] = textShadowCSS(style.textShadows ?? [], currentColor: style.color ?? .black)
        v["white-space"] = whiteSpaceCSS(style.whiteSpace ?? .normal)
        v["letter-spacing"] = style.letterSpacing.map { $0 == 0 ? "normal" : px($0) } ?? "normal"
        v["word-spacing"] = px(style.wordSpacing ?? 0)
        // <length>/<percentage> forms.
        v["vertical-align"] = style.verticalAlignLength.map { px($0) }
            ?? style.verticalAlignPercent.map { pct($0) }
            ?? verticalAlignCSS(style.verticalAlign)

        // --- flex / grid ---------------------------------------------------------
        v["flex-direction"] = flexDirectionCSS(style.flexDirection)
        v["flex-wrap"] = flexWrapCSS(style.flexWrap)
        v["flex-grow"] = num(Double(style.flexGrow))
        v["flex-shrink"] = num(Double(style.flexShrink))
        v["flex-basis"] = flexBasisCSS(style.flexBasis)
        v["justify-content"] = justifyContentCSS(style.justifyContent)
        v["align-items"] = alignItemsCSS(style.alignItems)
        v["align-self"] = alignSelfCSS(style.alignSelf)
        v["order"] = String(style.order)
        v["gap"] = gapCSS(style)
        v["row-gap"] = gapComponentCSS(style.rowGap ?? style.gap, style.rowGapPercent)
        v["column-gap"] = gapComponentCSS(style.columnGap ?? style.gap, style.columnGapPercent)
        gridValues(style, box: box, into: &v)

        // --- transform ------------------------------------------------------------- `translate(0)` computes to the
        // identity matrix, not `the function list's matrix (`matrix()`/`matrix3d()`), percentages of the reference box;
        // the individual properties are not part of it.
        v["transform"] = style.computedTransformCSS(borderBox: box.rect?.size ?? .zero)

        return v
    }

    /// The `font-family` a page that never declares one gets from us. WebKit's
    /// own UA default differs (it is the platform's standard font), so the diff
    /// treats "both sides are on their own UA default" as a match — see
    /// `uaDefaultEquivalent`.
    static let uaDefaultFontFamily = "-apple-system"

    // MARK: - Comparison

    /// True when our serialised value and WebKit's mean the same computed value.
    /// Everything here is a *serialisation* equivalence (number formatting,
    /// colour notation, keyword aliases the two engines both accept for the same
    /// computed value) — never a "close enough" on the value itself.
    static func matches(property: String, ours: String, webkit: String) -> Bool {
        let a = normalise(ours), b = normalise(webkit)
        if a == b { return true }

        // A track list (resolved `grid-template-*`): token by token, px to the
        // used-value tolerance, names and keywords exactly.
        if property == "grid-template-columns" || property == "grid-template-rows" {
            let ta = a.split(separator: " "), tb = b.split(separator: " ")
            if ta.count == tb.count, ta.count > 1 {
                return zip(ta, tb).allSatisfy { x, y in
                    if x == y { return true }
                    guard x.hasSuffix("px"), y.hasSuffix("px"),
                          let nx = Double(x.dropLast(2)), let ny = Double(y.dropLast(2)) else { return false }
                    return abs(nx - ny) <= 0.6
                }
            }
        }

        // Lengths and plain numbers: compare numerically so "0px" == "0" and
        // 6-vs-4 decimal digits is not a finding. A *used* value carries the
        // layout's sub-pixel noise, so it gets the same 0.6 px tolerance the
        // ladder's box table uses — anything tighter would make this column
        // stricter than the boxes-off column it sits next to.
        if let x = number(a), let y = number(b) {
            return abs(x - y) <= (usedValueProperties.contains(property) ? 0.6 : 0.05)
        }

        // Colours in any notation.
        if let ca = color(a), let cb = color(b) {
            return abs(ca.0 - cb.0) <= 1 && abs(ca.1 - cb.1) <= 1
                && abs(ca.2 - cb.2) <= 1 && abs(ca.3 - cb.3) <= 0.01
        }

        // `matrix(...)`: numeric, component-wise.
        if a.hasPrefix("matrix"), b.hasPrefix("matrix") {
            let xs = numbers(in: a), ys = numbers(in: b)
            if xs.count == ys.count, !xs.isEmpty {
                return zip(xs, ys).allSatisfy { abs($0 - $1) <= 0.001 }
            }
        }

        switch property {
        case "font-family":
            return familyList(a) == familyList(b)
        case "justify-content":
            // CSS Box Alignment: the initial value is `normal`, which behaves as `flex-start` in a flex container;
            // WebKit reports `normal` where our model stores the flex-start it resolves to. (so it is no longer an
            // alias here.)
            let s: Set<String> = ["normal", "flex-start"]
            return s.contains(a) && s.contains(b)
        case "align-items", "align-self":
            let s: Set<String> = ["normal", "stretch", "auto"]
            return s.contains(a) && s.contains(b)
        case "min-width", "min-height":
            // `auto` is the initial value (Sizing 3) and computes to 0 for a
            // non-flex box, which is what WebKit reports for one and we for the other.
            let s: Set<String> = ["auto", "0px", "0"]
            return s.contains(a) && s.contains(b)
        case "gap", "row-gap", "column-gap":
            let s: Set<String> = ["normal", "normal normal", "0px", "0px 0px"]
            return s.contains(a) && s.contains(b)
        case "text-align":
            // `start` and `left` are the same computed value in an LTR document.
            let s: Set<String> = ["start", "left"]
            return s.contains(a) && s.contains(b)
        case "letter-spacing", "word-spacing":
            let s: Set<String> = ["normal", "0px", "0"]
            return s.contains(a) && s.contains(b)
        case "background-image":
            // Both sides name the same resource; only the base is comparable when ours could not be made absolute.
            // Layer by layer: a gradient layer must match exactly.
            let la = CSSValueParser.splitTopLevelCommaList(a), lb = CSSValueParser.splitTopLevelCommaList(b)
            guard la.count == lb.count, !la.isEmpty else { return false }
            return zip(la, lb).allSatisfy { x, y in
                if x == y { return true }
                if x.hasPrefix("url("), y.hasPrefix("url(") { return urlTail(x) == urlTail(y) }
                return false
            }
        case "transform":
            // `none` and the identity matrix are the same computed value.
            let identity: Set<String> = ["none", "matrix(1, 0, 0, 1, 0, 0)"]
            return identity.contains(a) && identity.contains(b)
        default:
            return false
        }
    }

    /// Both sides sitting on their own (different) UA default — a cascade match.
    static func uaDefaultEquivalent(property: String, ours: String, webkit: String,
                                    ourDefaults: [String: String], webkitDefaults: [String: String]) -> Bool {
        guard property == "font-family" else { return false }
        guard let od = ourDefaults[property], let wd = webkitDefaults[property] else { return false }
        return familyList(normalise(ours)) == familyList(normalise(od))
            && familyList(normalise(webkit)) == familyList(normalise(wd))
    }

    // MARK: - Value formatting

    /// WebKit's number formatting for a CSS length: integers print bare, other
    /// values to 6 significant digits with the trailing zeros trimmed.
    static func number(_ v: CGFloat) -> String { num(Double(v)) }

    static func num(_ v: Double) -> String {
        if !v.isFinite { return "0" }
        if let whole = Int(exactly: v.rounded()), abs(Double(whole) - v) < 1e-6 { return String(whole) }
        var s = String(format: "%.6g", v)
        if s.contains("e") { s = String(format: "%.4f", v) }
        while s.contains("."), s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s == "-0" ? "0" : s
    }

    static func px(_ v: CGFloat) -> String { num(Double(v)) + "px" }
    /// A stored percentage — every `*Percent` field in `ResolvedStyle` holds the
    /// **fraction** (`25%` is 0.25) — as CSS: `25%`. (This printed `0.25%`.)
    private static func pct(_ v: CGFloat) -> String { num(Double(v) * 100) + "%" }

    /// Serialize computed units before the layout-dependent scaling used when painting rounded corners.
    private static func serializeBorderRadius(_ radius: CSSBorderRadius, into values: inout [String: String]) {
        if radius.isUniform {
            let value = px(radius.uniform)
            for name in radiusCorners { values[name] = value }
            values["border-radius"] = value
            return
        }

        let horizontal: [String]
        let vertical: [String]
        if let axes = radius.axes {
            func css(_ axis: CSSLengthPercent) -> String {
                axis.isPercent ? number(axis.value) + "%" : px(axis.value)
            }
            horizontal = (0..<4).map { css(axes[2 * $0]) }
            vertical = (0..<4).map { css(axes[2 * $0 + 1]) }
        } else {
            horizontal = [radius.topLeft, radius.topRight, radius.bottomRight, radius.bottomLeft].map(px)
            vertical = horizontal
        }

        for (index, name) in radiusCorners.enumerated() {
            let left = horizontal[index], top = vertical[index]
            values[name] = left == top ? left : left + " " + top
        }

        func compact(_ corners: [String]) -> String {
            let count = corners[3] != corners[1] ? 4 : corners[2] != corners[0] ? 3 : corners[1] != corners[0] ? 2 : 1
            return corners.prefix(count).joined(separator: " ")
        }

        let x = compact(horizontal)
        values["border-radius"] = horizontal == vertical ? x : x + " / " + compact(vertical)
    }

    static func colorCSS(_ c: Color) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        #if os(watchOS)
        let ui = UIColor(c)   // no trait collections on watchOS
        #else
        let ui = UIColor(c).resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        #endif
        guard ui.getRed(&r, green: &g, blue: &b, alpha: &a) else { return "rgb(0, 0, 0)" }
        let ri = Int((r * 255).rounded()), gi = Int((g * 255).rounded()), bi = Int((b * 255).rounded())
        if a >= 0.999 { return "rgb(\(ri), \(gi), \(bi))" }
        return "rgba(\(ri), \(gi), \(bi), \(num(Double(a))))"
    }

    private static func borderColor(_ side: Color?, _ shorthand: Color, _ current: Color) -> String {
        // `CSSBorder` keeps `currentColor` as a flag and resolves it against the element's `color`, so the stored
        // colour *is* the computed one: an authored `transparent` is `rgba(0, 0, 0, 0)`, not `currentColor`.
        _ = current
        return colorCSS(side ?? shorthand)
    }

    private static func isClear(_ c: Color) -> Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(c).getRed(&r, green: &g, blue: &b, alpha: &a)
        return a <= 0.001
    }

    private static func borderStyle(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        return t.isEmpty ? "none" : t
    }

    /// `top`/`right`/`bottom`/`left` the way WebKit's `getComputedStyle` reports
    /// them (`ComputedStyleExtractor::positionOffsetValue`):
    ///
    /// * **static** — the computed value: `auto`, a length, or a percentage.
    /// * **positioned, length** — the length (even when over-constrained).
    /// * **positioned, percentage** — px against the containing block: its width
    ///   for `left`/`right`, its height for `top`/`bottom`. For a relative box
    ///   that is the content box (the *available* height when the block's height
    ///   is `auto`); for an absolute/fixed box the positioned containing block's
    ///   padding box.
    /// * **relative, `auto`** — minus the opposite side's used offset (CSS 2.2
    ///   §9.4.3: `left = -right`, `top = -bottom`; `left`/`top` win when both
    ///   are set; a percentage `top`/`bottom` against an auto-height block does
    ///   not apply), `0px` when neither is set.
    /// * **absolute/fixed, `auto`** — the distance from the containing block's
    ///   padding edge to the box's margin edge, read off the layout rect.
    /// * **sticky, `auto`** — `auto`.
    ///
    /// Without the geometry (no box, no containing block) the computed value is the answer. The `used-value` tag on
    /// these properties stays: a mismatch on a positioned box is a layout difference. A `calc()` mixing `%` and a
    /// length has no inset storage yet — the parser folds it to px with the percentage taken of 100 px, which is also
    /// what layout offsets the box by, so that px is reported as our used value and the mismatch stands. The used
    /// margins WebKit reports for `auto` sides: the space layout gave them, read off the geometry.
    /// - absolutely positioned: against the positioned containing block and
    ///   the used insets (§10.3.7 / §10.6.4 — `margin: auto` centring, one
    ///   auto margin absorbing, equal negative vertical margins);
    /// - in flow: against the parent's content box with any relative offset
    ///   taken back out (§10.3.3). A block-level box in an **rtl** containing
    ///   block reports its used `margin-left` too, which absorbs the free space
    ///   there (WebKit `marginLeft()`; `margin-right` stays the specified value
    ///   unless it is `auto`, as WebKit's `CSSPropertyMarginRight` does).
    /// Every other side is the specified (percentage-resolved) value.
    private static func usedAutoMargins(_ style: ResolvedStyle, box: BoxContext, margin: CSSEdgeInsets)
        -> CSSEdgeInsets {
        var m = margin
        if style.marginAutoTop { m.top = 0 }
        if style.marginAutoRight { m.right = 0 }
        if style.marginAutoBottom { m.bottom = 0 }
        if style.marginAutoLeft { m.left = 0 }
        guard let rect = box.rect else { return m }
        switch style.position {
        case .absolute, .fixed:
            guard let cb = box.positionedContainingBlock else { return m }
            let left = style.usedInset(.left, base: cb.width)
            let right = style.usedInset(.right, base: cb.width)
            let top = style.usedInset(.top, base: cb.height)
            let bottom = style.usedInset(.bottom, base: cb.height)
            if style.marginAutoLeft || style.marginAutoRight, let left, let right {
                m.left = rect.minX - cb.minX - left
                m.right = cb.maxX - rect.maxX - right
            }
            if style.marginAutoTop || style.marginAutoBottom, let top, let bottom {
                m.top = rect.minY - cb.minY - top
                m.bottom = cb.maxY - rect.maxY - bottom
            }
        default:
            guard let cb = box.parentContentRect, !style.isFloatingBox else { return m }
            let rtl = style.direction == .rtl
            var dx: CGFloat = style.position == .sticky ? box.stickyOffset.width : 0
            if style.position == .relative {
                let l = style.usedInset(.left, base: cb.width)
                let r = style.usedInset(.right, base: cb.width)
                if let l, let r { dx = rtl ? -r : l } else { dx = l ?? (r.map { -$0 } ?? 0) }
            }
            let blockLevel: Bool
            switch style.display {
            case .block, .listItem, .table, .flex, .grid: blockLevel = true
            default: blockLevel = false
            }
            // a block child centred by its parent's `text-align: -webkit-center` (inherited, so read on the child)
            // reports the centring margin WebKit's `computeInlineDirectionMargins` gave it.
            let webkitCentred = blockLevel && style.textAlignWebkitCenter && style.textAlign == .center && !rtl
            if style.marginAutoLeft || (rtl && blockLevel) || webkitCentred { m.left = rect.minX - dx - cb.minX }
            if style.marginAutoRight { m.right = cb.maxX - (rect.maxX - dx) }
        }
        return m
    }

    private static func insetValues(_ style: ResolvedStyle, box: BoxContext, margin: CSSEdgeInsets)
        -> (top: String, right: String, bottom: String, left: String) {
        typealias Spec = (CGFloat?, CGFloat?, CSSCalcValue?)
        let calcs = style.insetCalc
        let specTop: Spec = (style.top, style.topPercent, calcs?.top)
        let specRight: Spec = (style.right, style.rightPercent, calcs?.right)
        let specBottom: Spec = (style.bottom, style.bottomPercent, calcs?.bottom)
        let specLeft: Spec = (style.left, style.leftPercent, calcs?.left)
        func computed(_ s: Spec) -> String {
            if let v = s.0 { return px(v) }
            if let p = s.1 { return pct(p) }
            if let c = s.2 { return c.serialized(unit: "px") }
            return "auto"
        }
        func resolve(_ s: Spec, _ base: CGFloat) -> CGFloat? {
            if let v = s.0 { return v }
            if let c = s.2 { return c.evaluate(percentBase: Double(base)).map { CGFloat($0) } ?? 0 }
            return s.1.map { $0 * base }
        }
        let computedAll = (computed(specTop), computed(specRight), computed(specBottom), computed(specLeft))
        guard box.rect != nil else { return computedAll }

        switch style.position {
        case .static:
            return computedAll

        case .relative, .sticky:
            guard let cb = box.parentContentRect else { return computedAll }
            let heightBase = box.containingBlockHeightIsAuto
                ? (box.availableContainingBlockHeight ?? cb.height) : cb.height
            let top = resolve(specTop, heightBase), bottom = resolve(specBottom, heightBase)
            let left = resolve(specLeft, cb.width), right = resolve(specRight, cb.width)
            if style.position == .sticky {
                return (top.map(px) ?? "auto", right.map(px) ?? "auto",
                        bottom.map(px) ?? "auto", left.map(px) ?? "auto")
            }
            // The offsets layout actually applies (CSS 2.2 §9.4.3, LTR).
            func applies(_ s: Spec) -> Bool {
                s.0 != nil || ((s.1 != nil || s.2 != nil) && !box.containingBlockHeightIsAuto)
            }
            let dy: CGFloat = applies(specTop) ? (top ?? 0) : (applies(specBottom) ? -(bottom ?? 0) : 0)
            // Over-constrained: `right` wins in an rtl containing block.
            let dx: CGFloat = (style.direction == .rtl && left != nil && right != nil)
                ? -(right ?? 0) : (left ?? (right.map { -$0 } ?? 0))
            return (px(top ?? dy), px(right ?? -dx), px(bottom ?? -dy), px(left ?? dx))

        case .absolute, .fixed:
            guard let cb = box.positionedContainingBlock, let rect = box.rect else { return computedAll }
            let top = resolve(specTop, cb.height), bottom = resolve(specBottom, cb.height)
            let left = resolve(specLeft, cb.width), right = resolve(specRight, cb.width)
            return (px(top ?? (rect.minY - margin.top - cb.minY)),
                    px(right ?? (cb.maxX - rect.maxX - margin.right)),
                    px(bottom ?? (cb.maxY - rect.maxY - margin.bottom)),
                    px(left ?? (rect.minX - margin.left - cb.minX)))
        }
    }

    private static func intrinsicKeywordCSS(_ k: CSSIntrinsicSize) -> String {
        switch k { case .minContent: "min-content"; case .maxContent: "max-content"; case .fitContent: "fit-content" }
    }

    private static func lengthOrAuto(_ v: CGFloat?, _ percent: CGFloat?) -> String {
        if let v { return px(v) }
        if let percent { return pct(percent) }
        return "auto"
    }

    private static func minLength(_ v: CGFloat?, _ percent: CGFloat?) -> String {
        if let v { return px(v) }
        if let percent { return pct(percent) }
        return "0px"
    }

    /// The CSSOM form of a stored size expression (`*CalcExpr`, px and % only):
    /// the parser's non-negative `max(0px, …)` guard is dropped and a
    /// `scalar + percent` sum is written percentage first with a signed length
    /// (Values 4 §10.12 sort order), as WebKit does: `calc(100% - 54px)`.
    /// Anything else is the stored text.
    private static func calcSizeCSS(_ expr: String) -> String {
        guard var value = CSSCalc.evaluate(expr, accepts: [.length], percentAs: .length,
                                           resolve: { v, unit in unit == "px" ? v : nil })?.value
        else { return expr }
        if case .function("max", let args) = value, args.count == 2,
           args[0] == .linear(scalar: 0, percent: 0) {
            value = args[1]
        }
        guard case .linear(let s, let p) = value else { return expr }
        func n(_ d: Double) -> String { d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(d) }
        if p == 0 { return n(s) + "px" }
        if s == 0 { return n(p) + "%" }
        return "calc(\(n(p))% \(s < 0 ? "-" : "+") \(n(abs(s)))px)"
    }

    private static func maxLength(_ v: CGFloat?, _ percent: CGFloat?) -> String {
        if let v { return px(v) }
        if let percent { return pct(percent) }
        return "none"
    }

    private static func lineHeightCSS(_ s: ResolvedStyle) -> String {
        if s.lineHeightIsNormal && s.lineHeight == nil { return "normal" }
        // A `<number>` resolves to number x font-size, unrounded (WebKit's getComputedStyle: 16pt x 1.5 is "32px", 15px
        // x 1.3 "19.5px"); `lineHeight` holds the *used* value, truncated to whole pixels like WebKit's layout
        // (`CSSValueParser.usedLineHeight`).
        if let m = s.lineHeightMultiplier, s.lineHeight != nil { return px(m * (s.fontSize ?? 16)) }
        if let lh = s.lineHeight { return px(lh) }
        if let m = s.lineHeightMultiplier { return px(m * (s.fontSize ?? 16)) }
        return "normal"
    }

    private static func fontFamilyCSS(_ raw: String) -> String {
        let raw = ResolvedStyle.authoredFontFamily(raw)
        let parts = raw.split(separator: ",").map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n'\""))
        }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return uaDefaultFontFamily }
        // WebKit quotes a family whose name is not a single CSS identifier.
        return parts.map { p -> String in
            let needsQuotes = p.contains(" ") || p.first.map { $0.isNumber } == true
            return needsQuotes ? "\"\(p)\"" : p
        }.joined(separator: ", ")
    }

    private static func fontWeightCSS(_ w: Font.Weight?) -> String {
        switch w {
        // Same mapping as `CSSValueParser.parseFontWeight` and
        // `WebFontRegistry.cssWeight`, which pick the face we paint with:
        // CSS 100 is stored as `.thin`, 200 as `.ultraLight`.
        case .some(.thin): return "100"
        case .some(.ultraLight): return "200"
        case .some(.light): return "300"
        case .some(.regular): return "400"
        case .some(.medium): return "500"
        case .some(.semibold): return "600"
        case .some(.bold): return "700"
        case .some(.heavy): return "800"
        case .some(.black): return "900"
        default: return "400"
        }
    }

    private static func backgroundImageCSS(_ s: ResolvedStyle) -> String {
        let layers = s.backgroundImageLayers
        guard !layers.isEmpty else { return "none" }
        let parts = layers.map { layer -> String in
            // URLs absolute (resolved against the document, as CSSOM does), gradients in WebKit's computed form.
            if let url = layer.url {
                if let base = documentBaseURL, let abs = URL(string: url, relativeTo: base)?.absoluteURL {
                    return "url(\"\(abs.absoluteString)\")"
                }
                return "url(\"\(url)\")"
            }
            if let g = layer.gradient {
                if let spec = g.spec { return spec.cssText }
                switch g.kind {
                case .linear: return "linear-gradient(" + g.colors.map(colorCSS).joined(separator: ", ") + ")"
                case .radial: return "radial-gradient(" + g.colors.map(colorCSS).joined(separator: ", ") + ")"
                case .conic: return "conic-gradient(" + g.colors.map(colorCSS).joined(separator: ", ") + ")"
                }
            }
            return "none"
        }
        return parts.joined(separator: ", ")
    }

    private static func gapCSS(_ s: ResolvedStyle) -> String {
        let row = gapComponentCSS(s.rowGap ?? s.gap, s.rowGapPercent)
        let col = gapComponentCSS(s.columnGap ?? s.gap, s.columnGapPercent)
        return row == col ? row : "\(row) \(col)"
    }

    /// One `row-gap` / `column-gap`. We cannot tell an authored `0` from an undeclared gap; `normal` is the initial
    /// value WebKit reports for the latter, which is the overwhelmingly common case. Percentages stay percentages.
    private static func gapComponentCSS(_ v: CGFloat, _ p: CGFloat?) -> String {
        if let p { return num(Double(p * 100)) + "%" }
        return v == 0 ? "normal" : px(v)
    }

    // MARK: - Grid

    /// The grid properties. `grid-template-columns`/`-rows` of a **grid
    /// container** (a `grid`/`inline-grid` box the layout sized) are the CSSOM
    /// resolved value, Grid 2 §7.2.6: every track of the final grid (implicit
    /// ones included, collapsed `auto-fit` ones as `0px`) at its used size, the
    /// template's line names in brackets, a subgridded axis as `subgrid` + its
    /// own names per line. Any other box reports the computed value — the list
    /// as specified, `repeat()` kept. The rest are computed values
    /// (`CSSGridSerialization`); shorthands for `getComputedStyle` too.
    private static func gridValues(_ style: ResolvedStyle, box: BoxContext, into v: inout [String: String]) {
        let f = style.gridFields
        var used: GridUsedTracks.Entry? = nil
        if style.display == .grid || style.display == .inlineGrid, let rect = box.rect,
           let entry = box.gridTracks,
           abs(entry.borderBox.width - rect.width) < 0.5, abs(entry.borderBox.height - rect.height) < 0.5 {
            used = entry
        }
        func template(_ axis: GridUsedTracks.Axis?, _ t: CSSGridTemplate?, legacy: [CSSGridTrack]) -> String {
            if let axis {
                if axis.isSubgrid {
                    var names = t?.subgridNames ?? []
                    while names.count < axis.sizes.count + 1 { names.append([]) }
                    return (["subgrid"] + names.map(CSSGridSerialization.lineNames)).joined(separator: " ")
                }
                if axis.sizes.isEmpty { return "none" }
                var parts: [String] = []
                for i in 0...axis.sizes.count {
                    if i < axis.names.count, !axis.names[i].isEmpty {
                        parts.append(CSSGridSerialization.lineNames(axis.names[i]))
                    }
                    if i < axis.sizes.count { parts.append(px(max(0, axis.sizes[i]))) }
                }
                return parts.joined(separator: " ")
            }
            // A style that never went through the grid grammar keeps its legacy list.
            if t == nil, !legacy.isEmpty { return trackListCSS(legacy) }
            return CSSGridSerialization.specifiedTemplate(t)
        }
        let columns = template(used?.columns, f.columns, legacy: style.gridTemplateColumns)
        let rows = template(used?.rows, f.rows, legacy: style.gridTemplateRows)
        let areas = CSSGridSerialization.areas(style.gridTemplateAreas)
        v["grid-template-columns"] = columns
        v["grid-template-rows"] = rows
        v["grid-template-areas"] = areas
        v["grid-auto-columns"] = CSSGridSerialization.autoTracks(f.autoColumns)
        v["grid-auto-rows"] = CSSGridSerialization.autoTracks(f.autoRows)
        v["grid-auto-flow"] = CSSGridSerialization.autoFlow(style.gridAutoFlow)
        v["grid-row-start"] = CSSGridSerialization.line(f.rowStart)
        v["grid-row-end"] = CSSGridSerialization.line(f.rowEnd)
        v["grid-column-start"] = CSSGridSerialization.line(f.columnStart)
        v["grid-column-end"] = CSSGridSerialization.line(f.columnEnd)
        v["grid-row"] = CSSGridSerialization.linePair(f.rowStart, f.rowEnd)
        v["grid-column"] = CSSGridSerialization.linePair(f.columnStart, f.columnEnd)
        v["grid-area"] = CSSGridSerialization.area(f)
        // `grid-template` (§7.4): `<rows> / <columns>`, or the areas form — each
        // row's string followed by its size — when the rows carry no names.
        if style.gridTemplateAreas.isEmpty {
            v["grid-template"] = rows == "none" && columns == "none" ? "none" : "\(rows) / \(columns)"
        } else {
            let rowSizes = rows.split(separator: " ").map(String.init)
            if rowSizes.count == style.gridTemplateAreas.count, !rows.contains("[") {
                let body = zip(style.gridTemplateAreas, rowSizes)
                    .map { "\"" + $0.0.joined(separator: " ") + "\" " + $0.1 }.joined(separator: " ")
                v["grid-template"] = columns == "none" ? body : "\(body) / \(columns)"
            } else {
                v["grid-template"] = ""
            }
        }
    }

    private static func trackListCSS(_ tracks: [CSSGridTrack]) -> String {
        guard !tracks.isEmpty else { return "none" }
        return tracks.map { t -> String in
            switch t {
            case .fixed(let v): return px(v)
            case .fractional(let f): return num(Double(f)) + "fr"
            case .auto: return "auto"
            case .contentSized: return "max-content"
            case .minmax(let lo, let hi):
                let hiS: String
                switch hi {
                case .fixed(let v): hiS = px(v)
                case .fractional(let f): hiS = num(Double(f)) + "fr"
                case .auto: hiS = "auto"
                }
                return "minmax(\(px(lo)), \(hiS))"
            }
        }.joined(separator: " ")
    }

    // MARK: - Enum → CSS keyword

    private static func positionCSS(_ p: CSSPosition) -> String {
        switch p { case .static: "static"; case .relative: "relative"; case .absolute: "absolute"; case .fixed: "fixed"; case .sticky: "sticky" }
    }
    private static func visibilityCSS(_ v: CSSVisibility) -> String {
        switch v { case .visible: "visible"; case .hidden: "hidden"; case .collapse: "collapse" }
    }
    private static func overflowCSS(_ o: CSSOverflow) -> String {
        switch o { case .visible: "visible"; case .hidden: "hidden"; case .scroll: "scroll"; case .auto: "auto"; case .clip: "clip" }
    }
    private static func textAlignCSS(_ t: CSSTextAlign) -> String {
        switch t { case .left: "left"; case .center: "center"; case .right: "right"; case .justify: "justify" }
    }
    private static func textTransformCSS(_ t: CSSTextTransform) -> String {
        switch t { case .none: "none"; case .uppercase: "uppercase"; case .lowercase: "lowercase"; case .capitalize: "capitalize"; case .fullWidth: "full-width" }
    }
    private static func whiteSpaceCSS(_ w: CSSWhiteSpace) -> String {
        switch w { case .normal: "normal"; case .nowrap: "nowrap"; case .pre: "pre"; case .preWrap: "pre-wrap"; case .preLine: "pre-line"; case .breakSpaces: "break-spaces" }
    }
    private static func verticalAlignCSS(_ v: CSSVerticalAlign) -> String {
        switch v {
        case .baseline: "baseline"; case .top: "top"; case .middle: "middle"; case .bottom: "bottom"
        case .textTop: "text-top"; case .textBottom: "text-bottom"; case .sub: "sub"; case .super: "super"
        }
    }
    private static func flexDirectionCSS(_ d: CSSFlexDirection) -> String {
        switch d { case .row: "row"; case .column: "column"; case .rowReverse: "row-reverse"; case .columnReverse: "column-reverse" }
    }
    private static func flexWrapCSS(_ w: CSSFlexWrap) -> String {
        switch w { case .nowrap: "nowrap"; case .wrap: "wrap"; case .wrapReverse: "wrap-reverse" }
    }
    private static func flexBasisCSS(_ b: CSSFlexBasis) -> String {
        switch b { case .auto: "auto"; case .content: "content"; case .length(let v): px(v); case .percent(let p): pct(p) }
    }
    // the Box Alignment keywords as computed.
    private static func justifyContentCSS(_ j: CSSJustifyContent) -> String { j.cssKeyword }
    private static func alignItemsCSS(_ a: CSSAlignItems) -> String { a.cssKeyword }
    private static func alignSelfCSS(_ a: CSSAlignSelf) -> String { a.cssKeyword }
    private static func textDecorationCSS(_ d: CSSTextDecoration) -> String {
        var parts: [String] = []
        if d.underline { parts.append("underline") }
        if d.overline { parts.append("overline") }
        if d.lineThrough { parts.append("line-through") }
        if d.blink { parts.append("blink") }
        return parts.isEmpty ? "none" : parts.joined(separator: " ")
    }
    private static func textDecorationStyleCSS(_ s: CSSTextDecorationStyle) -> String {
        switch s { case .solid: "solid"; case .double: "double"; case .dotted: "dotted"; case .dashed: "dashed"; case .wavy: "wavy" }
    }
    private static func textDecorationLengthCSS(_ l: CSSTextDecorationLength) -> String {
        switch l { case .auto: "auto"; case .fromFont: "from-font"; case .px(let v): px(v); case .percent(let f): pct(f) }
    }
    /// WebKit's form: `<color> <x> <y> <blur>` per layer, comma-separated.
    private static func textShadowCSS(_ shadows: [CSSTextShadow], currentColor: Color) -> String {
        guard !shadows.isEmpty else { return "none" }
        return shadows.map { sh in
            "\(colorCSS(sh.color ?? currentColor)) \(px(sh.offsetX)) \(px(sh.offsetY)) \(px(sh.blur))"
        }.joined(separator: ", ")
    }

    // MARK: - Parsing helpers (comparison side)

    private static func normalise(_ s: String) -> String {
        let collapsed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .joined(separator: " ")
        return collapsed.lowercased()
    }

    /// A bare number or a single `px` length, as a Double.
    private static func number(_ s: String) -> Double? {
        var t = s
        if t.hasSuffix("px") { t.removeLast(2) }
        guard !t.isEmpty else { return nil }
        return Double(t)
    }

    private static func numbers(in s: String) -> [Double] {
        s.split(whereSeparator: { "(), ".contains($0) }).compactMap { Double($0) }
    }

    /// `rgb()`/`rgba()`/`#rrggbb`/`transparent` → 0-255 channels + alpha.
    private static func color(_ s: String) -> (Double, Double, Double, Double)? {
        if s == "transparent" { return (0, 0, 0, 0) }
        // CSS Color 4 `color(srgb r g b [/ a])` (WebKit serialises system colours that way, e.g. a disabled text
        // field's)
        if s.hasPrefix("color(srgb") {
            let n = s.dropFirst("color(srgb".count).split(whereSeparator: { "()/ ,".contains($0) }).compactMap { Double($0) }
            if n.count >= 3 { return (n[0] * 255, n[1] * 255, n[2] * 255, n.count >= 4 ? n[3] : 1) }
            return nil
        }
        if s.hasPrefix("rgb") {
            let n = numbers(in: s)
            if n.count == 3 { return (n[0], n[1], n[2], 1) }
            if n.count == 4 { return (n[0], n[1], n[2], n[3]) }
            return nil
        }
        if s.hasPrefix("#") {
            let hex = String(s.dropFirst())
            func byte(_ i: Int) -> Double? {
                let chars = Array(hex)
                guard chars.count >= i * 2 + 2 else { return nil }
                return Double(Int(String(chars[i*2...i*2+1]), radix: 16) ?? -1)
            }
            if hex.count == 6, let r = byte(0), let g = byte(1), let b = byte(2) { return (r, g, b, 1) }
        }
        return nil
    }

    private static func familyList(_ s: String) -> [String] {
        s.split(separator: ",").map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n'\""))
        }.filter { !$0.isEmpty }
    }

    private static func urlTail(_ s: String) -> String {
        let inner = s.replacingOccurrences(of: "url(", with: "")
            .replacingOccurrences(of: ")", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        return inner.split(separator: "/").last.map(String.init) ?? inner
    }
}

// the sticky offsets the last layout baked into its rects, published by the renderer for the computed-style instrument.
extension ComputedStyleSerializer {
    nonisolated(unsafe) static var stickyLayoutOffsets: [UUID: CGSize] = [:]
    /// the collapsed borders of the last layout.
    nonisolated(unsafe) static var collapsedLayoutBorders: [UUID: CSSBorder] = [:]
    /// the document URL relative `url()`s resolve against.
    nonisolated(unsafe) static var documentBaseURL: URL?
    /// the *untransformed* border boxes of the last layout. The comparison's rects are the transformed ones
    /// (`getBoundingClientRect`); CSSOM's used `width`/`height`/insets/margins ignore transforms, so the computed-style
    /// walker reads these.
    nonisolated(unsafe) static var untransformedLayoutRects: [UUID: CGRect] = [:]
}
