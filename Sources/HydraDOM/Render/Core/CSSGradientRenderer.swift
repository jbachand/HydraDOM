#if canImport(UIKit)
import UIKit
import CoreGraphics

// MARK: - Gradient painting and background tiling
//
// A gradient is an image with no intrinsic size (Images 3 §3.1): its concrete
// size is the tile `CSSBackgroundTiling.tileSize` gives it — the positioning
// area unless `background-size` says otherwise — and it is then tiled exactly
// like a `url()` image. `CSSGradientRenderer` paints one tile of a
// `CSSGradientSpec` with CoreGraphics (a `CAGradientLayer` cannot express the
// gradient line of a non-axis angle, colour hints, repeating gradients or conic
// gradients) and caches it by (spec, size, scale):
//
//  * linear — the gradient line through the box centre, length
//    |W sin a| + |H cos a| (§3.1.1), corners by the "magic corner" angle;
//  * radial — the ending shape from the extent keyword or explicit radii and
//    the `at` position (§3.1.2), stops along the horizontal ray;
//  * conic — rasterised per pixel from `from <angle>` around `at` (§3.3);
//  * stops — §3.4.3 fix-up (first 0, last 100 %, clamp to the running max,
//    even spacing), colour hints (§3.4.2 `t^(ln .5 / ln H)`), repeating by the
//    first→last period (§3.2), interpolation in premultiplied sRGB (§3.4.2).

/// A resolved colour ramp: stop positions as fractions of the gradient length.
struct CSSGradientRamp {
    struct Stop { var pos: Double; var c: CSSGradientRGBA }
    var stops: [Stop] = []
    /// hints[i] is the hint between stops i and i+1.
    var hints: [Double?] = []
    var repeating = false

    init(spec: CSSGradientSpec, length: Double) {
        repeating = spec.repeating
        // Items with their positions resolved (nil = auto).
        var entries: [(isHint: Bool, c: CSSGradientRGBA, pos: Double?)] = spec.items.map {
            switch $0 {
            case .stop(let c, let p): return (false, c, p.map { $0.fraction(of: length) })
            case .hint(let p): return (true, CSSGradientRGBA(r: 0, g: 0, b: 0, a: 0), p.fraction(of: length))
            }
        }
        let stopIdx = entries.indices.filter { !entries[$0].isHint }
        guard let firstStop = stopIdx.first, let lastStop = stopIdx.last else { return }
        // §3.4.3 1: the first and last stops default to 0 % and 100 %.
        if entries[firstStop].pos == nil { entries[firstStop].pos = 0 }
        if entries[lastStop].pos == nil { entries[lastStop].pos = 1 }
        // 2: a position smaller than any before it is raised to that maximum.
        var runningMax = -Double.infinity
        for i in entries.indices {
            if let p = entries[i].pos {
                let v = max(p, runningMax)
                entries[i].pos = v
                runningMax = v
            }
        }
        // 3: runs of stops without positions are spaced evenly.
        var k = 0
        while k < stopIdx.count {
            if entries[stopIdx[k]].pos == nil {
                let prev = k - 1
                var next = k
                while next < stopIdx.count, entries[stopIdx[next]].pos == nil { next += 1 }
                let a = entries[stopIdx[prev]].pos ?? 0
                let b = entries[stopIdx[min(next, stopIdx.count - 1)]].pos ?? a
                let n = Double(next - prev)
                for m in k..<next {
                    entries[stopIdx[m]].pos = a + (b - a) * Double(m - prev) / n
                }
                k = next
            } else {
                k += 1
            }
        }
        var pendingHint: Double? = nil
        for e in entries {
            if e.isHint {
                pendingHint = e.pos
            } else {
                if !stops.isEmpty { hints.append(pendingHint) }
                pendingHint = nil
                stops.append(Stop(pos: e.pos ?? 0, c: e.c))
            }
        }
    }

