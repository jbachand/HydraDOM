import Foundation
import CoreGraphics
import SwiftUI

// Text fill and stroke.
//
// WebKit's `-webkit-text-fill-color`, `-webkit-text-stroke-color`,
// `-webkit-text-stroke-width` and the `-webkit-text-stroke` shorthand (Compat
// Standard §5.1-§5.4; CSS Fill and Stroke 3 is the unprefixed successor, which
// WebKit does not ship — `text-fill-color` is not an alias there). All three
// are inherited. The fill colour paints the glyphs; `color` is only its
// initial value (`currentcolor`), so `color: #fff; -webkit-text-fill-color:
// transparent` draws invisible glyphs whose `color` still drives decorations,
// `text-shadow` and `box-shadow` defaults. The stroke is drawn over the fill,
// centred on the glyph outline, `stroke-width` wide.
//
// `currentcolor` is kept as the keyword and inherits as the keyword (Color 4
// §4.4): a child that sets `color` repaints an inherited `currentcolor` fill.

/// A `<color>` or `currentcolor` of a text paint property.
nonisolated public enum CSSTextPaintColor: Sendable, Hashable {
    case currentColor
    case color(Color)
}

nonisolated extension ResolvedStyle {
    /// The used glyph fill colour: `-webkit-text-fill-color`, `currentcolor`
    /// (initial) = `color`. nil when `color` itself is unset.
    public var usedTextFillColor: Color? {
        if case .color(let c)? = webkitTextFillColor { return c }
        return color
    }

    /// The used stroke colour (`currentcolor` = `color`).
    public var usedTextStrokeColor: Color? {
        if case .color(let c)? = webkitTextStrokeColor { return c }
        return color
    }

    /// `-webkit-text-stroke-width` in px (initial 0).
    public var usedTextStrokeWidth: CGFloat { webkitTextStrokeWidth ?? 0 }
}

nonisolated extension CSSValueParser {
    /// `<color> | currentcolor` of `-webkit-text-fill-color` / `-webkit-text-stroke-color`.
    func parseTextPaintColor(_ value: String) -> CSSTextPaintColor? {
        if Self.isCurrentColorKeyword(value) { return .currentColor }
        return parseColor(value).map { .color($0) }
    }

    /// `-webkit-text-stroke: <line-width> || <color>`; an omitted part is its
    /// initial value (0 / `currentcolor`).
    func parseTextStroke(_ value: String) -> (width: CGFloat, color: CSSTextPaintColor)? {
        let parts = Self.splitTopLevelComponents(value)
        guard !parts.isEmpty, parts.count <= 2 else { return nil }
        var width: CGFloat?
        var color: CSSTextPaintColor?
        for part in parts {
            if width == nil, let w = parseLineWidth(part) {
                width = w
            } else if color == nil, let c = parseTextPaintColor(part) {
                color = c
            } else {
                return nil
            }
        }
        return (width ?? 0, color ?? .currentColor)
    }

    /// Applies one of the four properties; false = invalid (dropped).
    func applyTextFillStroke(_ property: String, _ value: String, to style: inout ResolvedStyle) -> Bool {
        switch property {
        case "-webkit-text-fill-color":
            guard let c = parseTextPaintColor(value) else { return false }
            style.webkitTextFillColor = c
        case "-webkit-text-stroke-color":
            guard let c = parseTextPaintColor(value) else { return false }
            style.webkitTextStrokeColor = c
        case "-webkit-text-stroke-width":
            guard let w = parseLineWidth(value) else { return false }
            style.webkitTextStrokeWidth = w
        case "-webkit-text-stroke":
            guard let s = parseTextStroke(value) else { return false }
            style.webkitTextStrokeWidth = s.width
            style.webkitTextStrokeColor = s.color
        default:
            return false
        }
        return true
    }

    static let textFillStrokeProperties: [String] = [
        "-webkit-text-fill-color", "-webkit-text-stroke-color", "-webkit-text-stroke-width", "-webkit-text-stroke",
    ]
}
