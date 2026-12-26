#if canImport(UIKit)
import UIKit
import SwiftUI
import QuartzCore

// MARK: - Paint helpers

enum CSSPaint {

    static let shadowLayerName = "css-box-shadow"
    static let insetShadowLayerName = "css-inset-shadow"
    static let backgroundLayerName = "css-background"
    static let clipMaskName = "css-clip-mask"

    // MARK: Rounded-rect geometry

    /// Per-corner rounded rectangle honouring the CSS overlap-reduction rule. Elliptical and percentage radii
    /// (Backgrounds 3 §5.1) are resolved against `rect` by `CSSBorderRadius.used(in:)`.
    static func roundedPath(rect: CGRect, radius: CSSBorderRadius) -> CGPath {
        guard rect.width > 0, rect.height > 0 else { return CGPath(rect: rect, transform: nil) }
        return CSSBorderPainter.path(rect, CSSBorderPainter.Corners(radius.used(in: rect.size)))
    }

    /// Backgrounds 3 §7.1: the shadow shape of a box of `box` with radii
    /// `radius`, grown (spread > 0) or shrunk (< 0) by `spread` — WebKit's
    /// `RoundedRect::Radii::expand`: a round corner grows/shrinks by the spread
    /// on each axis (floored at 0), a square corner stays square.
    static func spreadPath(box: CGRect, radius: CSSBorderRadius, spread: CGFloat) -> CGPath {
        let c = CSSBorderPainter.Corners(radius.used(in: box.size))
        let r = box.insetBy(dx: -spread, dy: -spread)
        guard r.width > 0, r.height > 0 else { return CGMutablePath() }
        func g(_ s: CGSize) -> CGSize {
            guard s.width > 0, s.height > 0 else { return .zero }
            return CGSize(width: max(0, s.width + spread), height: max(0, s.height + spread))
        }
        return CSSBorderPainter.path(r, CSSBorderPainter.Corners(tl: g(c.tl), tr: g(c.tr), br: g(c.br), bl: g(c.bl)))
    }

    /// Grows/shrinks every corner radius by `spread` (used for shadow paths).
    static func expanded(_ radius: CSSBorderRadius, by spread: CGFloat) -> CSSBorderRadius {
        var r = radius
        r.topLeft = max(0, r.topLeft + spread)
        r.topRight = max(0, r.topRight + spread)
        r.bottomLeft = max(0, r.bottomLeft + spread)
        r.bottomRight = max(0, r.bottomRight + spread)
        return r
    }

    // MARK: clip-path