    /// The colour at `t` (a fraction of the gradient length), non-premultiplied.
    func color(at tIn: Double) -> CSSGradientRGBA {
        guard let first = stops.first, let last = stops.last else { return CSSGradientRGBA(r: 0, g: 0, b: 0, a: 0) }
        var t = tIn
        if repeating {
            let period = last.pos - first.pos
            if period <= 1e-9 { return average() }
            t = first.pos + (t - first.pos).truncatingRemainder(dividingBy: period)
            if t < first.pos { t += period }
        }
        var j = 0
        while j < stops.count, stops[j].pos <= t { j += 1 }
        if j == 0 { return first.c }
        if j == stops.count { return last.c }
        let s0 = stops[j - 1], s1 = stops[j]
        let span = s1.pos - s0.pos
        var w = span > 0 ? (t - s0.pos) / span : 1
        if let h = hints[j - 1] {
            let H = span > 0 ? (h - s0.pos) / span : 0
            if H <= 0 { w = 1 } else if H >= 1 { w = 0 } else { w = pow(w, log(0.5) / log(H)) }
        }
        return Self.mix(s0.c, s1.c, w)
    }

    /// Premultiplied interpolation (Images 3 §3.4.2), returned unpremultiplied.
    static func mix(_ a: CSSGradientRGBA, _ b: CSSGradientRGBA, _ w: Double) -> CSSGradientRGBA {
        let alpha = a.a + (b.a - a.a) * w
        guard alpha > 1e-9 else { return CSSGradientRGBA(r: 0, g: 0, b: 0, a: 0) }
        func ch(_ x: Double, _ y: Double) -> Double { (x * a.a + (y * b.a - x * a.a) * w) / alpha }
        return CSSGradientRGBA(r: ch(a.r, b.r), g: ch(a.g, b.g), b: ch(a.b, b.b), a: alpha)
    }

    private func average() -> CSSGradientRGBA {
        guard let l = stops.last else { return CSSGradientRGBA(r: 0, g: 0, b: 0, a: 0) }
        return l.c
    }
}

enum CSSGradientRenderer {

    private final class Box: NSObject {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private static let cache: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>()
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()

    /// Largest bitmap a single tile may take (pixels); bigger tiles are drawn
    /// at a lower scale (gradients are smooth, the loss is invisible).
    private static let maxPixels: Double = 4_000_000

    /// One tile of `spec` at `size` points. The returned image is meant to be
    /// drawn *stretched* into the tile rect: an axis-aligned linear gradient is
    /// rendered as a one-pixel strip.
    static func image(spec: CSSGradientSpec, size: CGSize, scale: CGFloat) -> CGImage? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let key = "\(spec.cssText)|\(size.width)x\(size.height)@\(scale)" as NSString
        if let hit = cache.object(forKey: key) { return hit.image }
        guard let img = render(spec: spec, size: size, scale: scale) else { return nil }
        cache.setObject(Box(img), forKey: key, cost: img.bytesPerRow * img.height)
        return img
    }

