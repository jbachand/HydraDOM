#if canImport(UIKit)
import UIKit

/// Rules the UIKit renderer and HydraDOM share (moved out of `UIKitRenderView` 2026-12-22, HydraDOM package split).
/// `UIKitRenderView` keeps forwarding statics with the old names.
nonisolated enum RenderRules {
    /// Tags whose box is a *replaced* element: it paints its own content and can
    /// never be represented by the attributed string of an inline run.
    static let replacedInlineTags: Set<String> = [
        "img", "svg", "canvas", "video", "audio", "iframe", "embed", "object",
        "input", "select", "textarea", "button", "progress", "meter"
    ]

    /// Source-over composite of `top` onto `base`, in sRGB, returning an opaque
    /// colour. Used wherever one colour has to stand in for a stack of surfaces.
    static func flatten(_ top: UIColor, over base: UIColor) -> UIColor {
        var tr: CGFloat = 0, tg: CGFloat = 0, tb: CGFloat = 0, ta: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        guard top.getRed(&tr, green: &tg, blue: &tb, alpha: &ta),
              base.getRed(&br, green: &bg, blue: &bb, alpha: &ba) else { return top }
        if ta >= 0.999 { return top }
        return UIColor(
            red: tr * ta + br * (1 - ta),
            green: tg * ta + bg * (1 - ta),
            blue: tb * ta + bb * (1 - ta),
            alpha: 1
        )
    }

    /// `url(#id)` → `id`.
    static func svgPaintReference(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let t = raw.trimmingCharacters(in: .whitespaces)
        guard t.lowercased().hasPrefix("url("), let hash = t.firstIndex(of: "#") else { return nil }
        let rest = t[t.index(after: hash)...]
        let id = rest.prefix { $0 != ")" && $0 != "\"" && $0 != "'" }
        return id.isEmpty ? nil : String(id)
    }

    /// Where the renderer parks a decoded image's pixel size for the layout
    /// engine (`CSSPositionedLayout.replacedIntrinsicSize`). `DOMNode` lives in
    /// Vendor/JeffJS, so the slot is an attribute; `setAttribute` lower-cases the
    /// name, so both sides must spell it in lower case.
    static let intrinsicWidthAttribute = "__intrinsicwidth"
    static let intrinsicHeightAttribute = "__intrinsicheight"

    /// Maps a UIKit text replacement onto the DOM event data a browser reports. Returns `(key, code, data, inputType)`;
    /// `code` is left nil so `ScriptEngine` derives it.
    static func editingEventData(replacement: String, deletedLength: Int)
        -> (key: String?, code: String?, data: String?, inputType: String) {
        if replacement.isEmpty {
            return deletedLength > 0
                ? ("Backspace", "Backspace", nil, "deleteContentBackward")
                : (nil, nil, nil, "insertText")
        }
        if replacement == "\n" || replacement == "\r\n" {
            return ("Enter", "Enter", nil, "insertLineBreak")
        }
        if replacement.count == 1 {
            return (replacement, nil, replacement, "insertText")
        }
        return (nil, nil, replacement, "insertFromPaste")
    }
}
#endif
