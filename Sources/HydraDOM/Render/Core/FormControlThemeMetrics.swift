import UIKit
import SwiftUI

// MARK: - WebKit iOS form-control look (HTML §15.5, CSS UI 4 §7.2)
//
// What `RenderThemeIOS` paints for an `appearance: auto` control, redrawn with CoreGraphics so it matches WKWebView
// pixel for pixel rather than UIKit's own controls (whose look differs). Measured off the captures at native scale
// (3x): the text field's 0.5 px rounded stroke of black at 9.4 % alpha (231 on white, 243 at half coverage), the
// checkbox/radio 1.57 px ring of rgb(138,138,142) and accent-filled checked state with a white check / dot, the
// progress/meter pill inset 1 px (track rgb(228,228,229)), the pill-shaped filled buttons and menulists, the menulist's
// up/down chevrons and the `::placeholder` darkGray. `nativeControlLook` (set by `StyleResolver.applyControlTheme`)
// says whether the theme applies; an `appearance: none` or author-styled control paints its CSS box only.
enum FormControlTheme {
    static let accent = UIColor(red: 0, green: 136.0 / 255, blue: 1, alpha: 1)
    static let ring = UIColor(red: 138.0 / 255, green: 138.0 / 255, blue: 142.0 / 255, alpha: 1)
    static let fieldStroke = UIColor(white: 0, alpha: 0.094)
    static let track = UIColor(red: 228.0 / 255, green: 228.0 / 255, blue: 229.0 / 255, alpha: 1)
    static let meterFill = UIColor(red: 52.0 / 255, green: 199.0 / 255, blue: 89.0 / 255, alpha: 1)
    /// WebKit's UA `::placeholder { color: darkGray }`.
    static let placeholder = UIColor(red: 169.0 / 255, green: 169.0 / 255, blue: 169.0 / 255, alpha: 1)
    /// Corner radius of the text field / textarea stroke (constant: 20 and 43 px tall fields share it).
    static let fieldCornerRadius: CGFloat = 4.75

    enum Kind { case textField, textarea, pushButton, menuList, dateField, checkbox, radio, other }

    static func kind(of node: HNode) -> Kind {
        switch node.tagName {
        case "textarea": return .textarea
        case "button": return .pushButton
        case "select": return .menuList
        case "input":
            let type = StyleResolver.uaInputType(node)
            if StyleResolver.uaTextFieldInputTypes.contains(type) { return .textField }
            if StyleResolver.uaPushButtonInputTypes.contains(type) { return .pushButton }
            if StyleResolver.uaDateFieldInputTypes.contains(type) { return .dateField }
            if type == "checkbox" { return .checkbox }
            if type == "radio" { return .radio }
            return .other
        default: return .other
        }
    }

    /// Paint-time box style of a themed control: the theme draws the text
    /// field's edge itself (the computed `border-color` is not painted), and
    /// filled buttons / menulists / date fields are pills. Computed values are
    /// untouched (this is the renderer's copy).
    static func adjustPaintStyle(for node: HNode, _ style: inout ResolvedStyle) {
        guard style.nativeControlLook else { return }
        switch kind(of: node) {
        case .textField, .textarea:
            var border = style.border
            border.color = .clear
            border.topColor = .clear
            border.rightColor = .clear
            border.bottomColor = .clear
            border.leftColor = .clear
            style.border = border
            style.borderRadius.setAll(fieldCornerRadius)
        case .pushButton, .menuList, .dateField:
            style.borderRadius.setAll(9999)
        case .checkbox, .radio, .other:
            break
        }
    }
}