    private static func render(spec: CSSGradientSpec, size: CGSize, scale inScale: CGFloat) -> CGImage? {
        var scale = inScale
        // Axis-aligned linear gradients vary along one axis only.
        var stripX = false, stripY = false
        if spec.kind == .linear, spec.cornerX == 0, spec.cornerY == 0 {
            let a = spec.angle.truncatingRemainder(dividingBy: 360)
            let n = a < 0 ? a + 360 : a
            if n == 0 || n == 180 { stripX = true }       // varies with y only
            if n == 90 || n == 270 { stripY = true }      // varies with x only
        }
        let px = Double((stripX ? 1 : size.width * scale) * (stripY ? 1 : size.height * scale))
        if px > maxPixels { scale *= CGFloat((maxPixels / px).squareRoot()) }
        let pw = stripX ? 1 : max(1, Int((size.width * scale).rounded(.up)))
        let ph = stripY ? 1 : max(1, Int((size.height * scale).rounded(.up)))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Map the tile (points, y down) onto the bitmap.
        let sx = CGFloat(pw) / size.width, sy = CGFloat(ph) / size.height
        ctx.translateBy(x: 0, y: CGFloat(ph))
        ctx.scaleBy(x: sx, y: -sy)
        let W = Double(size.width), H = Double(size.height)

        switch spec.kind {
        case .linear:
            let (dx, dy) = linearDirection(spec, W, H)
            let L = abs(W * dx) + abs(H * dy)
            let ramp = CSSGradientRamp(spec: spec, length: L)
            let c = CGPoint(x: W / 2, y: H / 2)
            let start = CGPoint(x: Double(c.x) - dx * L / 2, y: Double(c.y) - dy * L / 2)
            let end = CGPoint(x: Double(c.x) + dx * L / 2, y: Double(c.y) + dy * L / 2)
            drawShading(ctx, space: space, ramp: ramp, domainScale: 1) { fn in
                CGShading(axialSpace: space, start: start, end: end, function: fn, extendStart: true, extendEnd: true)
            }
        case .radial:
            let cx = Double(spec.center.resolveX(container: size.width, image: 0))
            let cy = Double(spec.center.resolveY(container: size.height, image: 0))
            var (rx, ry) = radialRadii(spec, W, H, cx, cy)
            rx = max(rx, 1e-3); ry = max(ry, 1e-3)
            let ramp = CSSGradientRamp(spec: spec, length: rx)
            // Draw a circle of radius rx in a space squashed by ry/rx.
            let k = ry / rx
            var rmax = 0.0
            for (x, y) in [(0.0, 0.0), (W, 0.0), (0.0, H), (W, H)] {
                rmax = max(rmax, hypot(x - cx, (y - cy) / k))
            }
            rmax = max(rmax, rx) + 1
            ctx.translateBy(x: CGFloat(cx), y: CGFloat(cy))
            ctx.scaleBy(x: 1, y: CGFloat(k))
            drawShading(ctx, space: space, ramp: ramp, domainScale: rmax / rx) { fn in
                CGShading(radialSpace: space, start: .zero, startRadius: 0, end: .zero, endRadius: CGFloat(rmax),
                          function: fn, extendStart: true, extendEnd: true)
            }
        case .conic:
            let ramp = CSSGradientRamp(spec: spec, length: 360)
            let cx = Double(spec.center.resolveX(container: size.width, image: 0))
            let cy = Double(spec.center.resolveY(container: size.height, image: 0))
            guard let data = ctx.data else { return nil }
            let row = ctx.bytesPerRow
            let buf = data.bindMemory(to: UInt8.self, capacity: row * ph)
            // Bitmap memory is top row first for a CGBitmapContext.
            for j in 0..<ph {
                let y = (Double(j) + 0.5) / Double(sy)
                for i in 0..<pw {
                    let x = (Double(i) + 0.5) / Double(sx)
                    var deg = atan2(x - cx, -(y - cy)) * 180 / .pi - spec.fromDegrees
                    deg = deg.truncatingRemainder(dividingBy: 360)
                    if deg < 0 { deg += 360 }
                    let c = ramp.color(at: deg / 360)
                    let o = j * row + i * 4
                    buf[o] = UInt8(max(0, min(255, (c.r * c.a * 255).rounded())))
                    buf[o + 1] = UInt8(max(0, min(255, (c.g * c.a * 255).rounded())))
                    buf[o + 2] = UInt8(max(0, min(255, (c.b * c.a * 255).rounded())))
                    buf[o + 3] = UInt8(max(0, min(255, (c.a * 255).rounded())))
                }
            }
        }
        return ctx.makeImage()
    }