    static func path(for shape: CSSBasicShape, in rect: CGRect) -> CGPath {
        switch shape {
        case .inset(let top, let right, let bottom, let left, let r):
            let box = CGRect(
                x: rect.minX + left.resolve(rect.width),
                y: rect.minY + top.resolve(rect.height),
                width: max(0, rect.width - left.resolve(rect.width) - right.resolve(rect.width)),
                height: max(0, rect.height - top.resolve(rect.height) - bottom.resolve(rect.height))
            )
            var radius = CSSBorderRadius()
            radius.setAll(r)
            return roundedPath(rect: box, radius: radius)

        case .circle(let radius, let cx, let cy):
            let centre = CGPoint(x: rect.minX + cx.resolve(rect.width), y: rect.minY + cy.resolve(rect.height))
            // Percentages resolve against sqrt((w²+h²)/2) per CSS Shapes §3.2.
            let reference = (rect.width * rect.width + rect.height * rect.height).squareRoot() / CGFloat(2).squareRoot()
            let r: CGFloat
            if let radius {
                r = radius.isPercent ? radius.value / 100 * reference : radius.value
            } else {
                r = min(min(centre.x - rect.minX, rect.maxX - centre.x),
                        min(centre.y - rect.minY, rect.maxY - centre.y))
            }
            return CGPath(ellipseIn: CGRect(x: centre.x - r, y: centre.y - r, width: r * 2, height: r * 2), transform: nil)

        case .ellipse(let rx, let ry, let cx, let cy):
            let centre = CGPoint(x: rect.minX + cx.resolve(rect.width), y: rect.minY + cy.resolve(rect.height))
            let rxv = rx?.resolve(rect.width) ?? min(centre.x - rect.minX, rect.maxX - centre.x)
            let ryv = ry?.resolve(rect.height) ?? min(centre.y - rect.minY, rect.maxY - centre.y)
            return CGPath(ellipseIn: CGRect(x: centre.x - rxv, y: centre.y - ryv, width: rxv * 2, height: ryv * 2), transform: nil)

        case .polygon(let points):
            let path = CGMutablePath()
            for (i, p) in points.enumerated() {
                let pt = CGPoint(x: rect.minX + p.x.resolve(rect.width), y: rect.minY + p.y.resolve(rect.height))
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            path.closeSubpath()
            return path
        }
    }

    // MARK: Gradients

    /// CSS interpolates gradient stops in **premultiplied** alpha (Images 3 §3.4.3);
    /// `CAGradientLayer` interpolates straight (non-premultiplied) components. The
    /// visible difference is entirely in the RGB of a *fully transparent* stop:
    /// `linear-gradient(red, transparent)` must fade red→invisible-red, but CA fades
    /// red→black-at-0-alpha, which shows up as a grey/black smear through the middle.
    ///
    /// Since a fully transparent stop's RGB is unobservable on its own, copying the
    /// neighbouring stop's RGB into it reproduces premultiplied interpolation exactly
    /// for the common case (and is what WebKit's own `CAGradientLayer` path does).
    /// Every colour is also forced through sRGB so a `Color.clear`-shaped grey
    /// `CGColor` cannot land in the array and make Core Animation refuse the whole
    /// gradient.
    static func premultipliedStopColors(_ colors: [Color]) -> [UIColor] {
        var out = colors.map { UIColor($0) }
        guard out.count > 1 else { return out }

        func components(_ c: UIColor) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if c.getRed(&r, green: &g, blue: &b, alpha: &a) { return (r, g, b, a) }
            var w: CGFloat = 0
            if c.getWhite(&w, alpha: &a) { return (w, w, w, a) }
            return (0, 0, 0, 1)
        }

        var parts = out.map(components)
        for i in parts.indices where parts[i].3 <= 0.001 {
            // Nearest neighbour with a visible colour, preferring the previous stop.
            var donor: Int? = nil
            var d = 1
            while d < parts.count {
                if i - d >= 0, parts[i - d].3 > 0.001 { donor = i - d; break }
                if i + d < parts.count, parts[i + d].3 > 0.001 { donor = i + d; break }
                d += 1
            }
            if let donor {
                parts[i] = (parts[donor].0, parts[donor].1, parts[donor].2, 0)
            }
        }
        out = parts.map { UIColor(red: $0.0, green: $0.1, blue: $0.2, alpha: $0.3) }
        return out
    }

}

/// A 4x5 colour matrix in Filter Effects §8.5 form. Every CSS colour filter is
/// one of these, and a chain of them is their product — so the whole of
/// `grayscale/sepia/saturate/hue-rotate/invert/brightness/contrast` collapses
/// into a *single* `CAFilter`.
struct CSSColorMatrix {
    /// Row-major 4x5.
    var m: [Float]

    static let identity = CSSColorMatrix(m: [
        1, 0, 0, 0, 0,
        0, 1, 0, 0, 0,
        0, 0, 1, 0, 0,
        0, 0, 0, 1, 0
    ])

    var isIdentity: Bool {
        for (a, b) in zip(m, CSSColorMatrix.identity.m) where abs(a - b) > 0.0001 { return false }
        return true
    }

    /// `self` applied *after* `other` (i.e. `self × other` as affine transforms).
    func concatenating(_ other: CSSColorMatrix) -> CSSColorMatrix {
        var out = [Float](repeating: 0, count: 20)
        for row in 0..<4 {
            for col in 0..<4 {
                var sum: Float = 0
                for k in 0..<4 { sum += m[row * 5 + k] * other.m[k * 5 + col] }
                out[row * 5 + col] = sum
            }
            var off = m[row * 5 + 4]
            for k in 0..<4 { off += m[row * 5 + k] * other.m[k * 5 + 4] }
            out[row * 5 + 4] = off
        }
        return CSSColorMatrix(m: out)
    }

