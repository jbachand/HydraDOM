#if canImport(UIKit) && !os(watchOS)
import UIKit
import CoreText

// MARK: - Images with no picture on the HydraDOM path (2026-12-25, a browser app parity)
//
// Port of the browser app's `ImageFallbackView.draw` (Renderer/BrokenImagePainting.swift) and
// `UIKitNodeRenderer.imageFallback(for:style:hasSource:)`: an `<img>` whose load failed (`__imageerror`) paints
// WebKit's light-grey outline, the broken-image icon (when it fits) and its `alt` text; one with no source paints the
// outline and the alt text. HydraDOM drew nothing (the box stayed empty). The picture is rasterised at the border box's
// device size and drawn as an image entry (as the builder's border-image path does). `HYDRADOM_BROKEN_IMAGE_LEGACY=1` =
// nothing drawn (old); `HYDRADOM_BROKEN_IMAGE_DEBUG=1` prints `[HydraBroken]`.
nonisolated enum HydraBrokenImage {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_BROKEN_IMAGE_LEGACY"] == "1"
        if on { print("[HydraBroken] broken / source-less images draw nothing (HYDRADOM_BROKEN_IMAGE_LEGACY=1)") }
        return on
    }()
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_BROKEN_IMAGE_DEBUG"] == "1"

    /// The fallback picture of a `size` border box (CSS px) at `scale`; nil when the content box is 2 px or less.
    static func raster(size: CGSize, insets: UIEdgeInsets, failed: Bool, alt: String, font: UIFont?, color: UIColor,
                       scale: CGFloat) -> CGImage? {
        let box = CGRect(origin: .zero, size: size).inset(by: insets)
        guard box.width > 2, box.height > 2, size.width * scale < 8192, size.height * scale < 8192 else { return nil }
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = false
        return UIGraphicsImageRenderer(size: size, format: fmt).image { r in
            draw(in: r.cgContext, box: box, insets: insets, failed: failed, alt: alt, font: font, color: color, scale: scale)
        }.cgImage
    }

    /// `ImageFallbackView.draw` with the view's bounds as `box` inset by `insets` (y down).
    private static func draw(in ctx: CGContext, box: CGRect, insets: UIEdgeInsets, failed: Bool, alt: String,
                             font: UIFont?, color: UIColor, scale: CGFloat) {
        let s = max(1, scale)
        func snap(_ v: CGFloat) -> CGFloat { (v * s).rounded() / s }
        let cw = box.width, ch = box.height
        let bw = 1 / s
        let outer = CGRect(x: snap(box.minX), y: snap(box.minY),
                           width: snap(box.maxX) - snap(box.minX), height: snap(box.maxY) - snap(box.minY))
        ctx.setFillColor(CGColor(srgbRed: 192 / 255, green: 192 / 255, blue: 192 / 255, alpha: 1))
        ctx.fill(CGRect(x: outer.minX, y: outer.minY, width: outer.width, height: bw))
        ctx.fill(CGRect(x: outer.minX, y: outer.maxY - bw, width: outer.width, height: bw))
        ctx.fill(CGRect(x: outer.minX, y: outer.minY + bw, width: bw, height: max(0, outer.height - 2 * bw)))
        ctx.fill(CGRect(x: outer.maxX - bw, y: outer.minY + bw, width: bw, height: max(0, outer.height - 2 * bw)))

        let lbw = floor(64 / s) / 64
        let usableW = cw - 2 * lbw, usableH = ch - 2 * lbw
        var iconDrawn = false
        var iconOffsetY: CGFloat = 0
        if failed, usableW >= BrokenImageIcon.size, usableH >= BrokenImageIcon.size {
            let cx = max(0, (usableW - BrokenImageIcon.size) / 2)
            let cy = max(0, (usableH - BrokenImageIcon.size) / 2)
            iconOffsetY = insets.top + cy + lbw
            BrokenImageIcon.draw(in: ctx, at: CGPoint(x: snap(box.minX + cx + lbw), y: snap(box.minY + cy + lbw)))
            iconDrawn = true
        }

        guard !alt.isEmpty, let font else { return }
        let ctFont = font as CTFont
        let ascent = FontMetrics.contentAscent(ctFont)
        let fontHeight = ascent + FontMetrics.contentDescent(ctFont)
        let attributed = NSAttributedString(string: alt, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): ctFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let fits = iconDrawn ? (usableW >= textWidth && fontHeight <= iconOffsetY)
                             : (usableW >= textWidth && usableH >= fontHeight)
        guard fits else { return }
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: box.minX + 2 - lbw, y: box.minY + ascent + 2 - lbw)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
#endif
