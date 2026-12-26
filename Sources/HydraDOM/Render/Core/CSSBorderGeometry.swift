#if canImport(UIKit)
import UIKit
import SwiftUI
import QuartzCore

// MARK: - Borders (CSS Backgrounds 3 §4-§5, CSS 2.2 Appendix E)
//
// A box's border paints **after its background and before its in-flow
// content** (CSS 2.2 Appendix E, steps 2 and 4 onwards: "background colour,
// background image, border" of the element, then its descendants). Core
// Animation's `CALayer.borderWidth` is composited *above* every sublayer, i.e.
// above the view's own subviews, so a child that overlaps its parent's border
// (a negative margin, an inline box whose padding rises above the line, a
// generated box) was hidden under it. The per-side path used `CAShapeLayer`
// strokes added straight to the view's layer: below children added later, but
// a straight line per side that ignored `border-radius` (sliced inline
// fragments kept square outer corners where their background was rounded) and
// a UIKit re-insert of a subview could slide beneath it.
//
// `CSSBorderView` is a non-interactive subview that sits directly above the
// background layer views and below all content, and draws the border area
// (Backgrounds 3 §5.5) as filled shapes:
//   * the **outer** edge is the border box with the used radii (§5.5 overlap
//     reduction), the **inner** edge is the padding box whose radii shrink by
//     the adjacent border widths (§5.2: `max(0, r − w)` per axis, elliptical);
//   * sides that share one colour and style are one even-odd ring;
//   * otherwise each side is clipped to the trapezoid between its outer and
//     inner corners (the corner is split on the line joining them, §5.5);
//   * `double` is two rings of a third each;
//   * `dashed`/`dotted` on a square-cornered box are WebKit's pattern
//     (`GraphicsContextCG::drawLine`): a filled corner piece at each end of
//     the side, then w-thick squares / dashes centred between them
//     (`dashPieces`); with a radius they stroke the centre line as before;
//   * `inset`/`outset` are solid in WebKit's derived shade and
//     `groove`/`ridge` two half-width bands of them (`shade`,
//     `BorderPainter::calculateBorderStyleColor` + `Color::dark()/light()`).

/// One side's used border.
struct CSSBorderSide: Equatable {
    var width: CGFloat
    var color: UIColor
    var style: String

    var paints: Bool {
        width > 0.001 && !CSSBorder.styleSuppressesBorder(style) && color.cgColor.alpha > 0.001
    }

    static func == (a: CSSBorderSide, b: CSSBorderSide) -> Bool {
        a.width == b.width && a.style == b.style && a.color.isEqual(b.color)
    }
}

/// Everything a `CSSBorderView` needs: four sides (top, right, bottom, left)
/// and the specified corner radii.
struct CSSBorderSpec: Equatable {
    var top: CSSBorderSide
    var right: CSSBorderSide
    var bottom: CSSBorderSide
    var left: CSSBorderSide
    var radius: CSSBorderRadius

    var sides: [CSSBorderSide] { [top, right, bottom, left] }
    var paintsAnything: Bool { sides.contains { $0.paints } }

    /// The used border of `border` (`nil` when nothing paints).
    init?(border: CSSBorder, radius: CSSBorderRadius) {
        func side(_ w: CGFloat?, _ c: Color?, _ s: String?) -> CSSBorderSide {
            let st = (s ?? border.style).lowercased()
            return CSSBorderSide(width: CSSBorder.styleSuppressesBorder(st) ? 0 : (w ?? border.width),
                                 color: UIColor(c ?? border.color), style: st)
        }
        top = side(border.topWidth, border.topColor, border.topStyle)
        right = side(border.rightWidth, border.rightColor, border.rightStyle)
        bottom = side(border.bottomWidth, border.bottomColor, border.bottomStyle)
        left = side(border.leftWidth, border.leftColor, border.leftStyle)
        self.radius = radius
        guard paintsAnything else { return nil }
    }
}

enum CSSBorderPainter {

    /// Corner radii as (horizontal, vertical) pairs, top-left, top-right,
    /// bottom-right, bottom-left.
    struct Corners {
        var tl: CGSize, tr: CGSize, br: CGSize, bl: CGSize
        static let zero = Corners(tl: .zero, tr: .zero, br: .zero, bl: .zero)
        init(tl: CGSize, tr: CGSize, br: CGSize, bl: CGSize) {
            self.tl = tl; self.tr = tr; self.br = br; self.bl = bl
        }
        /// From `CSSBorderRadius.used(in:)` (top-left, top-right, bottom-right, bottom-left).
        init(_ used: [CGSize]) {
            self.init(tl: used[0], tr: used[1], br: used[2], bl: used[3])
        }
        var isZero: Bool { [tl, tr, br, bl].allSatisfy { $0.width <= 0.001 || $0.height <= 0.001 } }
    }