    /// The unit direction (x right, y down) of a linear gradient in a W x H box.
    static func linearDirection(_ spec: CSSGradientSpec, _ W: Double, _ H: Double) -> (Double, Double) {
        if spec.cornerX != 0, spec.cornerY != 0 {
            // §3.1.1: the angle makes the 50 % line join the other two corners,
            // i.e. the direction is perpendicular to that diagonal.
            let dx = Double(spec.cornerX) * H, dy = Double(spec.cornerY) * W
            let n = hypot(dx, dy)
            return n > 0 ? (dx / n, dy / n) : (0, 1)
        }
        let a = spec.angle * .pi / 180
        return (sin(a), -cos(a))
    }

    /// The ending shape's radii (§3.1.2). For a circle rx == ry.
    static func radialRadii(_ spec: CSSGradientSpec, _ W: Double, _ H: Double,
                            _ cx: Double, _ cy: Double) -> (Double, Double) {
        if let rxLen = spec.radiusX {
            let rx = rxLen.fraction(of: W) * W
            if spec.circle { return (rx, rx) }
            let ry = (spec.radiusY ?? rxLen).fraction(of: H) * H
            return (rx, ry)
        }
        let closeX = min(abs(cx), abs(W - cx)), closeY = min(abs(cy), abs(H - cy))
        let farX = max(abs(cx), abs(W - cx)), farY = max(abs(cy), abs(H - cy))
        switch spec.extent ?? .farthestCorner {
        case .closestSide:
            if spec.circle { let r = min(closeX, closeY); return (r, r) }
            return (closeX, closeY)
        case .farthestSide:
            if spec.circle { let r = max(farX, farY); return (r, r) }
            return (farX, farY)
        case .closestCorner:
            if spec.circle { let r = hypot(closeX, closeY); return (r, r) }
            return (closeX * 2.0.squareRoot(), closeY * 2.0.squareRoot())
        case .farthestCorner:
            if spec.circle { let r = hypot(farX, farY); return (r, r) }
            return (farX * 2.0.squareRoot(), farY * 2.0.squareRoot())
        }
    }

    private final class RampInfo {
        let ramp: CSSGradientRamp
        let scale: Double
        init(_ ramp: CSSGradientRamp, _ scale: Double) { self.ramp = ramp; self.scale = scale }
    }

    /// Draws a shading whose function samples `ramp` at `t * domainScale`.
    private static func drawShading(_ ctx: CGContext, space: CGColorSpace, ramp: CSSGradientRamp,
                                    domainScale: Double, make: (CGFunction) -> CGShading?) {
        let info = RampInfo(ramp, domainScale)
        var callbacks = CGFunctionCallbacks(version: 0, evaluate: { infoPtr, input, output in
            guard let infoPtr else { return }
            let box = Unmanaged<RampInfo>.fromOpaque(infoPtr).takeUnretainedValue()
            let c = box.ramp.color(at: Double(input[0]) * box.scale)
            output[0] = CGFloat(c.r); output[1] = CGFloat(c.g)
            output[2] = CGFloat(c.b); output[3] = CGFloat(c.a)
        }, releaseInfo: nil)
        let domain: [CGFloat] = [0, 1]
        let range: [CGFloat] = [0, 1, 0, 1, 0, 1, 0, 1]
        withExtendedLifetime(info) {
            guard let fn = CGFunction(info: Unmanaged.passUnretained(info).toOpaque(), domainDimension: 1,
                                      domain: domain, rangeDimension: 4, range: range, callbacks: &callbacks),
                  let shading = make(fn) else { return }
            ctx.drawShading(shading)
        }
    }
}

// MARK: - Background tiling (Backgrounds 3 §2.4-§2.9)

enum CSSBackgroundTiling {