    /// `saturate(s)` — Filter Effects §8.5. `grayscale(k)` is `saturate(1 - k)`.
    static func saturate(_ s: Double) -> CSSColorMatrix {
        let v = Float(s)
        return CSSColorMatrix(m: [
            0.213 + 0.787 * v, 0.715 - 0.715 * v, 0.072 - 0.072 * v, 0, 0,
            0.213 - 0.213 * v, 0.715 + 0.285 * v, 0.072 - 0.072 * v, 0, 0,
            0.213 - 0.213 * v, 0.715 - 0.715 * v, 0.072 + 0.928 * v, 0, 0,
            0, 0, 0, 1, 0
        ])
    }

    /// `sepia(k)`, interpolated from the identity at `k = 0`.
    static func sepia(_ k: Double) -> CSSColorMatrix {
        let a = Float(1 - k)
        return CSSColorMatrix(m: [
            0.393 + 0.607 * a, 0.769 - 0.769 * a, 0.189 - 0.189 * a, 0, 0,
            0.349 - 0.349 * a, 0.686 + 0.314 * a, 0.168 - 0.168 * a, 0, 0,
            0.272 - 0.272 * a, 0.534 - 0.534 * a, 0.131 + 0.869 * a, 0, 0,
            0, 0, 0, 1, 0
        ])
    }

    /// `hue-rotate(θdeg)`.
    static func hueRotate(_ degrees: Double) -> CSSColorMatrix {
        let r = Float(degrees * Double.pi / 180)
        let c = cos(r), s = sin(r)
        return CSSColorMatrix(m: [
            0.213 + c * 0.787 - s * 0.213, 0.715 - c * 0.715 - s * 0.715, 0.072 - c * 0.072 + s * 0.928, 0, 0,
            0.213 - c * 0.213 + s * 0.143, 0.715 + c * 0.285 + s * 0.140, 0.072 - c * 0.072 - s * 0.283, 0, 0,
            0.213 - c * 0.213 - s * 0.787, 0.715 - c * 0.715 + s * 0.715, 0.072 + c * 0.928 + s * 0.072, 0, 0,
            0, 0, 0, 1, 0
        ])
    }

    /// `invert(k)`: `c' = k + (1 - 2k)·c`.
    static func invert(_ k: Double) -> CSSColorMatrix {
        let d = Float(1 - 2 * k), o = Float(k)
        return CSSColorMatrix(m: [
            d, 0, 0, 0, o,
            0, d, 0, 0, o,
            0, 0, d, 0, o,
            0, 0, 0, 1, 0
        ])
    }

    /// `brightness(b)`: a straight per-channel multiply — *not* the alpha wash
    /// over black/white the old sibling-overlay emulation performed.
    static func brightness(_ b: Double) -> CSSColorMatrix {
        let v = Float(b)
        return CSSColorMatrix(m: [
            v, 0, 0, 0, 0,
            0, v, 0, 0, 0,
            0, 0, v, 0, 0,
            0, 0, 0, 1, 0
        ])
    }

    /// `contrast(c)`: `c' = c·v + (0.5 - 0.5c)`.
    static func contrast(_ c: Double) -> CSSColorMatrix {
        let v = Float(c), o = Float(0.5 - 0.5 * c)
        return CSSColorMatrix(m: [
            v, 0, 0, 0, o,
            0, v, 0, 0, o,
            0, 0, v, 0, o,
            0, 0, 0, 1, 0
        ])
    }

    /// `opacity(a)` as a matrix: alpha × a (backdrop chains only; an element's
    /// own `opacity()` is multiplied into its view's alpha).
    static func opacity(_ a: Double) -> CSSColorMatrix {
        CSSColorMatrix(m: [
            1, 0, 0, 0, 0,
            0, 1, 0, 0, 0,
            0, 0, 1, 0, 0,
            0, 0, 0, Float(a), 0
        ])
    }