    /// Backgrounds 3 §5.1/§5.5: the used (elliptical) radii, overlap-scaled.
    static func usedOuterCorners(_ r: CSSBorderRadius, in rect: CGRect) -> Corners {
        Corners(r.used(in: rect.size))
    }

    /// §5.2: the inner (padding-edge) radius is the outer radius minus the
    /// adjacent border width, per axis, floored at 0.
    static func innerCorners(_ c: Corners, top: CGFloat, right: CGFloat, bottom: CGFloat, left: CGFloat) -> Corners {
        func sh(_ s: CGSize, _ dx: CGFloat, _ dy: CGFloat) -> CGSize {
            CGSize(width: max(0, s.width - dx), height: max(0, s.height - dy))
        }
        return Corners(tl: sh(c.tl, left, top), tr: sh(c.tr, right, top),
                       br: sh(c.br, right, bottom), bl: sh(c.bl, left, bottom))
    }

    /// A rectangle with elliptical corners (cubic approximation of a quarter
    /// ellipse; κ = 0.5523).
    static func path(_ rect: CGRect, _ c: Corners) -> CGPath {
        let p = CGMutablePath()
        guard rect.width > 0, rect.height > 0 else {
            return p
        }
        if c.isZero { p.addRect(rect); return p }
        let k: CGFloat = 0.5522847498
        let (x0, y0, x1, y1) = (rect.minX, rect.minY, rect.maxX, rect.maxY)
        func clamp(_ s: CGSize) -> CGSize {
            CGSize(width: min(s.width, rect.width), height: min(s.height, rect.height))
        }
        let tl = clamp(c.tl), tr = clamp(c.tr), br = clamp(c.br), bl = clamp(c.bl)
        p.move(to: CGPoint(x: x0 + tl.width, y: y0))
        p.addLine(to: CGPoint(x: x1 - tr.width, y: y0))
        if tr.width > 0, tr.height > 0 {
            p.addCurve(to: CGPoint(x: x1, y: y0 + tr.height),
                       control1: CGPoint(x: x1 - tr.width + tr.width * k, y: y0),
                       control2: CGPoint(x: x1, y: y0 + tr.height - tr.height * k))
        } else { p.addLine(to: CGPoint(x: x1, y: y0)) }
        p.addLine(to: CGPoint(x: x1, y: y1 - br.height))
        if br.width > 0, br.height > 0 {
            p.addCurve(to: CGPoint(x: x1 - br.width, y: y1),
                       control1: CGPoint(x: x1, y: y1 - br.height + br.height * k),
                       control2: CGPoint(x: x1 - br.width + br.width * k, y: y1))
        } else { p.addLine(to: CGPoint(x: x1, y: y1)) }
        p.addLine(to: CGPoint(x: x0 + bl.width, y: y1))
        if bl.width > 0, bl.height > 0 {
            p.addCurve(to: CGPoint(x: x0, y: y1 - bl.height),
                       control1: CGPoint(x: x0 + bl.width - bl.width * k, y: y1),
                       control2: CGPoint(x: x0, y: y1 - bl.height + bl.height * k))
        } else { p.addLine(to: CGPoint(x: x0, y: y1)) }
        p.addLine(to: CGPoint(x: x0, y: y0 + tl.height))
        if tl.width > 0, tl.height > 0 {
            p.addCurve(to: CGPoint(x: x0 + tl.width, y: y0),
                       control1: CGPoint(x: x0, y: y0 + tl.height - tl.height * k),
                       control2: CGPoint(x: x0 + tl.width - tl.width * k, y: y0))
        } else { p.addLine(to: CGPoint(x: x0, y: y0)) }
        p.closeSubpath()
        return p
    }

