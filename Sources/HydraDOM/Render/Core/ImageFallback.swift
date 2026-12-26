#if canImport(UIKit)
import UIKit
import CoreText

// MARK: - Images that show no picture (HTML §15.4.4; WebKit `RenderImage::paintReplaced`)
//
// An `<img>` with no image to paint — its request failed (`__imageerror`), or it
// never made one (no `src`/`srcset`) — is painted the way WebKit iOS paints a
// `RenderImage` without an image, in its content box (only when that box is more
// than 2 px each way):
//  * a light-grey (192) outline, one device pixel wide, inside the content box
//    edges (`drawRect` with a `1 / deviceScaleFactor` border);
//  * after a **failed** load, the broken-image icon (WebCore `missingImage@3x`,
//    16x16 CSS px) centred in the content box less the outline — only when the
//    box has room for all of it (a 12x12 or 30x10 box shows the outline only);
//  * the `alt` text, in the element's font and `color`, at (2 − ⅓, 2 − ⅓ + ascent)
//    from the content box's top-left — only when it fits the width and, with the
//    icon drawn, the space above the icon (a 20x20 box never shows its alt). `object-fit` / `object-position` do not
//    move any of it.
//
// Sizes come from layout (`CSSReplacedSizing.brokenImageNaturalSize`: the icon box is 20x20, grown to the alt text +
// 4). Measured on the WKWebView reference at 3x: *`.

/// What an image-less `<img>` paints; `nil` on the host view while it has (or
/// is still loading) a picture.
struct ImageFallbackContent: Equatable {
    /// Border + padding: the content box inside the view's border box.
    var contentInsets: UIEdgeInsets
    /// The load failed (draws the broken-image icon when it fits).
    var failed: Bool
    var altText: String
    var font: UIFont?
    var color: UIColor

    static func == (a: ImageFallbackContent, b: ImageFallbackContent) -> Bool {
        a.contentInsets == b.contentInsets && a.failed == b.failed && a.altText == b.altText
            && a.font == b.font && a.color == b.color
    }
}

/// WebCore's `missingImage` icon at 16x16 CSS px, drawn with CoreGraphics from
/// WebKit iOS's 3x raster (sampled on the reference): a 1 px frame whose blue-grey
/// runs (163,191,219) → (121,161,204) top to bottom, a 1 px white ring, a 12x12
/// square (49,157,210) → (34,131,192), and a white "?" (a 5.2 x 8.3 px glyph box
/// centred on the icon).
enum BrokenImageIcon {
    static let size: CGFloat = 16

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
        CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: 1)
    }

    /// A vertical ramp between the colours of the first and last device rows
    /// of `rect` (3x rows at y + 0.5/3 and maxY − 0.5/3).
    private static func fillRamp(_ ctx: CGContext, _ rect: CGRect, top: CGColor, bottom: CGColor) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                        colors: [top, bottom] as CFArray, locations: [0, 1]) else { return }
        ctx.saveGState()
        ctx.clip(to: rect)
        let half: CGFloat = 0.5 / 3
        ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.midX, y: rect.minY + half),
                               end: CGPoint(x: rect.midX, y: rect.maxY - half),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.restoreGState()
    }

    /// The "?": the system font at medium weight (the closest fit of the
    /// candidates tried against WebKit's 3x icon), its glyph box scaled to
    /// 5.2 x 8.3 px and centred on (7.85, 7.85).
    private static let questionMark: CGPath? = {
        guard let base = CTFontCreateUIFontForLanguage(.system, 64, nil) else { return nil }
        let traits = [kCTFontWeightTrait: 0.23] as CFDictionary
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(
            CTFontCopyFontDescriptor(base), [kCTFontTraitsAttribute: traits] as CFDictionary)
        let font = CTFontCreateWithFontDescriptor(descriptor, 64, nil)
        var ch: UniChar = 0x3F
        var glyph: CGGlyph = 0
        guard CTFontGetGlyphsForCharacters(font, &ch, &glyph, 1),
              let path = CTFontCreatePathForGlyph(font, glyph, nil) else { return nil }
        // Glyph space is y-up: flip while fitting the glyph box.
        let box = path.boundingBoxOfPath
        guard box.width > 0, box.height > 0 else { return nil }
        let sx = 5.2 / box.width, sy = 8.3 / box.height
        var t = CGAffineTransform(translationX: 7.85 - box.midX * sx, y: 7.85 + box.midY * sy).scaledBy(x: sx, y: -sy)
        return path.copy(using: &t)
    }()

    /// Draws the icon with its top-left corner at `origin` (CSS px, y down).
    static func draw(in ctx: CGContext, at origin: CGPoint) {
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y)
        fillRamp(ctx, CGRect(x: 0, y: 0, width: 16, height: 16),
                 top: rgb(163, 191, 219), bottom: rgb(121, 161, 204))
        ctx.setFillColor(rgb(255, 255, 255))
        ctx.fill(CGRect(x: 1, y: 1, width: 14, height: 14))
        fillRamp(ctx, CGRect(x: 2, y: 2, width: 12, height: 12),
                 top: rgb(49, 157, 210), bottom: rgb(34, 131, 192))
        if let mark = questionMark {
            ctx.addPath(mark)
            ctx.setFillColor(rgb(255, 255, 255))
            ctx.fillPath()
        }
        ctx.restoreGState()
    }
}

#endif