    /// §2.9 + Images 3 §4.3 (default sizing): the concrete tile size. `intrinsic`
    /// is nil for an image without intrinsic dimensions (a gradient).
    static func tileSize(_ size: CSSBackgroundSize, intrinsic: CGSize?, area: CGSize,
                         repeat rep: CSSBackgroundRepeat) -> CGSize {
        let ratio: CGFloat? = intrinsic.flatMap { $0.width > 0 && $0.height > 0 ? $0.width / $0.height : nil }
        var w: CGFloat, h: CGFloat
        var widthAuto = false, heightAuto = false
        func fromComponents(_ cw: CGFloat?, _ ch: CGFloat?) -> CGSize {
            switch (cw, ch) {
            case let (x?, y?): return CGSize(width: x, height: y)
            case let (x?, nil):
                heightAuto = true
                if let ratio { return CGSize(width: x, height: x / ratio) }
                return CGSize(width: x, height: intrinsic?.height ?? area.height)
            case let (nil, y?):
                widthAuto = true
                if let ratio { return CGSize(width: y * ratio, height: y) }
                return CGSize(width: intrinsic?.width ?? area.width, height: y)
            case (nil, nil):
                widthAuto = true; heightAuto = true
                return intrinsic ?? area
            }
        }
        switch size {
        case .cover, .contain:
            if let intrinsic, let ratio {
                let sw = area.width / intrinsic.width, sh = area.height / intrinsic.height
                let s = size == .cover ? max(sw, sh) : min(sw, sh)
                _ = ratio
                (w, h) = (intrinsic.width * s, intrinsic.height * s)
            } else {
                (w, h) = (area.width, area.height)
            }
        case .auto:
            let s = fromComponents(nil, nil); (w, h) = (s.width, s.height)
        case .length(let lw, let lh):
            let s = fromComponents(lw, lh); (w, h) = (s.width, s.height)
        case .lengthPercent(let cw, let ch):
            let s = fromComponents(cw.map { $0.resolve(area.width) }, ch.map { $0.resolve(area.height) })
            (w, h) = (s.width, s.height)
        }
        // `round` (§2.4): whole tiles; a lone round axis keeps the ratio when
        // the other size component is auto.
        let rx = rep.horizontal == .round, ry = rep.vertical == .round
        if rx, w > 0, area.width > 0 {
            let nw = area.width / max(1, (area.width / w).rounded())
            if !ry, heightAuto { h *= nw / w }
            w = nw
        }
        if ry, h > 0, area.height > 0 {
            let nh = area.height / max(1, (area.height / h).rounded())
            if !rx, widthAuto { w *= nh / h }
            h = nh
        }
        return CGSize(width: w, height: h)
    }

    /// Tile origins along one axis, covering `paint` (the clip box range).
    static func origins(style: CSSBackgroundRepeatStyle, areaStart: CGFloat, areaLength: CGFloat,
                        tile: CGFloat, offset: CGFloat, paintMin: CGFloat, paintMax: CGFloat) -> [CGFloat] {
        guard tile > 0.0001, tile.isFinite else { return [] }
        var start = areaStart + offset
        var step = tile
        switch style {
        case .noRepeat:
            return [start]
        case .space:
            let n = floor((areaLength + 0.0001) / tile)
            if n < 2 { return [start] }
            step = tile + (areaLength - n * tile) / (n - 1)
            start = areaStart
        case .repeat, .round:
            break
        }
        var first = start - ceil((start - paintMin) / step) * step
        if first > paintMin { first -= step }
        var out: [CGFloat] = []
        var x = first
        while x < paintMax, out.count < 4096 {
            if x + tile > paintMin { out.append(x) }
            x += step
        }
        return out
    }

    /// Draws `image` stretched into `rect` of a y-down context.
    static func draw(_ image: CGImage, in rect: CGRect, ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }

    /// CA / CoreGraphics blend-mode names for `background-blend-mode` (Compositing 1 §7; `plus-lighter`/`plus-darker`
    /// are not background modes). The table is `CSSBlendMode.backgroundBlendMode` (Style/CSSBlendMode.swift): the
    /// parser validates with it and Style must not depend on Renderer.
    static func blendMode(_ css: String) -> CGBlendMode? {
        CSSBlendMode.backgroundBlendMode(css)
    }
}
#endif