    /// The region between the outer edge and an edge inset by `t,r,b,l`.
    static func ring(outer: CGRect, corners: Corners, t: CGFloat, r: CGFloat, b: CGFloat, l: CGFloat,
                     innerT: CGFloat, innerR: CGFloat, innerB: CGFloat, innerL: CGFloat) -> CGPath {
        let p = CGMutablePath()
        let o = CGRect(x: outer.minX + l, y: outer.minY + t,
                       width: outer.width - l - r, height: outer.height - t - b)
        let i = CGRect(x: outer.minX + innerL, y: outer.minY + innerT,
                       width: outer.width - innerL - innerR, height: outer.height - innerT - innerB)
        p.addPath(path(o, innerCorners(corners, top: t, right: r, bottom: b, left: l)))
        if i.width > 0, i.height > 0 {
            p.addPath(path(i, innerCorners(corners, top: innerT, right: innerR, bottom: innerB, left: innerL)))
        }
        return p
    }

    /// The trapezoid of one side (0 top, 1 right, 2 bottom, 3 left): from the
    /// outer box corners to the inner (padding box) corners, extended outwards
    /// so antialiasing at the outer edge is not cut.
    static func sideClip(_ side: Int, outer o: CGRect, spec: CSSBorderSpec) -> CGPath {
        let i = CGRect(x: o.minX + spec.left.width, y: o.minY + spec.top.width,
                       width: max(0, o.width - spec.left.width - spec.right.width),
                       height: max(0, o.height - spec.top.width - spec.bottom.width))
        let e: CGFloat = 2
        let oTL = CGPoint(x: o.minX - e, y: o.minY - e), oTR = CGPoint(x: o.maxX + e, y: o.minY - e)
        let oBR = CGPoint(x: o.maxX + e, y: o.maxY + e), oBL = CGPoint(x: o.minX - e, y: o.maxY + e)
        let iTL = CGPoint(x: i.minX, y: i.minY), iTR = CGPoint(x: i.maxX, y: i.minY)
        let iBR = CGPoint(x: i.maxX, y: i.maxY), iBL = CGPoint(x: i.minX, y: i.maxY)
        let pts: [CGPoint]
        switch side {
        case 0: pts = [oTL, oTR, iTR, iTL]
        case 1: pts = [oTR, oBR, iBR, iTR]
        case 2: pts = [oBR, oBL, iBL, iBR]
        default: pts = [oBL, oTL, iTL, iBL]
        }
        let p = CGMutablePath()
        p.addLines(between: pts)
        p.closeSubpath()
        return p
    }

    static func isSolidLike(_ s: String) -> Bool {
        switch s {
        case "dashed", "dotted", "double": return false
        default: return true
        }
    }

    /// The solid / double area of the sides in `mask` (a bit set of side
    /// indices), all of one colour.
    static func areaPath(_ spec: CSSBorderSpec, outer: CGRect, corners: Corners, double: Bool) -> CGPath {
        let w = spec.sides.map(\.width)
        guard double else {
            return ring(outer: outer, corners: corners, t: 0, r: 0, b: 0, l: 0,
                        innerT: w[0], innerR: w[1], innerB: w[2], innerL: w[3])
        }
        // Two lines of a third each with a gap between (§4.2 `double`).
        let p = CGMutablePath()
        p.addPath(ring(outer: outer, corners: corners, t: 0, r: 0, b: 0, l: 0,
                       innerT: (w[0] / 3).rounded(), innerR: (w[1] / 3).rounded(),
                       innerB: (w[2] / 3).rounded(), innerL: (w[3] / 3).rounded()))
        p.addPath(ring(outer: outer, corners: corners,
                       t: w[0] - (w[0] / 3).rounded(), r: w[1] - (w[1] / 3).rounded(),
                       b: w[2] - (w[2] / 3).rounded(), l: w[3] - (w[3] / 3).rounded(),
                       innerT: w[0], innerR: w[1], innerB: w[2], innerL: w[3]))
        return p
    }

    // MARK: 3-D styles

    static func is3D(_ s: String) -> Bool {
        s == "inset" || s == "outset" || s == "groove" || s == "ridge"
    }