    /// True when some input colour in [0, 1] (any alpha) maps outside [0, 1] on an output channel, i.e. the next
    /// primitive would see an unclamped value. Per output row the extremes over the unit cube are `offset + Σ negative
    /// coefficients` and `offset + Σ positive coefficients`. `brightness`/`contrast`/`saturate` above 1, `sepia`,
    /// `hue-rotate` can; `grayscale`, `invert`, `opacity`, `brightness`/`contrast` ≤ 1 cannot.
    var canLeaveUnitRange: Bool {
        for row in 0..<4 {
            var lo = m[row * 5 + 4], hi = m[row * 5 + 4]
            for k in 0..<4 {
                let c = m[row * 5 + k]
                if c < 0 { lo += c } else { hi += c }
            }
            if lo < -0.0001 || hi > 1.0001 { return true }
        }
        return false
    }

    /// One colour function's matrix. `blur()` is not a colour matrix: nil.
    static func forFunction(_ fn: CSSFilterFunction) -> CSSColorMatrix? {
        switch fn {
        case .blur: return nil
        case .grayscale(let k): return saturate(1 - k)
        case .sepia(let k): return sepia(k)
        case .saturate(let v): return saturate(v)
        case .hueRotate(let d): return hueRotate(d)
        case .invert(let k): return invert(k)
        case .brightness(let v): return brightness(v)
        case .contrast(let v): return contrast(v)
        case .opacity(let a): return opacity(a)
        }
    }
}

// Gradient layers: also used by HydraDOM (border-image gradient sources). Moved back from the renderer 2026-12-22.
#if !os(watchOS) // Apple Watch target: UIView / Core Animation (unavailable on watchOS)
extension CSSPaint {
    /// Feeds a parsed CSS gradient into a `CAGradientLayer`, including stop
    /// positions and `radial-gradient` geometry.
    static func configure(_ layer: CAGradientLayer, with gradient: CSSLinearGradient, bounds: CGRect) {
        layer.colors = premultipliedStopColors(gradient.colors).map { $0.cgColor }
        if gradient.locations.count == gradient.colors.count {
            layer.locations = gradient.locations.map { NSNumber(value: Double($0)) }
        } else {
            layer.locations = nil
        }
        switch gradient.kind {
        case .linear:
            layer.type = .axial
            layer.startPoint = CGPoint(x: gradient.startPoint.x, y: gradient.startPoint.y)
            layer.endPoint = CGPoint(x: gradient.endPoint.x, y: gradient.endPoint.y)
        case .conic:
            // only `mask-image` reaches here (background layers paint conic gradients from the spec).
            layer.type = .conic
            layer.startPoint = CGPoint(x: 0.5, y: 0.5)
            layer.endPoint = CGPoint(x: 0.5, y: 0)
        case .radial(let circle):
            layer.type = .radial
            var start = CGPoint(x: gradient.startPoint.x, y: gradient.startPoint.y)
            var end = CGPoint(x: gradient.endPoint.x, y: gradient.endPoint.y)
            if circle, bounds.width > 0, bounds.height > 0 {
                // A CSS circle has one radius in *pixels*; CAGradientLayer's unit
                // space is anisotropic, so convert through the shorter edge.
                let rx = end.x - start.x
                let ry = end.y - start.y
                let rPixels = max(rx * bounds.width, ry * bounds.height)
                end = CGPoint(x: start.x + rPixels / bounds.width, y: start.y + rPixels / bounds.height)
            }
            start.x = start.x.isFinite ? start.x : 0.5
            start.y = start.y.isFinite ? start.y : 0.5
            layer.startPoint = start
            layer.endPoint = end
        }
    }

    // MARK: backdrop-filter

    /// Closest system material to a CSS `blur(Npx)` radius. UIKit exposes no
    /// public API for an arbitrary backdrop blur radius, so the radius selects
    /// the nearest stock material instead of being silently dropped.
    static func blurStyle(forRadius radius: CGFloat) -> UIBlurEffect.Style {
        switch radius {
        case ..<6: return .systemUltraThinMaterial
        case ..<14: return .systemThinMaterial
        case ..<28: return .systemMaterial
        case ..<48: return .systemThickMaterial
        default: return .systemChromeMaterial
        }
    }
}
#endif // !os(watchOS)
#endif
