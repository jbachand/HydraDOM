import SwiftUI
import CoreText
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Form-control theme (HTML §15.5, CSS UI 4 §7.2 `appearance`)
//
// WebKit styles a form control in two steps: the UA sheet (`html.css`) gives the values an `appearance: none` control
// computes to, and — only while `appearance` is `auto` — `RenderThemeIOS::adjust*Style` rewrites some of them after the
// cascade (the control's padding, its `min-height`, a date field's `min-width`, the button text colour). An author
// value still wins over the theme wherever WebKit lets it (padding, min-height), and an author `background`/`border` on
// a text field or a button turns the theme off altogether (`RenderTheme::isControlStyled`). Every number here was read
// off iOS WKWebView's `getComputedStyle`, so they are data:
//
//   text field / textarea  padding  trunc(0.25em) trunc(0.5em)     (html.css 0.2em 0.5em 0.3em / 2px 0.5em)
//   button, input buttons  padding  0 1em, min-height 20/11 em, black text   (html.css 0 6px, accent text)
//   select (menulist)      padding  0 trunc(0.5em) (not `multiple`), min-height max(15, int(20/11 em))
//   date / time fields     padding  0 trunc(0.5em), min-height as select, min-width = ceil(widest
//                          formatted sample + pad) in the control font (forced), black text
//   checkbox / radio       min-width/min-height 16px only while `appearance` is `auto`
//
// `trunc` is WebKit's `computeLength<int>` (`roundForImpreciseConversion`: +0.01, truncate).
nonisolated extension StyleResolver {

    /// The `type` keyword an `<input>` is styled by: an unknown or missing
    /// value is the Text state (HTML §4.10.5 "invalid value default").
    static func uaInputType(_ node: HNode) -> String {
        let raw = (node.attributeValue("type") ?? "text").trimmingCharacters(in: .whitespaces).lowercased()
        return uaKnownInputTypes.contains(raw) ? raw : "text"
    }

    static let uaKnownInputTypes: Set<String> = [
        "hidden", "text", "search", "tel", "url", "email", "password", "date", "month", "week",
        "time", "datetime-local", "number", "range", "color", "checkbox", "radio", "file",
        "submit", "image", "reset", "button",
    ]
    static let uaTextFieldInputTypes: Set<String> = ["text", "search", "tel", "url", "email", "password", "number"]
    static let uaDateFieldInputTypes: Set<String> = ["date", "time", "month", "week", "datetime-local"]
    static let uaPushButtonInputTypes: Set<String> = ["button", "submit", "reset"]

    /// The html.css `em` lengths of the form controls, against the control's
    /// own font-size (called from `resolveUAEmLengths`, before any author
    /// declaration).
    static func applyControlEmLengths(for node: HNode, tag: String, fs: CGFloat, style: inout ResolvedStyle) {
        switch tag {
        case "input":
            let type = uaInputType(node)
            if uaTextFieldInputTypes.contains(type) {
                style.padding = CSSEdgeInsets(top: 0.2 * fs, right: 0.5 * fs, bottom: 0.3 * fs, left: 0.5 * fs)
            } else if uaDateFieldInputTypes.contains(type) {
                style.padding = CSSEdgeInsets(top: 0.2 * fs, right: 0.5 * fs, bottom: 0.2 * fs, left: 0.5 * fs)
            }
        case "select":
            style.padding = CSSEdgeInsets(top: 0, right: 0.4 * fs, bottom: 0, left: 0.4 * fs)
        case "textarea":
            style.padding = CSSEdgeInsets(top: 2, right: 0.5 * fs, bottom: 2, left: 0.5 * fs)
        case "progress", "meter":
            style.width = (tag == "progress" ? 10 : 5) * fs
            style.height = fs
            style.verticalAlignLength = -0.2 * fs
        default:
            break
        }
    }

    /// WebKit iOS's `RenderTheme` adjustments for an `appearance: auto`
    /// control, applied after the cascade. `uaOrigin` is the element's UA
    /// origin (the `revert` snapshot): a property still equal to it was not
    /// set by the author.
    static func applyControlTheme(for node: HNode, style: inout ResolvedStyle, uaOrigin: ResolvedStyle) {
        guard let tag = node.tagName else { return }
        switch tag {
        case "input", "button", "select", "textarea": break
        default: return
        }
        let fs = max(0, style.fontSize ?? 11)
        /// `CSSPrimitiveValue::computeLength<int>` of `em` ems.
        func trunc(_ em: CGFloat) -> CGFloat { CGFloat(Int(em * fs + 0.01)) }
        let paddingIsUA = style.padding == uaOrigin.padding && style.paddingPercent == uaOrigin.paddingPercent
        let minHeightIsUA = style.minHeight == uaOrigin.minHeight && style.minHeightPercent == nil
            && style.minHeightCalcExpr == nil
        let colorIsUA = style.color == uaOrigin.color
        // `RenderTheme::isControlStyled`: an author background or border.
        let styled = style.backgroundColor != uaOrigin.backgroundColor
            || !style.backgroundImageLayers.isEmpty
            || !uaBordersEqual(style.border, uaOrigin.border)
        // `MenuListBaseHeight / MenuListBaseFontSize * fontSize`, at least `MenuListMinHeight`.
        let menuListMinHeight = max(15, (20 * fs / 11 + 0.01).rounded(.down))
        let type = tag == "input" ? uaInputType(node) : ""

        if type == "checkbox" || type == "radio" {
            // CSS UI 4 §7.2: the 16 px minimum is the native look's.
            if style.appearanceNone {
                if style.minWidth == uaOrigin.minWidth { style.minWidth = nil }
                if style.minHeight == uaOrigin.minHeight { style.minHeight = nil }
            } else {
                style.nativeControlLook = true
                // WebKit's `RenderTheme::minimumControlSize` — a checkbox or radio does not shrink: while its
                // `min-width`/`min-height` is still the UA one, the minimum is the control's own `width`/`height` when
                // that is a length, percentage or calc (a mobile theme's `width: 100%; height: 100%` toggle reports
                // `min-width: 100%`), and the 16 px native size only while the size is `auto`. The percentage stays a
                // percentage (resolved against the containing block by layout, like any `min-*`).
                if style.minWidth == uaOrigin.minWidth, style.minWidthPercent == nil,
                   style.minWidthCalcExpr == nil, style.minWidthSizing == nil,
                   style.width != nil || style.widthPercent != nil || style.widthCalcExpr != nil {
                    style.minWidth = style.width
                    style.minWidthPercent = style.width == nil ? style.widthPercent : nil
                    style.minWidthCalcExpr = style.width == nil && style.widthPercent == nil ? style.widthCalcExpr : nil
                }
                if style.minHeight == uaOrigin.minHeight, style.minHeightPercent == nil,
                   style.minHeightCalcExpr == nil,
                   style.height != nil || style.heightPercent != nil || style.heightCalcExpr != nil {
                    style.minHeight = style.height
                    style.minHeightPercent = style.height == nil ? style.heightPercent : nil
                    style.minHeightCalcExpr = style.height == nil && style.heightPercent == nil ? style.heightCalcExpr : nil
                }
                // WebKit iOS: a checked box's (zero-width) border colour is
                // transparent white (fp04b/fp05c computed).
                if node.attributeValue("checked") != nil, uaBordersEqual(style.border, uaOrigin.border) {
                    style.border.color = Color(.sRGB, red: 1, green: 1, blue: 1, opacity: 0)
                }
            }
            return
        }
        guard !style.appearanceNone else { return }

        if tag == "textarea" || uaTextFieldInputTypes.contains(type) {
            guard !styled else { return }
            style.nativeControlLook = true
            if paddingIsUA {
                style.padding = CSSEdgeInsets(top: trunc(0.25), right: trunc(0.5),
                                              bottom: trunc(0.25), left: trunc(0.5))
            }
        } else if tag == "button" || uaPushButtonInputTypes.contains(type) {
            guard !styled else { return }
            style.nativeControlLook = true
            if paddingIsUA { style.padding = CSSEdgeInsets(top: 0, right: fs, bottom: 0, left: fs) }
            if minHeightIsUA { style.minHeight = 20 * fs / 11 }
            if colorIsUA, type != "submit", node.attributeValue("disabled") == nil { style.color = .black }   // disabled keeps the UA grey
        } else if tag == "select" {
            style.nativeControlLook = !styled
            if colorIsUA { style.color = .black }   // html.css accent → theme black (u49)
            if paddingIsUA, node.attributeValue("multiple") == nil {
                style.padding = CSSEdgeInsets(top: 0, right: trunc(0.5), bottom: 0, left: trunc(0.5))
            }
            if minHeightIsUA {
                let heightIsAuto = style.height == nil && style.heightPercent == nil && style.heightCalcExpr == nil
                style.minHeight = heightIsAuto ? menuListMinHeight : 15
            }
        } else if uaDateFieldInputTypes.contains(type) {
            style.nativeControlLook = !styled
            if paddingIsUA { style.padding = CSSEdgeInsets(top: 0, right: trunc(0.5), bottom: 0, left: trunc(0.5)) }
            style.minHeight = menuListMinHeight
            style.minHeightPercent = nil
            style.minWidth = uaDateFieldMinWidth(type, style: style)
            style.minWidthPercent = nil
            // The theme forces `content-box` (CSSLayoutTest t324 under `* { box-sizing: border-box }`).
            style.boxSizing = .contentBox
            if colorIsUA { style.color = .black }
        }
    }

    static func uaBordersEqual(_ a: CSSBorder, _ b: CSSBorder) -> Bool {
        (a.topWidth ?? a.width) == (b.topWidth ?? b.width) && (a.rightWidth ?? a.width) == (b.rightWidth ?? b.width)
            && (a.bottomWidth ?? a.width) == (b.bottomWidth ?? b.width) && (a.leftWidth ?? a.width) == (b.leftWidth ?? b.width)
            && (a.topStyle ?? a.style) == (b.topStyle ?? b.style)
            && (a.rightStyle ?? a.style) == (b.rightStyle ?? b.style)
            && (a.bottomStyle ?? a.style) == (b.bottomStyle ?? b.style)
            && (a.leftStyle ?? a.style) == (b.leftStyle ?? b.style)
            && (a.topColor ?? a.color) == (b.topColor ?? b.color)
            && (a.rightColor ?? a.color) == (b.rightColor ?? b.color)
            && (a.bottomColor ?? a.color) == (b.bottomColor ?? b.color)
            && (a.leftColor ?? a.color) == (b.leftColor ?? b.color)
    }

    nonisolated(unsafe) private static var dateMinWidthCache: [String: CGFloat] = [:]
    private static let dateMinWidthLock = NSLock()

    /// WebKit iOS `LocalizedDateCache::estimatedMaximumWidthForDateType`: the
    /// widest en-US rendering of the field's value over every month, in the
    /// control's font, rounded up (measured: date 43/56/74/102/124 at
    /// 6/8/11/16/20 px, time 29/37/49/68/83, month 90, week 82 and
    /// datetime-local 139 at 11 px).
    static func uaDateFieldMinWidth(_ type: String, style: ResolvedStyle) -> CGFloat {
        let fs = style.fontSize ?? 11
        guard fs > 0 else { return 0 }
        let weight = ResolvedStyle.cssFontWeightNumber(style.fontWeight)
        let italic = style.fontStyle == "italic" || style.fontStyle == "oblique"
        let key = "\(type)|\(style.fontFamily ?? "")|\(weight)|\(italic)|\(fs)"
        dateMinWidthLock.lock()
        if let cached = dateMinWidthCache[key] { dateMinWidthLock.unlock(); return cached }
        dateMinWidthLock.unlock()
        #if canImport(UIKit)
        let face = FontMetrics.resolveFace(familyList: style.fontFamily, cssWeight: weight, italic: italic, size: fs)
        func width(_ s: String) -> CGFloat {
            let attr = NSAttributedString(string: s, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): face])
            return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attr), nil, nil, nil))
        }
        #else
        func width(_ s: String) -> CGFloat { CGFloat(s.count) * fs * 0.55 }
        #endif
        let shortMonths = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let months = ["January", "February", "March", "April", "May", "June", "July", "August",
                      "September", "October", "November", "December"]
        let time = "10:00\u{202F}AM"
        let result: CGFloat
        switch type {
        case "time":
            result = (width(time) + 0.5).rounded(.up)
        case "month":
            result = ((months.map { width("\($0) 2000") }.max() ?? 0) + 1).rounded(.up)
        case "week":
            result = (((1...53).map { width("Week \($0), 2000") }.max() ?? 0) + 1).rounded(.up)
        case "datetime-local":
            result = ((shortMonths.map { width("\($0) 28, 2000 at \(time)") }.max() ?? 0) + 1).rounded(.up)
        default:
            result = ((shortMonths.map { width("\($0) 28, 2000") }.max() ?? 0) + 1).rounded(.up)
        }
        dateMinWidthLock.lock()
        dateMinWidthCache[key] = result
        dateMinWidthLock.unlock()
        return result
    }
}