    /// WebKit's `Color::dark()` / `Color::light()` as applied by
    /// `BorderPainter::calculateBorderStyleColor`: a side is darkened when it
    /// is the top/left of an `inset` or the bottom/right of an `outset`, else
    /// lightened — and not at all when the colour is already within
    /// (32,32,32) of black / (235,235,235) of white. dark: c·max(0, v−.33)/v,
    /// light: c·min(1, v+.33)/v, v = max channel (#36c → (30,60,120) /
    /// (64,128,255)); dark(white) = #ababab, light(black) = #545454.
    static func shade(_ color: UIColor, darken: Bool) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return color }
        func i(_ v: CGFloat) -> Int { Int((min(1, max(0, v)) * 255).rounded()) }
        let (R, G, B) = (i(r), i(g), i(b))
        let scale: Float = nextafterf(256, 0)
        func make(_ m: Float) -> UIColor {
            func ch(_ v: CGFloat) -> CGFloat { CGFloat(min(255, Int(m * Float(min(1, max(0, v))) * scale))) / 255 }
            return UIColor(red: ch(r), green: ch(g), blue: ch(b), alpha: a)
        }
        let v = Float(max(r, g, b))
        if darken {
            guard R * R + G * G + B * B > 3 * 32 * 32 else { return color }
            if R == 255, G == 255, B == 255 { return UIColor(white: 171 / 255, alpha: a) }
            return make(max(0, (v - 0.33) / v))
        }
        let (dr, dg, db) = (255 - R, 255 - G, 255 - B)
        guard dr * dr + dg * dg + db * db > 3 * 20 * 20 else { return color }
        if v == 0 { return UIColor(white: 84 / 255, alpha: a) }
        return make(min(1, v + 0.33) / v)
    }

    /// Side 0 top, 1 right, 2 bottom, 3 left.
    static func shade(_ c: UIColor, side: Int, style: String) -> UIColor {
        shade(c, darken: (side == 0 || side == 3) == (style == "inset"))
    }

    // MARK: dashed / dotted

    /// The painted intervals along one side of length `length` and thickness
    /// `t`, as WebKit's `GraphicsContextCG::drawLine` paints them: a corner
    /// piece at each end (dotted: t; dashed: min(2t, max(t, L/3))), then a
    /// [p on, p off] pattern (dotted: p = t; dashed: min(3t, max(t, m/3)),
    /// m = the length between the corners) balanced between the corners — an
    /// even number of whole periods puts a dash in the middle, an odd one a
    /// gap, the remainder split equally at both ends. Nothing more when the
    /// corners leave ≤ p + 1. Measured on the iOS reference: dotted 6 on 36 →
    /// 0-6, 9-15, 21-27, 30-36 and on 28 → 0-6, 11-17, 22-28; dashed 6 on 36 →
    /// 0-12, 15-21, 24-36 and on 28 → 0-11, 17-28. Dots are squares.
    static func dashPieces(length L: CGFloat, thickness t: CGFloat, dotted: Bool) -> [ClosedRange<CGFloat>] {
        guard L > 0, t > 0 else { return [] }
        let c = dotted ? t : min(2 * t, max(t, L / 3))
        if 2 * c >= L { return [0...L] }
        var out: [ClosedRange<CGFloat>] = [0...c, (L - c)...L]
        let m = L - 2 * c
        let p = dotted ? t : min(3 * t, max(t, m / 3))
        guard m > p + 1 else { return out }
        let n = Int((m / p).rounded(.down))
        let rem = m - CGFloat(n) * p
        // Distance from the start of the middle to the first dash.
        var x: CGFloat
        if n % 2 == 1 {
            // off, on, …, off (n segments) with rem/2 painted next to each corner.
            if rem > 0.0001 { out[0] = 0...(c + rem / 2); out[1] = (L - c - rem / 2)...L }
            x = c + rem / 2 + p
        } else {
            // off, on, …, on centred: the leftover (p + rem) split between the ends.
            x = c + (p + rem) / 2
        }
        while x + 0.0001 < L - c {
            out.append(x...min(x + p, L - c))
            x += 2 * p
        }
        return out
    }

    /// The dash/dot rectangles of one side of the square box `o`.
    static func dashRects(_ side: Int, _ s: CSSBorderSide, outer o: CGRect) -> CGPath {
        let p = CGMutablePath()
        let t = s.width
        let horizontal = side == 0 || side == 2
        let L = horizontal ? o.width : o.height
        for piece in dashPieces(length: L, thickness: t, dotted: s.style == "dotted") {
            let a = piece.lowerBound, len = piece.upperBound - piece.lowerBound
            switch side {
            case 0: p.addRect(CGRect(x: o.minX + a, y: o.minY, width: len, height: t))
            case 2: p.addRect(CGRect(x: o.minX + a, y: o.maxY - t, width: len, height: t))
            case 1: p.addRect(CGRect(x: o.maxX - t, y: o.minY + a, width: t, height: len))
            default: p.addRect(CGRect(x: o.minX, y: o.minY + a, width: t, height: len))
            }
        }
        return p
    }

}

/// `border-image` (Backgrounds 3 §6) geometry and painting, shared by `CSSBorderImageView` and
/// HydraDOM's display-list builder (moved out of the view 2026-12-22).
enum CSSBorderImagePainter {
    /// §6.5: the outsets (top, left, bottom, right).
    static func outsets(_ spec: CSSBorderImage, borders b: UIEdgeInsets) -> UIEdgeInsets {
        func v(_ x: CSSBorderImage.Value, _ w: CGFloat) -> CGFloat {
            switch x {
            case .number(let n): return n * w
            case .length(let l): return l
            default: return 0
            }
        }
        return UIEdgeInsets(top: v(spec.outset[0], b.top), left: v(spec.outset[3], b.left),
                            bottom: v(spec.outset[2], b.bottom), right: v(spec.outset[1], b.right))
    }

    /// Paints the nine parts of `img` into `area` (UIKit, y-down context).
    static func draw(_ img: CGImage, pixelsPerCSS ppc: CGFloat, spec: CSSBorderImage,
                     borders b: UIEdgeInsets, in area: CGRect, context cg: CGContext) {
        let iw = CGFloat(img.width) / ppc, ih = CGFloat(img.height) / ppc
        guard iw > 0, ih > 0 else { return }
        // §6.3 slices (CSS px of the image), clamped to the image.
        func slice(_ v: CSSBorderImage.Value, _ size: CGFloat) -> CGFloat {
            switch v {
            case .number(let n): return min(size, n)
            case .percent(let p): return min(size, p / 100 * size)
            case .length(let l): return min(size, l)
            case .auto: return 0
            }
        }
        let st = slice(spec.slice[0], ih), sr = slice(spec.slice[1], iw)
        let sb = slice(spec.slice[2], ih), sl = slice(spec.slice[3], iw)
        // §6.4 widths.
        func width(_ v: CSSBorderImage.Value, border: CGFloat, axis: CGFloat, sliceSize: CGFloat) -> CGFloat {
            switch v {
            case .number(let n): return n * border
            case .length(let l): return l
            case .percent(let p): return p / 100 * axis
            case .auto: return sliceSize
            }
        }
        var wt = width(spec.width[0], border: b.top, axis: area.height, sliceSize: st)
        var wr = width(spec.width[1], border: b.right, axis: area.width, sliceSize: sr)
        var wb = width(spec.width[2], border: b.bottom, axis: area.height, sliceSize: sb)
        var wl = width(spec.width[3], border: b.left, axis: area.width, sliceSize: sl)
        var f: CGFloat = 1
        if wl + wr > 0 { f = min(f, area.width / (wl + wr)) }
        if wt + wb > 0 { f = min(f, area.height / (wt + wb)) }
        if f < 1 { wt *= f; wr *= f; wb *= f; wl *= f }

        // Source rects in image pixels.
        func src(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) -> CGImage? {
            guard x1 - x0 > 0.0001, y1 - y0 > 0.0001 else { return nil }
            let r = CGRect(x: x0 * ppc, y: y0 * ppc, width: (x1 - x0) * ppc, height: (y1 - y0) * ppc).integral
            return img.cropping(to: r)
        }
        let midW = iw - sl - sr, midH = ih - st - sb
        let (ax0, ay0, ax1, ay1) = (area.minX, area.minY, area.maxX, area.maxY)
        let (dx0, dx1) = (ax0 + wl, ax1 - wr)
        let (dy0, dy1) = (ay0 + wt, ay1 - wb)

        func put(_ piece: CGImage?, _ rect: CGRect) {
            guard let piece, rect.width > 0.0001, rect.height > 0.0001 else { return }
            UIImage(cgImage: piece).draw(in: rect)
        }
        // Tiles along one axis: returns (start offsets, tile length) for a
        // region of length `region` and a natural tile length `tile`.
        func tiles(_ mode: String, region: CGFloat, tile: CGFloat) -> [(CGFloat, CGFloat)] {
            guard region > 0.0001, tile > 0.0001 else { return [] }
            switch mode {
            case "repeat":
                // One tile centred on the region's centre, then outwards.
                var out: [(CGFloat, CGFloat)] = []
                var x = region / 2 - tile / 2
                while x > 0 { x -= tile }
                while x < region { out.append((x, tile)); x += tile }
                return out
            case "round":
                let n = max(1, (region / tile).rounded())
                let t = region / n
                return (0..<Int(n)).map { (CGFloat($0) * t, t) }
            case "space":
                let n = Int((region / tile).rounded(.down))
                guard n > 0 else { return [] }
                let gap = (region - CGFloat(n) * tile) / CGFloat(n + 1)
                return (0..<n).map { (gap + CGFloat($0) * (tile + gap), tile) }
            default:
                return [(0, region)]
            }
        }
        // An edge / middle piece tiled over `rect`: the natural tile size is
        // the slice scaled by `sx`/`sy` (the factor of the adjacent width).
        func tiled(_ piece: CGImage?, _ rect: CGRect, naturalW: CGFloat, naturalH: CGFloat) {
            guard let piece, rect.width > 0.0001, rect.height > 0.0001 else { return }
            let xs = tiles(spec.repeatX, region: rect.width, tile: naturalW)
            let ys = tiles(spec.repeatY, region: rect.height, tile: naturalH)
            cg.saveGState()
            cg.clip(to: rect)
            let ui = UIImage(cgImage: piece)
            for (y, h) in ys { for (x, w) in xs { ui.draw(in: CGRect(x: rect.minX + x, y: rect.minY + y, width: w, height: h)) } }
            cg.restoreGState()
        }
        // Corners.
        put(src(0, 0, sl, st), CGRect(x: ax0, y: ay0, width: wl, height: wt))
        put(src(iw - sr, 0, iw, st), CGRect(x: dx1, y: ay0, width: wr, height: wt))
        put(src(iw - sr, ih - sb, iw, ih), CGRect(x: dx1, y: dy1, width: wr, height: wb))
        put(src(0, ih - sb, sl, ih), CGRect(x: ax0, y: dy1, width: wl, height: wb))
        // Edges (§6.6: scaled to the width of their region, then tiled).
        if midW > 0 {
            let ft = st > 0 ? wt / st : 1, fb = sb > 0 ? wb / sb : 1
            // Top/bottom: tiled along x; each tile spans the region's height.
            func edgeX(_ piece: CGImage?, _ rect: CGRect, _ fac: CGFloat) {
                guard let piece, rect.width > 0.0001, rect.height > 0.0001 else { return }
                cg.saveGState(); cg.clip(to: rect)
                let ui = UIImage(cgImage: piece)
                for (x, w) in tiles(spec.repeatX, region: rect.width, tile: midW * fac) {
                    ui.draw(in: CGRect(x: rect.minX + x, y: rect.minY, width: w, height: rect.height))
                }
                cg.restoreGState()
            }
            edgeX(src(sl, 0, iw - sr, st), CGRect(x: dx0, y: ay0, width: dx1 - dx0, height: wt), ft)
            edgeX(src(sl, ih - sb, iw - sr, ih), CGRect(x: dx0, y: dy1, width: dx1 - dx0, height: wb), fb)
        }
        if midH > 0 {
            let fl = sl > 0 ? wl / sl : 1, fr = sr > 0 ? wr / sr : 1
            func edgeY(_ piece: CGImage?, _ rect: CGRect, _ fac: CGFloat) {
                guard let piece, rect.width > 0.0001, rect.height > 0.0001 else { return }
                cg.saveGState(); cg.clip(to: rect)
                let ui = UIImage(cgImage: piece)
                for (y, h) in tiles(spec.repeatY, region: rect.height, tile: midH * fac) {
                    ui.draw(in: CGRect(x: rect.minX, y: rect.minY + y, width: rect.width, height: h))
                }
                cg.restoreGState()
            }
            edgeY(src(0, st, sl, ih - sb), CGRect(x: ax0, y: dy0, width: wl, height: dy1 - dy0), fl)
            edgeY(src(iw - sr, st, iw, ih - sb), CGRect(x: dx1, y: dy0, width: wr, height: dy1 - dy0), fr)
        }
        // Middle (`fill`): scaled like the top edge horizontally and the left
        // edge vertically.
        if spec.fill, midW > 0, midH > 0 {
            let fx = st > 0 ? wt / st : 1, fy = sl > 0 ? wl / sl : 1
            tiled(src(sl, st, iw - sr, ih - sb), CGRect(x: dx0, y: dy0, width: dx1 - dx0, height: dy1 - dy0),
                  naturalW: midW * fx, naturalH: midH * fy)
        }
    }
}
#endif
