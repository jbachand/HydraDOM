#if canImport(UIKit)
import UIKit
import CoreGraphics
import CoreText
#if canImport(CoreImage)
import CoreImage
#endif
import SwiftUI

// MARK: - HydraDOM v2 CoreGraphics painter (phase 1, 2026-09-30)
//
// Draws a `HydraDisplayList` into a CGContext — the proof that the list is
// complete (it reads nothing but the list and its `HydraResources`) and the
// future Apple Watch backend. Geometry rules that live in the renderer as pure
// functions are reused (`CSSBorderPainter.path/ring/sideClip/dashPieces/shade`,
// `CSSPaint.spreadPath`); everything else is drawn from the list's data.
//
// Thread-safe: a painter only reads an immutable list + resources, so tiles are
// rasterised on a background queue (`HydraRenderView`).
//
// Coordinate set-up: `image(rect:scale:pass:)` makes a bitmap of `rect` (document
// points; viewport points for the fixed pass) at `scale` px/pt whose user space
// is document coordinates, y down.

nonisolated final class HydraCGPainter {
    enum Pass {
        /// Everything except `fixed` layers (they live in the viewport overlay).
        case document
        /// Only the `fixed` layers, in viewport coordinates.
        case fixedOverlay
        /// Everything (fixed layers at their viewport position, i.e. scroll 0).
        case all
    }

    /// `HYDRADOM_MASK_LOOP_LEGACY=1`: the mask's alpha is copied with the indexed loop (before 2026-12-24; same bytes).
    static let maskLoopLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_MASK_LOOP_LEGACY"] == "1"
        if on { print("[HydraCG] mask alpha copied with the indexed loop (HYDRADOM_MASK_LOOP_LEGACY=1)") }
        return on
    }()

    let list: HydraDisplayList
    let resources: HydraResources
    /// Apple Watch (watch rendering fix): layers stuck to the **viewport** (`HydraLayer.sticky` with no `scrollerID`)
    /// for a host whose tiles never move. nil (the phone, the default) = as laid out (stuck for scroll 0). Set to the
    /// scroll offset: the `.document` / `.all` passes paint them at their normal-flow position (unstuck), and the
    /// `.fixedOverlay` pass paints, in viewport coordinates, those that are stuck at that offset.
    var viewportStickyScroll: CGPoint? = nil
    /// Apple Watch (2026-10-07): inner scrollers' scroll positions by node id (the list is built at
    /// offset 0; the phone's hosts scroll them in `HydraBackend.scroll(scroller:to:)`). Empty = as listed.
    var scrollerOffsets: [String: CGPoint] = [:]
    private var fontCache: [String: CTFont] = [:]
    private var gradientTileCache: [Int: CGImage] = [:]

    init(list: HydraDisplayList, resources: HydraResources) {
        self.list = list
        self.resources = resources
    }

    // MARK: Entry points

    /// A bitmap of `rect` at `scale`. `fillCanvas`: paint the canvas colour first.
    func image(rect: CGRect, scale: CGFloat, pass: Pass, fillCanvas: Bool) -> CGImage? {
        let pw = max(1, Int((rect.width * scale).rounded(.up)))
        let ph = max(1, Int((rect.height * scale).rounded(.up)))
        guard pw * ph <= 64_000_000,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(ph))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        if fillCanvas {
            ctx.setFillColor(cg(list.canvasColor))
            ctx.fill(rect)
        }
        paint(in: ctx, rect: rect, scale: scale, pass: pass)
        return ctx.makeImage()
    }

    /// Paints the commands that can reach `rect` into `ctx` (user space = document points).
    func paint(in ctx: CGContext, rect: CGRect, scale: CGFloat, pass: Pass) {
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        // Glyph origins on whole device pixels, as a UIKit backing store draws
        // `InlineTextRunView`'s CTLines (measured: the UIKit capture's stems sit
        // 0 / ¼ / ½ / ¾ px left of quarter-pixel-positioned ones).
        ctx.setAllowsFontSubpixelPositioning(false)
        ctx.setShouldSubpixelPositionFonts(false)
        ctx.interpolationQuality = .medium
        var state = State(scale: scale, pass: pass, visible: rect)
        let cmds = list.commands
        var i = 0
        while i < cmds.count {
            let c = cmds[i]
            i += 1
            // Skipping a whole layer subtree (fixed layers in the document pass,
            // everything outside fixed layers in the fixed pass).
            if state.skipDepth > 0 {
                switch c {
                case .beginLayer, .beginScroller: state.skipDepth += 1
                case .endLayer, .endScroller: state.skipDepth -= 1
                default: break
                }
                continue
            }
            switch c {
            case .beginLayer(let layer): beginLayer(layer, ctx: ctx, state: &state)
            case .endLayer: endFrame(ctx: ctx, state: &state)
            case .beginScroller(let s):
                if state.pass == .fixedOverlay && state.fixedDepth == 0 {
                    state.frames.append(Frame(kind: .ignored)); continue
                }
                let c = state.contexts.last ?? ctx
                c.saveGState()
                applyClip(.roundedRect(s.frame), ctx: c, snap: state.transformDepth == 0)
                let o = scrollerOffsets[s.nodeID] ?? s.offset.cg
                c.translateBy(x: -o.x, y: -o.y)
                state.frames.append(Frame(kind: .scroller))
            case .endScroller: endFrame(ctx: ctx, state: &state)
            default:
                if state.pass == .fixedOverlay && state.fixedDepth == 0 { continue }
                draw(c, ctx: ctx, state: &state)
            }
        }
        while !state.frames.isEmpty { endFrame(ctx: ctx, state: &state) }
    }

    // MARK: State

    private struct Frame {
        enum Kind { case ignored, plain, transparency, offscreen, scroller }
        var kind: Kind
        var layer: HydraLayer? = nil
        var parent: CGContext? = nil
        var offscreen: CGContext? = nil
        var fixedEntry = false
        /// A viewport-sticky layer moved by `viewportStickyScroll` (counts as a transform).
        var stickyShift = false
        /// `State.stickyOffset` before this frame changed it (nil = unchanged).
        var savedStickyOffset: CGSize? = nil
    }

    private struct State {
        let scale: CGFloat
        let pass: Pass
        let visible: CGRect
        var frames: [Frame] = []
        var skipDepth = 0
        /// Open `fixed` layers (fixed pass: > 0 = painting).
        var fixedDepth = 0
        /// Open layers with a transform (culling is off inside them).
        var transformDepth = 0
        /// Offscreen contexts being drawn into (the innermost is `ctx` for draws).
        var contexts: [CGContext] = []
        /// The sum of the viewport-sticky shifts applied by the open layers: a `fixed` layer inside a sticky one is in
        /// viewport coordinates and takes them back (a retail site's bottom bar sits in its sticky header and rode up
        /// with it).
        var stickyOffset: CGSize = .zero
    }

    // MARK: Layers

    /// `HYDRADOM_CG_GLYPH_NEAREST_LEGACY=1`: glyph origins under a 34 px glyph go to the nearest ¼ / ½ device px (ties
    /// down) and baselines stay where layout put them (before 2026-12-24). Default: floored to ½ px with whole-pixel
    /// baselines, which matched Mobile Safari exactly on the text fixture (nearest was 0.25-0.54 px off).
    static let glyphNearestLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_CG_GLYPH_NEAREST_LEGACY"] == "1"
        HydraConsole.banner(on, on ? "[HydraCG] glyph origins: nearest 1/4 / 1/2 px (HYDRADOM_CG_GLYPH_NEAREST_LEGACY=1)"
                 : "[HydraCG] glyph origins floored to 1/2 px, whole-pixel baselines (WebKit)")
        return on
    }()

    static let backdropLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_CG_BACKDROP_LEGACY"] == "1"
        if on { print("[HydraCG] backdrop-filter region from convertToDeviceSpace (HYDRADOM_CG_BACKDROP_LEGACY=1)") }
        return on
    }()

    static let zeroOpacityLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_CG_ZERO_OPACITY_LEGACY"] == "1"
        if on { print("[HydraCG] opacity-0 layers are painted (HYDRADOM_CG_ZERO_OPACITY_LEGACY=1)") }
        return on
    }()

    private func beginLayer(_ layer: HydraLayer, ctx outer: CGContext, state: inout State) {
        let isFixed = layer.fixed == true
        switch state.pass {
        case .document:
            if isFixed { state.skipDepth = 1; return }
        case .fixedOverlay:
            let viewportSticky = viewportStickyScroll != nil && layer.sticky != nil && layer.sticky?.scrollerID == nil
            if !isFixed && state.fixedDepth == 0 && !viewportSticky {
                // Ancestors of fixed layers are not applied (the overlay lifts
                // fixed boxes out of them, like the UIKit renderer's).
                state.frames.append(Frame(kind: .ignored))
                return
            }
        case .all: break
        }
        // An `opacity: 0` layer paints nothing, its backdrop-filter included: a product site's hidden full-viewport
        // menu curtain (fixed, `backdrop-filter: blur(20px)`, opacity 0) re-blurred the whole fixed overlay on every
        // new list, which kept the raster queue busy for seconds, so the tiles never caught up (Metal vs CG picture
        // check). `HYDRADOM_CG_ZERO_OPACITY_LEGACY=1` = paint it (old).
        if layer.opacity <= 0, !Self.zeroOpacityLegacy { state.skipDepth = 1; return }
        // `viewportStickyScroll` (watch): the shift of a viewport-sticky layer, or skip it.
        var stickyShift: CGSize?
        if let scroll = viewportStickyScroll, !isFixed, let sticky = layer.sticky, sticky.scrollerID == nil {
            let unstick = CGSize(width: -CGFloat(sticky.layoutOffset.w), height: -CGFloat(sticky.layoutOffset.h))
            if state.pass == .fixedOverlay && state.fixedDepth == 0 {
                let o = sticky.offset(scroll: scroll)
                if o == .zero { state.frames.append(Frame(kind: .ignored)); return }   // not stuck: the tiles paint it
                stickyShift = CGSize(width: o.width + unstick.width - scroll.x, height: o.height + unstick.height - scroll.y)
            } else if state.pass != .fixedOverlay {
                stickyShift = unstick
            }
        }
        let ctx = state.contexts.last ?? outer
        var frame = Frame(kind: .plain, layer: layer)
        if isFixed { state.fixedDepth += 1; frame.fixedEntry = true }
        // A stuck viewport-sticky layer paints like a fixed one in the overlay pass.
        if stickyShift != nil, state.pass == .fixedOverlay { state.fixedDepth += 1; frame.fixedEntry = true }
        let blended = layer.blend.map { $0 != .normal } ?? false
        let needsGroup = layer.opacity < 1
        // Blend modes composite an offscreen copy (a CG transparency layer with a
        // blend mode left parts of the group unblended on iOS: RendererPaintTest p18).
        let needsOffscreen = !(layer.filters ?? []).isEmpty || layer.mask != nil || blended
        // Backdrop filter: the filtered backdrop under `bounds`, before the content.
        if let backdrop = layer.backdropFilters, !backdrop.isEmpty, let bounds = layer.bounds {
            drawBackdrop(backdrop, bounds: bounds, ctx: ctx, state: state)
        }
        ctx.saveGState()
        if isFixed, state.stickyOffset != .zero {
            ctx.translateBy(x: -state.stickyOffset.width, y: -state.stickyOffset.height)
            frame.savedStickyOffset = state.stickyOffset
            state.stickyOffset = .zero
        }
        if let shift = stickyShift {
            ctx.translateBy(x: shift.width, y: shift.height)
            state.transformDepth += 1   // no culling / snapping against the unshifted bounds
            frame.stickyShift = true
            frame.savedStickyOffset = state.stickyOffset
            state.stickyOffset = CGSize(width: state.stickyOffset.width + shift.width,
                                        height: state.stickyOffset.height + shift.height)
        }
        if let t = layer.transform, !t.isIdentity {
            ctx.concatenate(t.affine)
            state.transformDepth += 1
        }
        if let clip = layer.clip { applyClip(clip, ctx: ctx, snap: state.transformDepth == 0) }
        if needsOffscreen, let off = makeOffscreen(like: ctx, state: state) {
            frame.kind = .offscreen
            frame.parent = ctx
            frame.offscreen = off
            state.contexts.append(off)
        } else if needsGroup {
            ctx.setAlpha(CGFloat(layer.opacity))
            if let b = layer.blend, let m = cgBlend(b) { ctx.setBlendMode(m) }
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            frame.kind = .transparency
        }
        state.frames.append(frame)
    }

    private func endFrame(ctx outer: CGContext, state: inout State) {
        guard let frame = state.frames.popLast() else { return }
        switch frame.kind {
        case .ignored:
            return
        case .scroller:
            (state.contexts.last ?? outer).restoreGState()
            return
        case .plain:
            (state.contexts.last ?? outer).restoreGState()
        case .transparency:
            let ctx = state.contexts.last ?? outer
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        case .offscreen:
            _ = state.contexts.popLast()
            let parent = state.contexts.last ?? outer
            if let off = frame.offscreen, let layer = frame.layer {
                compositeOffscreen(off, layer: layer, into: parent, state: state)
            }
            parent.restoreGState()
        }
        if let t = frame.layer?.transform, !t.isIdentity { state.transformDepth -= 1 }
        if frame.stickyShift { state.transformDepth -= 1 }
        if let saved = frame.savedStickyOffset { state.stickyOffset = saved }
        if frame.fixedEntry { state.fixedDepth -= 1 }
    }

    private func applyClip(_ clip: HydraClip, ctx: CGContext, snap: Bool) {
        switch clip {
        case .rect(let r):
            // Clip edges on device pixels (WebKit snaps clip rects; CA clips on whole pixels).
            ctx.clip(to: snap ? snapped(r.cg, ctx: ctx) : r.cg)
        case .roundedRect(let rr):
            var s = rr
            if snap { s.rect = HydraRect(snapped(rr.rect.cg, ctx: ctx)) }
            ctx.addPath(roundedPath(s))
            ctx.clip()
        case .path(let p, let evenOdd):
            ctx.addPath(p.cgPath)
            ctx.clip(using: evenOdd ? .evenOdd : .winding)
        case .glyphs(let runs):
            let path = CGMutablePath()
            for run in runs { addGlyphOutlines(run, to: path) }
            if path.isEmpty {
                ctx.clip(to: CGRect.zero)
            } else {
                ctx.addPath(path)
                ctx.clip()
            }
        }
    }

    /// A device-pixel offscreen with the same user space as `ctx`, covering the
    /// current clip.
    private func makeOffscreen(like ctx: CGContext, state: State) -> CGContext? {
        let w = ctx.width, h = ctx.height
        guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let off = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Same CTM (the base CTM of a bitmap context is the identity).
        off.concatenate(ctx.ctm)
        return off
    }

    private func compositeOffscreen(_ off: CGContext, layer: HydraLayer, into parent: CGContext, state: State) {
        guard var image = off.makeImage() else { return }
        var dropShadow: (HydraPoint, Float, HydraColor)?
        var extraAlpha: CGFloat = 1
        #if canImport(CoreImage)   // watchOS: no CoreImage, filters skipped (Apple Watch target)
        if let filters = layer.filters, !filters.isEmpty {
            let r = applyFilters(filters, to: CIImage(cgImage: image), scale: state.scale, region: nil)
            extraAlpha = r.alpha
            dropShadow = r.dropShadow
            if let out = Self.ciContext.createCGImage(r.image, from: CIImage(cgImage: image).extent) { image = out }
        }
        #endif
        parent.saveGState()
        // Draw the device-space bitmap 1:1 in device space.
        parent.concatenate(parent.ctm.inverted())
        let full = CGRect(x: 0, y: 0, width: parent.width, height: parent.height)
        if let mask = layer.mask, let m = maskImage(mask, like: off, state: state) {
            parent.clip(to: full, mask: m)
        }
        parent.setAlpha(CGFloat(layer.opacity) * extraAlpha)
        if let b = layer.blend, let m = cgBlend(b) { parent.setBlendMode(m) }
        if let (o, b, c) = dropShadow {
            // Identity CTM here: device space, y up. drop-shadow's blur is σ (CG blur ≈ 2σ).
            parent.setShadow(offset: CGSize(width: CGFloat(o.x) * state.scale, height: -CGFloat(o.y) * state.scale),
                             blur: CGFloat(b) * 2 * state.scale, color: cg(c))
        }
        parent.draw(image, in: full)
        parent.restoreGState()
    }

    /// The mask's alpha as a device-pixel DeviceGray image (value = coverage) for `clip(to:mask:)`.
    private func maskImage(_ mask: HydraMask, like ctx: CGContext, state: State) -> CGImage? {
        let w = ctx.width, h = ctx.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let m = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        m.concatenate(ctx.ctm)
        switch mask.source {
        case .gradient(let g): drawGradient(HydraGradientDraw(gradient: g, tiling: mask.tiling), ctx: m, state: state)
        case .image(let id):
            if let img = resources.images[id] { drawImageFlipped(img, in: mask.tiling.tile.cg, ctx: m) }
        }
        guard let data = m.data else { return nil }
        let src = data.bindMemory(to: UInt8.self, capacity: m.bytesPerRow * h)
        var gray = [UInt8](repeating: 0, count: w * h)
        if Self.maskLoopLegacy {
            for y in 0..<h {
                let row = y * m.bytesPerRow
                for x in 0..<w { gray[y * w + x] = src[row + x * 4 + 3] }
            }
        } else {
            // The same bytes through raw pointers (the indexed loop's bounds checks and uniqueness checks were the
            // hottest line of a tile raster: ~1 s of a reference site's tile time in a 14 s sample).
            let bpr = m.bytesPerRow
            gray.withUnsafeMutableBufferPointer { out in
                guard let dst0 = out.baseAddress else { return }
                for y in 0..<h {
                    var s = src + y * bpr + 3
                    var d = dst0 + y * w
                    for _ in 0..<w { d.pointee = s.pointee; d += 1; s += 4 }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(gray) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    #if canImport(CoreImage)
    private static let ciContext = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
                                                       .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any])

    /// A CSS filter chain (Filter Effects 1 §13) on `image` (device pixels): colour
    /// functions as their Filter Effects matrices (`CSSColorMatrix`, sRGB, clamped
    /// after each), `blur` as a Gaussian of σ × scale (edges duplicated inside
    /// `region`). `opacity()` and `drop-shadow()` come back for the composite.
    private func applyFilters(_ filters: [HydraFilter], to input: CIImage, scale: CGFloat,
                              region: CGRect?) -> (image: CIImage, alpha: CGFloat, dropShadow: (HydraPoint, Float, HydraColor)?) {
        var ci = input
        var alpha: CGFloat = 1
        var drop: (HydraPoint, Float, HydraColor)?
        let extent = region ?? input.extent
        for f in filters {
            let fn: CSSFilterFunction?
            switch f {
            case .blur(let s):
                ci = ci.cropped(to: extent).clampedToExtent()
                    .applyingGaussianBlur(sigma: Double(CGFloat(s) * scale)).cropped(to: extent)
                continue
            case .opacity(let v): alpha *= CGFloat(v); continue
            case .dropShadow(let o, let b, let c): drop = (o, b, c); continue
            case .brightness(let v): fn = .brightness(Double(v))
            case .contrast(let v): fn = .contrast(Double(v))
            case .grayscale(let v): fn = .grayscale(Double(v))
            case .saturate(let v): fn = .saturate(Double(v))
            case .sepia(let v): fn = .sepia(Double(v))
            case .invert(let v): fn = .invert(Double(v))
            case .hueRotate(let v): fn = .hueRotate(Double(v))
            }
            guard let fn, let m = CSSColorMatrix.forFunction(fn)?.m, m.count == 20 else { continue }
            func v(_ i: Int) -> CIVector { CIVector(x: CGFloat(m[i]), y: CGFloat(m[i + 1]), z: CGFloat(m[i + 2]), w: CGFloat(m[i + 3])) }
            ci = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": v(0), "inputGVector": v(5), "inputBVector": v(10), "inputAVector": v(15),
                "inputBiasVector": CIVector(x: CGFloat(m[4]), y: CGFloat(m[9]), z: CGFloat(m[14]), w: CGFloat(m[19]))])
                .applyingFilter("CIColorClamp")
        }
        return (ci, alpha, drop)
    }

    /// `backdrop-filter`: what is painted under `bounds` (only that region — the
    /// backdrop's edges are duplicated, never blurred in from outside), filtered,
    /// drawn back clipped to `bounds`.
    private func drawBackdrop(_ filters: [HydraFilter], bounds: HydraRoundedRect, ctx: CGContext, state: State) {
        guard let snapshot = ctx.makeImage() else { return }
        // The region in the bitmap's own space (y up, as CIImage and the inverted-CTM draw below use): the CTM,
        // not `convertToDeviceSpace`, which answers y-down for a bitmap context — the backdrop was read and drawn
        // mirrored about the tile's middle and then clipped away (CSSLayoutTest #139 missing, RendererPaintTest
        // p15 with a 2 px strip of p14 blurred in; 2026-12-24, Metal vs CG picture check).
        // `HYDRADOM_CG_BACKDROP_LEGACY=1` = the mirrored region (old).
        let d = Self.backdropLegacy ? ctx.convertToDeviceSpace(snapped(bounds.rect.cg, ctx: ctx))
                                    : snapped(bounds.rect.cg, ctx: ctx).applying(ctx.ctm)
        let device = CGRect(x: d.minX.rounded(), y: d.minY.rounded(), width: (d.maxX - d.minX).rounded(),
                            height: (d.maxY - d.minY).rounded())
            .intersection(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        guard !device.isNull, device.width > 0, device.height > 0 else { return }
        let r = applyFilters(filters, to: CIImage(cgImage: snapshot), scale: state.scale, region: device)
        guard let out = Self.ciContext.createCGImage(r.image.cropped(to: device), from: device) else { return }
        ctx.saveGState()
        ctx.addPath(roundedPath(bounds))
        ctx.clip()
        ctx.concatenate(ctx.ctm.inverted())
        ctx.setAlpha(r.alpha)
        ctx.draw(out, in: device)
        ctx.restoreGState()
    }
    #else   // watchOS has no CoreImage: CSS filters / backdrop-filter are not applied (Apple Watch target)
    private func drawBackdrop(_ filters: [HydraFilter], bounds: HydraRoundedRect, ctx: CGContext, state: State) {}
    #endif

    // MARK: Draw commands

    private func draw(_ c: HydraCommand, ctx outer: CGContext, state: inout State) {
        let ctx = state.contexts.last ?? outer
        // Cheap culling outside transformed layers.
        if state.transformDepth == 0, state.pass != .fixedOverlay, let b = bounds(of: c),
           !b.intersects(state.visible) { return }
        switch c {
        case .fillRect(let r, let color, let radii):
            ctx.setFillColor(cg(color))
            if let radii, !radii.isZero {
                ctx.addPath(roundedPath(HydraRoundedRect(rect: r, radii: radii)))
                ctx.fillPath()
            } else {
                // Box edges on device pixels (WebKit `snapRectToDevicePixels`; a
                // Core Animation layer background lands on whole pixels too).
                ctx.fill(state.transformDepth == 0 ? snapped(r.cg, ctx: ctx) : r.cg)
            }
        case .strokeBorder(let b):
            drawBorder(b, ctx: ctx, state: state)
        case .boxShadow(let s):
            drawBoxShadow(s, ctx: ctx, state: state)
        case .gradient(let g):
            drawGradient(g, ctx: ctx, state: state)
        case .image(let d):
            drawImage(d, ctx: ctx, state: state)
        case .glyphRun(let run):
            drawGlyphRun(run, ctx: ctx, state: state)
        case .decoration(let d):
            drawDecoration(d, ctx: ctx, state: state)
        case .outline(let o):
            drawOutline(o, ctx: ctx, state: state)
        case .svg(let g):
            drawVector(g, ctx: ctx, state: state)
        case .canvas(let r), .video(let r):
            guard let id = r.imageID, let img = resources.images[id] else { return }
            ctx.saveGState()
            if let clip = r.clip { ctx.addPath(roundedPath(clip)); ctx.clip() }
            drawImageFlipped(img, in: r.rect.cg, ctx: ctx)
            ctx.restoreGState()
        case .hitRegion, .beginLayer, .endLayer, .beginScroller, .endScroller:
            break
        }
    }

    /// Conservative document-space bounds of a draw (nil = always draw).
    private func bounds(of c: HydraCommand) -> CGRect? {
        switch c {
        case .fillRect(let r, _, _): return r.cg
        case .strokeBorder(let b): return b.rect.cg.insetBy(dx: -2, dy: -2)
        case .boxShadow(let s):
            let reach = CGFloat(s.blur) * 2 + abs(CGFloat(s.spread)) + abs(CGFloat(s.offset.x)) + abs(CGFloat(s.offset.y)) + 4
            return s.box.rect.cg.insetBy(dx: -reach, dy: -reach)
        case .gradient(let g): return g.tiling.area.rect.cg
        case .image(let d): return d.tiling?.area.rect.cg ?? d.clip?.rect.cg ?? d.dest.cg
        case .glyphRun(let r):
            var reach: CGFloat = CGFloat(r.size) * 1.5 + 4
            for s in r.shadows ?? [] { reach += CGFloat(s.blur) * 2 + abs(CGFloat(s.offset.x)) + abs(CGFloat(s.offset.y)) }
            var minX = CGFloat.greatestFiniteMagnitude, maxX = -CGFloat.greatestFiniteMagnitude
            var minY = CGFloat.greatestFiniteMagnitude, maxY = -CGFloat.greatestFiniteMagnitude
            var k = 0
            while k + 1 < r.positions.count {
                let x = CGFloat(r.positions[k]), y = CGFloat(r.positions[k + 1])
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                k += 2
            }
            guard minX <= maxX else { return nil }
            return CGRect(x: CGFloat(r.origin.x) + minX - reach, y: CGFloat(r.origin.y) + minY - reach,
                          width: maxX - minX + 2 * reach, height: maxY - minY + 2 * reach)
        case .outline(let o):
            let e = CGFloat(o.width + abs(o.offset)) + 2
            return o.rect.cg.insetBy(dx: -e, dy: -e)
        case .svg(let g): return g.viewport.cg.insetBy(dx: -4, dy: -4)
        default: return nil
        }
    }

    // MARK: Borders (`CSSBorderPainter.layers`, drawn with CoreGraphics)

    private func spec(_ b: HydraBorder) -> (CSSBorderSpec, CSSBorderPainter.Corners)? {
        guard var s = CSSBorderSpec(border: CSSBorder(width: 1, color: .black, style: "solid"), radius: CSSBorderRadius()) else { return nil }
        let sides = (0..<4).map { k in
            CSSBorderSide(width: CGFloat(b.widths[safe: k] ?? 0),
                          color: UIColor(cgColor: cg(b.colors[safe: k] ?? .black)),
                          style: (b.styles[safe: k] ?? .none).rawValue)
        }
        s.top = sides[0]; s.right = sides[1]; s.bottom = sides[2]; s.left = sides[3]
        let corners = cornersOf(b.radii)
        return (s, corners)
    }

    private func cornersOf(_ r: HydraCornerRadii?) -> CSSBorderPainter.Corners {
        guard let r else { return .zero }
        return CSSBorderPainter.Corners(tl: r.topLeft.cg, tr: r.topRight.cg, br: r.bottomRight.cg, bl: r.bottomLeft.cg)
    }

    /// A box snapped to device pixels the way WebKit snaps a layout rect
    /// (`snapRectToDevicePixels`: each edge at LayoutUnit precision — 1/64 px —
    /// rounded half up to the device grid; `CSSBorderView.snappedBounds`).
    /// Document coordinates; the tile origins are whole device pixels.
    private func snapped(_ r: CGRect, ctx: CGContext) -> CGRect {
        let m = ctx.ctm
        guard abs(m.b) < 1e-6, abs(m.c) < 1e-6, r.minX.isFinite, r.minY.isFinite, r.maxX.isFinite, r.maxY.isFinite else { return r }
        let sx = abs(m.a), sy = abs(m.d)
        guard sx > 0, sy > 0 else { return r }
        func snap(_ v: CGFloat, _ s: CGFloat) -> CGFloat { floor(((v * 64).rounded() / 64) * s + 0.5) / s }
        let x0 = snap(r.minX, sx), x1 = snap(r.maxX, sx), y0 = snap(r.minY, sy), y1 = snap(r.maxY, sy)
        guard abs(x0 - r.minX) < 1, abs(x1 - r.maxX) < 1, abs(y0 - r.minY) < 1, abs(y1 - r.maxY) < 1 else { return r }
        return CGRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }

    private func drawBorder(_ b: HydraBorder, ctx: CGContext, state: State) {
        guard let (spec, corners) = spec(b) else { return }
        let rect = snapped(b.rect.cg, ctx: ctx)
        guard rect.width > 0, rect.height > 0 else { return }
        drawBorder(spec: spec, corners: corners, in: rect, ctx: ctx)
    }

    private static func isSolidLike(_ s: String) -> Bool { !(s == "dashed" || s == "dotted" || s == "double") }
    private static func is3D(_ s: String) -> Bool { s == "inset" || s == "outset" || s == "groove" || s == "ridge" }

    private func fill(_ path: CGPath, _ color: UIColor, evenOdd: Bool = true, clip: CGPath? = nil, ctx: CGContext) {
        ctx.saveGState()
        if let clip { ctx.addPath(clip); ctx.clip() }
        ctx.setFillColor(color.cgColor)
        ctx.addPath(path)
        ctx.fillPath(using: evenOdd ? .evenOdd : .winding)
        ctx.restoreGState()
    }

    private func areaPath(_ spec: CSSBorderSpec, outer: CGRect, corners: CSSBorderPainter.Corners, double: Bool) -> CGPath {
        let w = spec.sides.map(\.width)
        guard double else {
            return CSSBorderPainter.ring(outer: outer, corners: corners, t: 0, r: 0, b: 0, l: 0,
                                         innerT: w[0], innerR: w[1], innerB: w[2], innerL: w[3])
        }
        let p = CGMutablePath()
        p.addPath(CSSBorderPainter.ring(outer: outer, corners: corners, t: 0, r: 0, b: 0, l: 0,
                                        innerT: (w[0] / 3).rounded(), innerR: (w[1] / 3).rounded(),
                                        innerB: (w[2] / 3).rounded(), innerL: (w[3] / 3).rounded()))
        p.addPath(CSSBorderPainter.ring(outer: outer, corners: corners,
                                        t: w[0] - (w[0] / 3).rounded(), r: w[1] - (w[1] / 3).rounded(),
                                        b: w[2] - (w[2] / 3).rounded(), l: w[3] - (w[3] / 3).rounded(),
                                        innerT: w[0], innerR: w[1], innerB: w[2], innerL: w[3]))
        return p
    }

    private func strokeDashed(_ path: CGPath, color: UIColor, width: CGFloat, style: String, clip: CGPath?, ctx: CGContext) {
        ctx.saveGState()
        if let clip { ctx.addPath(clip); ctx.clip() }
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(width)
        if style == "dashed" {
            ctx.setLineDash(phase: 0, lengths: [width * 3, width * 2])
            ctx.setLineCap(.butt)
        } else {
            ctx.setLineDash(phase: 0, lengths: [width, width])
            ctx.setLineCap(.round)
        }
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func dashRects(_ side: Int, _ s: CSSBorderSide, outer o: CGRect) -> CGPath {
        let p = CGMutablePath()
        let t = s.width
        let horizontal = side == 0 || side == 2
        let L = horizontal ? o.width : o.height
        for piece in CSSBorderPainter.dashPieces(length: L, thickness: t, dotted: s.style == "dotted") {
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

    private func dashedSidePath(_ side: Int, _ s: CSSBorderSide, outer o: CGRect) -> CGPath {
        let p = CGMutablePath()
        let h = s.width / 2
        switch side {
        case 0: p.move(to: CGPoint(x: o.minX, y: o.minY + h)); p.addLine(to: CGPoint(x: o.maxX, y: o.minY + h))
        case 1: p.move(to: CGPoint(x: o.maxX - h, y: o.minY)); p.addLine(to: CGPoint(x: o.maxX - h, y: o.maxY))
        case 2: p.move(to: CGPoint(x: o.minX, y: o.maxY - h)); p.addLine(to: CGPoint(x: o.maxX, y: o.maxY - h))
        default: p.move(to: CGPoint(x: o.minX + h, y: o.minY)); p.addLine(to: CGPoint(x: o.minX + h, y: o.maxY))
        }
        return p
    }

    private static func shade(_ c: UIColor, side: Int, style: String) -> UIColor {
        CSSBorderPainter.shade(c, darken: (side == 0 || side == 3) == (style == "inset"))
    }

    /// `CSSBorderPainter.layers(for:in:)`, painted.
    private func drawBorder(spec: CSSBorderSpec, corners: CSSBorderPainter.Corners, in bounds: CGRect, ctx: CGContext) {
        let sides = spec.sides
        let painting = sides.enumerated().filter { $0.element.paints }
        guard let first = painting.first?.element else { return }
        let oneColor = painting.allSatisfy { $0.element.color.isEqual(first.color) }
        let oneStyle = painting.allSatisfy { $0.element.style == first.style }
        func effectiveStyle(_ s: CSSBorderSide) -> String { s.style == "double" && s.width < 3 ? "solid" : s.style }
        let isDash: (String) -> Bool = { $0 == "dashed" || $0 == "dotted" }
        let everyWideSidePaints = sides.allSatisfy { $0.width <= 0.001 || $0.paints }
        if oneColor && oneStyle && everyWideSidePaints && !Self.is3D(first.style)
            && !(isDash(first.style) && corners.isZero) {
            let st = effectiveStyle(first)
            if Self.isSolidLike(st) || (st == "double" && painting.allSatisfy { $0.element.width >= 3 }) {
                fill(areaPath(spec, outer: bounds, corners: corners, double: st == "double"), first.color, ctx: ctx)
                return
            }
            if painting.count == 4, painting.allSatisfy({ $0.element.width == first.width }) {
                let inset = bounds.insetBy(dx: first.width / 2, dy: first.width / 2)
                let path = CSSBorderPainter.path(inset, CSSBorderPainter.innerCorners(corners, top: first.width / 2, right: first.width / 2,
                                                                                    bottom: first.width / 2, left: first.width / 2))
                strokeDashed(path, color: first.color, width: first.width, style: st, clip: nil, ctx: ctx)
                return
            }
        }
        let w = sides.map(\.width)
        for (k, s) in painting {
            let st = effectiveStyle(s)
            let clip = CSSBorderPainter.sideClip(k, outer: bounds, spec: spec)
            if isDash(st) {
                if corners.isZero {
                    let differs = [sides[(k + 1) % 4], sides[(k + 3) % 4]].contains {
                        $0.paints && !($0.color.isEqual(s.color) && $0.style == s.style)
                    }
                    fill(dashRects(k, s, outer: bounds), s.color, evenOdd: false, clip: differs ? clip : nil, ctx: ctx)
                } else {
                    strokeDashed(dashedSidePath(k, s, outer: bounds), color: s.color, width: s.width, style: st, clip: clip, ctx: ctx)
                }
                continue
            }
            if st == "groove" || st == "ridge" {
                let outerStyle = st == "groove" ? "inset" : "outset"
                let innerStyle = st == "groove" ? "outset" : "inset"
                let half = w.map { ($0 / 2).rounded(.up) }
                let outerBand = CSSBorderPainter.ring(outer: bounds, corners: corners, t: 0, r: 0, b: 0, l: 0,
                                                      innerT: half[0], innerR: half[1], innerB: half[2], innerL: half[3])
                let innerBand = CSSBorderPainter.ring(outer: bounds, corners: corners, t: half[0], r: half[1], b: half[2], l: half[3],
                                                      innerT: w[0], innerR: w[1], innerB: w[2], innerL: w[3])
                fill(outerBand, Self.shade(s.color, side: k, style: outerStyle), clip: clip, ctx: ctx)
                fill(innerBand, Self.shade(s.color, side: k, style: innerStyle), clip: clip, ctx: ctx)
                continue
            }
            let color = (st == "inset" || st == "outset") ? Self.shade(s.color, side: k, style: st) : s.color
            if corners.isZero, Self.isSolidLike(st) {
                let o = bounds
                let i = CGRect(x: o.minX + spec.left.width, y: o.minY + spec.top.width,
                               width: max(0, o.width - spec.left.width - spec.right.width),
                               height: max(0, o.height - spec.top.width - spec.bottom.width))
                let pts: [CGPoint]
                switch k {
                case 0: pts = [CGPoint(x: o.minX, y: o.minY), CGPoint(x: o.maxX, y: o.minY), CGPoint(x: i.maxX, y: i.minY), CGPoint(x: i.minX, y: i.minY)]
                case 1: pts = [CGPoint(x: o.maxX, y: o.minY), CGPoint(x: o.maxX, y: o.maxY), CGPoint(x: i.maxX, y: i.maxY), CGPoint(x: i.maxX, y: i.minY)]
                case 2: pts = [CGPoint(x: o.maxX, y: o.maxY), CGPoint(x: o.minX, y: o.maxY), CGPoint(x: i.minX, y: i.maxY), CGPoint(x: i.maxX, y: i.maxY)]
                default: pts = [CGPoint(x: o.minX, y: o.maxY), CGPoint(x: o.minX, y: o.minY), CGPoint(x: i.minX, y: i.minY), CGPoint(x: i.minX, y: i.maxY)]
                }
                let p = CGMutablePath()
                p.addLines(between: pts)
                p.closeSubpath()
                fill(p, color, evenOdd: false, ctx: ctx)
            } else {
                fill(areaPath(spec, outer: bounds, corners: corners, double: st == "double"), color, clip: clip, ctx: ctx)
            }
        }
    }

    // MARK: Outline (`CSSOutlineView.rebuild`)

    private func drawOutline(_ o: HydraOutline, ctx: CGContext, state: State) {
        let grow = CGFloat(o.offset + o.width)
        let box = o.rect.cg
        let rect = snapped(box.insetBy(dx: -grow, dy: -grow), ctx: ctx)
        guard rect.width > 0, rect.height > 0, o.width > 0 else { return }
        let c = cornersOf(o.radii)
        func g(_ s: CGSize) -> CGSize { s.width > 0 && s.height > 0 ? CGSize(width: max(0, s.width + grow), height: max(0, s.height + grow)) : .zero }
        let corners = CSSBorderPainter.Corners(tl: g(c.tl), tr: g(c.tr), br: g(c.br), bl: g(c.bl))
        let side = CSSBorderSide(width: CGFloat(o.width), color: UIColor(cgColor: cg(o.color)), style: o.style.rawValue)
        guard var spec = CSSBorderSpec(border: CSSBorder(width: 1, color: .black, style: "solid"), radius: CSSBorderRadius()) else { return }
        spec.top = side; spec.right = side; spec.bottom = side; spec.left = side
        drawBorder(spec: spec, corners: corners, in: rect, ctx: ctx)
    }

    // MARK: Shadows (Backgrounds 3 §7.1)

    /// Draws `path`'s fill **only as a shadow** (offset `offset`, CSS blur `blur`):
    /// the shape itself goes far away, the CoreGraphics shadow brings its shadow back.
    private func shadowOnly(_ path: CGPath, offset: CGSize, blur: CGFloat, color: CGColor, evenOdd: Bool,
                            ctx: CGContext, state: State) {
        let box = path.boundingBoxOfPath
        let far = (2 * max(box.height, 1) + abs(offset.height) + 4 * blur + 64).rounded()
        let dev = Self.deviceVector(ctx, CGSize(width: offset.width, height: offset.height + far))
        let scaleNow = hypot(ctx.ctm.a, ctx.ctm.b)
        ctx.saveGState()
        ctx.setShadow(offset: dev, blur: blur * scaleNow, color: color)
        ctx.translateBy(x: 0, y: -far)
        ctx.setFillColor(UIColor.black.cgColor)
        ctx.addPath(path)
        ctx.fillPath(using: evenOdd ? .evenOdd : .winding)
        ctx.restoreGState()
    }

    private func drawBoxShadow(_ s: HydraBoxShadow, ctx: CGContext, state: State) {
        let box = s.box.rect.cg
        guard box.width > 0, box.height > 0 else { return }
        let corners = cornersOf(s.box.radii)
        let boxPath = CSSBorderPainter.path(box, corners)
        let color = cg(s.color)
        let spread = CGFloat(s.spread)
        func spreadPath(_ amount: CGFloat) -> CGPath? {
            let r = box.insetBy(dx: -amount, dy: -amount)
            guard r.width > 0, r.height > 0 else { return nil }
            func g(_ c: CGSize) -> CGSize {
                guard c.width > 0, c.height > 0 else { return .zero }
                return CGSize(width: max(0, c.width + amount), height: max(0, c.height + amount))
            }
            return CSSBorderPainter.path(r, .init(tl: g(corners.tl), tr: g(corners.tr), br: g(corners.br), bl: g(corners.bl)))
        }
        let offset = CGSize(width: CGFloat(s.offset.x), height: CGFloat(s.offset.y))
        if !s.inset {
            guard let shape = spreadPath(spread) else { return }
            let reach = CGFloat(s.blur) * 2 + abs(offset.width) + abs(offset.height) + abs(spread) + 8
            ctx.saveGState()
            let cut = CGMutablePath()
            cut.addRect(box.insetBy(dx: -reach, dy: -reach))
            cut.addPath(boxPath)
            ctx.addPath(cut)
            ctx.clip(using: .evenOdd)
            if s.blur <= 0.001 {
                var t = CGAffineTransform(translationX: offset.width, y: offset.height)
                if let moved = shape.copy(using: &t) {
                    ctx.setFillColor(color)
                    ctx.addPath(moved)
                    ctx.fillPath()
                }
            } else {
                shadowOnly(shape, offset: offset, blur: CGFloat(s.blur), color: color, evenOdd: false, ctx: ctx, state: state)
            }
            ctx.restoreGState()
        } else {
            ctx.saveGState()
            ctx.addPath(boxPath)
            ctx.clip()
            let hole = spreadPath(-spread) ?? CGMutablePath()
            let margin = max(CGFloat(s.blur) * 2 + abs(offset.width) + abs(offset.height), 10) + abs(spread)
            let ring = CGMutablePath()
            ring.addRect(box.insetBy(dx: -margin - abs(offset.width), dy: -margin - abs(offset.height)))
            ring.addPath(hole)
            if s.blur <= 0.001 {
                var t = CGAffineTransform(translationX: offset.width, y: offset.height)
                if let moved = ring.copy(using: &t) {
                    ctx.setFillColor(color)
                    ctx.addPath(moved)
                    ctx.fillPath(using: .evenOdd)
                }
            } else {
                shadowOnly(ring, offset: offset, blur: CGFloat(s.blur), color: color, evenOdd: true, ctx: ctx, state: state)
            }
            ctx.restoreGState()
        }
    }

    // MARK: Gradients

    /// Premultiplied-sRGB interpolation of the stops (`CSSGradientRamp.color(at:)`).
    private nonisolated final class Ramp {
        let stops: [HydraGradient.Stop]
        let repeating: Bool
        let scale: Double
        init(_ g: HydraGradient, scale: Double) {
            stops = g.stops
            repeating = g.repeating
            self.scale = scale
        }
        func color(at tIn: Double) -> (Double, Double, Double, Double) {
            guard let first = stops.first, let last = stops.last else { return (0, 0, 0, 0) }
            var t = tIn
            if repeating {
                let period = Double(last.offset - first.offset)
                if period <= 1e-9 { return comps(last.color) }
                t = Double(first.offset) + (t - Double(first.offset)).truncatingRemainder(dividingBy: period)
                if t < Double(first.offset) { t += period }
            }
            var j = 0
            while j < stops.count, Double(stops[j].offset) <= t { j += 1 }
            if j == 0 { return comps(first.color) }
            if j == stops.count { return comps(last.color) }
            let s0 = stops[j - 1], s1 = stops[j]
            let span = Double(s1.offset - s0.offset)
            let w = span > 0 ? (t - Double(s0.offset)) / span : 1
            let a0 = Double(s0.color.a), a1 = Double(s1.color.a)
            let alpha = a0 + (a1 - a0) * w
            guard alpha > 1e-9 else { return (0, 0, 0, 0) }
            func ch(_ x: Float, _ y: Float) -> Double { (Double(x) * a0 + (Double(y) * a1 - Double(x) * a0) * w) / alpha }
            return (ch(s0.color.r, s1.color.r), ch(s0.color.g, s1.color.g), ch(s0.color.b, s1.color.b), alpha)
        }
        private func comps(_ c: HydraColor) -> (Double, Double, Double, Double) { (Double(c.r), Double(c.g), Double(c.b), Double(c.a)) }
    }

    private func shading(_ ramp: Ramp, space: CGColorSpace, make: (CGFunction) -> CGShading?) -> CGShading? {
        var callbacks = CGFunctionCallbacks(version: 0, evaluate: { info, input, output in
            guard let info else { return }
            let r = Unmanaged<Ramp>.fromOpaque(info).takeUnretainedValue()
            let c = r.color(at: Double(input[0]) * r.scale)
            output[0] = CGFloat(c.0); output[1] = CGFloat(c.1); output[2] = CGFloat(c.2); output[3] = CGFloat(c.3)
        }, releaseInfo: { info in
            guard let info else { return }
            Unmanaged<Ramp>.fromOpaque(info).release()
        })
        let domain: [CGFloat] = [0, 1]
        let range: [CGFloat] = [0, 1, 0, 1, 0, 1, 0, 1]
        guard let fn = CGFunction(info: Unmanaged.passRetained(ramp).toOpaque(), domainDimension: 1, domain: domain,
                                  rangeDimension: 4, range: range, callbacks: &callbacks) else { return nil }
        return make(fn)
    }

    /// `HYDRADOM_CG_GRADIENT_PIXELS_LEGACY=1`: every linear gradient through a sampled `CGFunction` shading (before
    /// 2026-12-24). CG samples the function (a `CGGradient` too) into a table across the gradient line, so hard stops
    /// land up to a device px off and wander from stripe to stripe (CSSLayoutTest #137's repeating stripes; Safari's
    /// edges are exact). Default: a repeating gradient or one with a hard stop is evaluated per device pixel
    /// (`linearPixels`, as the Metal shader does); smooth ones keep the shading.
    static let gradientPixelsLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_CG_GRADIENT_PIXELS_LEGACY"] == "1"
        print(on ? "[HydraCG] linear gradients: sampled CGFunction shading (HYDRADOM_CG_GRADIENT_PIXELS_LEGACY=1)"
                 : "[HydraCG] linear gradients: repeating / hard-stop ones per device pixel")
        return on
    }()

    /// A repeating linear gradient, or one with two stops at one offset (a hard edge).
    private static func hasHardEdges(_ g: HydraGradient) -> Bool {
        if g.repeating { return true }
        for k in 1..<max(1, g.stops.count) where g.stops[k].offset - g.stops[k - 1].offset <= 1e-6 && g.stops[k].color != g.stops[k - 1].color {
            return true
        }
        return false
    }

    /// Draws linear `g` (tile-local points; `ctx` already translated to the tile and clipped) by evaluating the ramp at
    /// each device pixel centre of `size`, the bitmap on the device grid. A centre exactly on a stop takes the colour
    /// after it (WebKit; same nudge as the shader). False = not drawn (transformed context, too big).
    private func linearPixels(_ g: HydraGradient, size: CGSize, ctx: CGContext, space: CGColorSpace) -> Bool {
        let m = ctx.ctm
        guard abs(m.b) < 1e-6, abs(m.c) < 1e-6, abs(m.a) > 1e-6, abs(m.d) > 1e-6 else { return false }
        let xa = m.tx, xb = m.a * size.width + m.tx, ya = m.ty, yb = m.d * size.height + m.ty
        let dx0 = floor(min(xa, xb) + 1e-6), dx1 = ceil(max(xa, xb) - 1e-6)
        let dy0 = floor(min(ya, yb) + 1e-6), dy1 = ceil(max(ya, yb) - 1e-6)
        let pw = Int(dx1 - dx0), ph = Int(dy1 - dy0)
        guard pw > 0, ph > 0, pw * ph <= 16_000_000,
              let bctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = bctx.data else { return false }
        // the device rect back in local space (top-left first)
        let lxA = (dx0 - m.tx) / m.a, lxB = (dx1 - m.tx) / m.a
        let lyA = (dy0 - m.ty) / m.d, lyB = (dy1 - m.ty) / m.d
        let local = CGRect(x: min(lxA, lxB), y: min(lyA, lyB), width: abs(lxB - lxA), height: abs(lyB - lyA))
        let sx = Double(g.start.x), sy = Double(g.start.y)
        let ddx = Double(g.end.x) - sx, ddy = Double(g.end.y) - sy
        let len2 = max(ddx * ddx + ddy * ddy, 1e-12)
        let ramp = Ramp(g, scale: 1)
        let row = bctx.bytesPerRow
        let buf = data.bindMemory(to: UInt8.self, capacity: row * ph)
        let stepX = Double(local.width) / Double(pw), stepY = Double(local.height) / Double(ph)
        for j in 0..<ph {
            let y = Double(local.minY) + (Double(j) + 0.5) * stepY
            for i in 0..<pw {
                let x = Double(local.minX) + (Double(i) + 0.5) * stepX
                let t = ((x - sx) * ddx + (y - sy) * ddy) / len2 + 1.0 / 65536.0
                let c = ramp.color(at: t)
                let o = j * row + i * 4
                buf[o] = UInt8(max(0, min(255, (c.0 * c.3 * 255).rounded())))
                buf[o + 1] = UInt8(max(0, min(255, (c.1 * c.3 * 255).rounded())))
                buf[o + 2] = UInt8(max(0, min(255, (c.2 * c.3 * 255).rounded())))
                buf[o + 3] = UInt8(max(0, min(255, (c.3 * 255).rounded())))
            }
        }
        guard let img = bctx.makeImage() else { return false }
        ctx.saveGState()
        ctx.interpolationQuality = .none
        drawImageFlipped(img, in: local, ctx: ctx)
        ctx.restoreGState()
        return true
    }

    /// One tile of `g` drawn into `tile` (document coordinates) of `ctx`.
    private func drawGradientTile(_ g: HydraGradient, tile: CGRect, ctx: CGContext, state: State) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        ctx.saveGState()
        ctx.clip(to: tile)
        ctx.translateBy(x: tile.minX, y: tile.minY)
        switch g.kind {
        case .linear:
            if !Self.gradientPixelsLegacy, Self.hasHardEdges(g), linearPixels(g, size: tile.size, ctx: ctx, space: space) {
                // drawn per pixel
            } else if let sh = shading(Ramp(g, scale: 1), space: space, make: {
                CGShading(axialSpace: space, start: g.start.cg, end: g.end.cg, function: $0, extendStart: true, extendEnd: true)
            }) { ctx.drawShading(sh) }
        case .radial:
            let rx = Double(max(g.radius?.w ?? 1, 1e-3)), ry = Double(max(g.radius?.h ?? 1, 1e-3))
            let k = ry / rx
            let cx = Double(g.start.x), cy = Double(g.start.y)
            let W = Double(tile.width), H = Double(tile.height)
            var rmax = 0.0
            for (x, y) in [(0.0, 0.0), (W, 0.0), (0.0, H), (W, H)] { rmax = max(rmax, hypot(x - cx, (y - cy) / k)) }
            rmax = max(rmax, rx) + 1
            ctx.translateBy(x: CGFloat(cx), y: CGFloat(cy))
            ctx.scaleBy(x: 1, y: CGFloat(k))
            if let sh = shading(Ramp(g, scale: rmax / rx), space: space, make: {
                CGShading(radialSpace: space, start: .zero, startRadius: 0, end: .zero, endRadius: CGFloat(rmax),
                          function: $0, extendStart: true, extendEnd: true)
            }) { ctx.drawShading(sh) }
        case .conic:
            let s = state.scale
            let pw = max(1, Int((tile.width * s).rounded(.up))), ph = max(1, Int((tile.height * s).rounded(.up)))
            guard pw * ph <= 16_000_000,
                  let bctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = bctx.data else { break }
            let ramp = Ramp(g, scale: 1)
            let row = bctx.bytesPerRow
            let buf = data.bindMemory(to: UInt8.self, capacity: row * ph)
            let cx = Double(g.start.x), cy = Double(g.start.y), from = Double(g.startAngle ?? 0)
            for j in 0..<ph {
                let y = (Double(j) + 0.5) / Double(s)
                for i in 0..<pw {
                    let x = (Double(i) + 0.5) / Double(s)
                    var deg = atan2(x - cx, -(y - cy)) * 180 / .pi - from
                    deg = deg.truncatingRemainder(dividingBy: 360)
                    if deg < 0 { deg += 360 }
                    let c = ramp.color(at: deg / 360)
                    let o = j * row + i * 4
                    buf[o] = UInt8(max(0, min(255, (c.0 * c.3 * 255).rounded())))
                    buf[o + 1] = UInt8(max(0, min(255, (c.1 * c.3 * 255).rounded())))
                    buf[o + 2] = UInt8(max(0, min(255, (c.2 * c.3 * 255).rounded())))
                    buf[o + 3] = UInt8(max(0, min(255, (c.3 * 255).rounded())))
                }
            }
            if let img = bctx.makeImage() { drawImageFlipped(img, in: CGRect(origin: .zero, size: tile.size), ctx: ctx) }
        }
        ctx.restoreGState()
    }

    /// Tile origins of one axis covering [lo, hi].
    private static func origins(start: CGFloat, size: CGFloat, gap: CGFloat, repeats: Bool, lo: CGFloat, hi: CGFloat) -> [CGFloat] {
        guard repeats else { return [start] }
        let step = size + gap
        guard step > 0.0001, step.isFinite else { return [start] }
        var x = start - ceil((start - lo) / step) * step
        if x > lo { x -= step }
        var out: [CGFloat] = []
        while x < hi, out.count < 4096 {
            if x + size > lo { out.append(x) }
            x += step
        }
        return out
    }

    private func tileRects(_ tiling: HydraTiling, visible: CGRect) -> [CGRect] {
        let area = tiling.area.rect.cg.intersection(visible.insetBy(dx: -1, dy: -1))
        guard !area.isNull, area.width > 0, area.height > 0 else { return [] }
        let tile = tiling.tile.cg
        let xs = Self.origins(start: tile.minX, size: tile.width, gap: CGFloat(tiling.spacing.w), repeats: tiling.repeatX,
                              lo: area.minX, hi: area.maxX)
        let ys = Self.origins(start: tile.minY, size: tile.height, gap: CGFloat(tiling.spacing.h), repeats: tiling.repeatY,
                              lo: area.minY, hi: area.maxY)
        var out: [CGRect] = []
        for y in ys { for x in xs {
            let r = CGRect(x: x, y: y, width: tile.width, height: tile.height)
            if r.intersects(area) { out.append(r) }
            if out.count > 20_000 { return out }
        } }
        return out
    }

    private func drawGradient(_ d: HydraGradientDraw, ctx: CGContext, state: State) {
        let visible = state.transformDepth == 0 ? state.visible : d.tiling.area.rect.cg
        let tiles = tileRects(d.tiling, visible: visible)
        guard !tiles.isEmpty else { return }
        ctx.saveGState()
        applyClip(.roundedRect(d.tiling.area), ctx: ctx, snap: state.transformDepth == 0)
        if let b = d.blend, let m = cgBlend(b) { ctx.setBlendMode(m) }
        if tiles.count <= 4 {
            for t in tiles { drawGradientTile(d.gradient, tile: t, ctx: ctx, state: state) }
        } else {
            // Many tiles: render one and stamp it.
            let size = tiles[0].size
            let s = state.scale
            if let space = CGColorSpace(name: CGColorSpace.sRGB),
               let tctx = CGContext(data: nil, width: max(1, Int((size.width * s).rounded(.up))),
                                    height: max(1, Int((size.height * s).rounded(.up))), bitsPerComponent: 8, bytesPerRow: 0,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                tctx.translateBy(x: 0, y: CGFloat(tctx.height))
                tctx.scaleBy(x: CGFloat(tctx.width) / size.width, y: -CGFloat(tctx.height) / size.height)
                drawGradientTile(d.gradient, tile: CGRect(origin: .zero, size: size), ctx: tctx, state: state)
                if let img = tctx.makeImage() {
                    for t in tiles { drawImageFlipped(img, in: t, ctx: ctx) }
                }
            }
        }
        ctx.restoreGState()
    }

    // MARK: Images

    private func drawImageFlipped(_ image: CGImage, in rect: CGRect, ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }

    private func drawImage(_ d: HydraImageDraw, ctx: CGContext, state: State) {
        guard var img = resources.images[d.imageID] else { return }
        if let src = d.src, let cropped = img.cropping(to: src.cg) { img = cropped }
        ctx.saveGState()
        if let clip = d.clip { ctx.addPath(roundedPath(clip)); ctx.clip() }
        switch d.rendering {
        case "pixelated", "crispEdges": ctx.interpolationQuality = .none
        case "low": ctx.interpolationQuality = .low
        default: ctx.interpolationQuality = .medium
        }
        if let b = d.blend, let m = cgBlend(b) { ctx.setBlendMode(m) }
        if let a = d.opacity { ctx.setAlpha(CGFloat(a)) }
        if let tiling = d.tiling {
            applyClip(.roundedRect(tiling.area), ctx: ctx, snap: state.transformDepth == 0)
            let visible = state.transformDepth == 0 ? state.visible : tiling.area.rect.cg
            for t in tileRects(tiling, visible: visible) { drawImageFlipped(img, in: t, ctx: ctx) }
        } else {
            drawImageFlipped(img, in: d.dest.cg, ctx: ctx)
        }
        ctx.restoreGState()
    }

    // MARK: Text

    private func font(_ run: HydraGlyphRun) -> CTFont? {
        if let f = resources.fonts[run.fontID] {
            if abs(CTFontGetSize(f) - CGFloat(run.size)) < 0.001 { return f }
            let key = "\(run.fontID)@\(run.size)"
            if let c = fontCache[key] { return c }
            let c = CTFontCreateCopyWithAttributes(f, CGFloat(run.size), nil, nil)
            fontCache[key] = c
            return c
        }
        guard run.fontID < list.fonts.count else { return nil }
        let face = list.fonts[run.fontID]
        let key = "\(face.postScriptName)@\(run.size)"
        if let c = fontCache[key] { return c }
        let c = CTFontCreateWithName(face.postScriptName as CFString, CGFloat(run.size), nil)
        fontCache[key] = c
        return c
    }

    private func positions(_ run: HydraGlyphRun) -> [CGPoint] {
        var out: [CGPoint] = []
        out.reserveCapacity(run.glyphs.count)
        var k = 0
        while k + 1 < run.positions.count, out.count < run.glyphs.count {
            out.append(CGPoint(x: CGFloat(run.positions[k]), y: -CGFloat(run.positions[k + 1])))   // y up for CoreText
            k += 2
        }
        return out
    }

    private func addGlyphOutlines(_ run: HydraGlyphRun, to path: CGMutablePath) {
        guard let font = font(run) else { return }
        let pos = positions(run)
        for (i, g) in run.glyphs.enumerated() where i < pos.count {
            var t = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: CGFloat(run.origin.x) + pos[i].x,
                                      ty: CGFloat(run.origin.y) - pos[i].y)
            if let p = CTFontCreatePathForGlyph(font, CGGlyph(g), &t) { path.addPath(p) }
        }
    }

    private func drawGlyphs(_ run: HydraGlyphRun, font: CTFont, ctx: CGContext, fill: CGColor?, stroke: (CGFloat, CGColor)?) {
        let glyphs = run.glyphs.map { CGGlyph($0) }
        var pos = positions(run)
        guard glyphs.count == pos.count, !glyphs.isEmpty else { return }
        // CoreGraphics' glyph positioning in a UIKit backing store (measured on the
        // UIKit captures, the same rule as CG's own on macOS): glyph origins are
        // quantised by the glyph's device-pixel size — < 12 px: ¼ px, < 34 px: ½ px
        // (nearest, ties down), else whole pixels (the context's default with
        // subpixel positioning off). Only for an untransformed context.
        let m = ctx.ctm
        let devSize = CGFloat(run.size) * hypot(m.a, m.b)
        let quantum: CGFloat? = devSize < 12 ? 0.25 : (devSize < 34 ? 0.5 : nil)
        let axisAligned = abs(m.b) < 1e-6 && abs(m.c) < 1e-6 && abs(m.a) > 1e-6
        if let q = quantum, axisAligned {
            let ox = CGFloat(run.origin.x), oy = CGFloat(run.origin.y)
            if Self.glyphNearestLegacy {
                for i in pos.indices {
                    let xd = m.a * (ox + pos[i].x) + m.tx
                    let xq = ceil(xd / q - 0.5) * q
                    pos[i].x = (xq - m.tx) / m.a - ox
                }
            } else {
                // WebKit's placement (the Metal backend's rule): origins floored to ½ device px, baselines on whole
                // device pixels (floored in the y-up device space).
                for i in pos.indices {
                    let xd = m.a * (ox + pos[i].x) + m.tx
                    let xq = floor(xd * 2 + 1e-4) / 2
                    pos[i].x = (xq - m.tx) / m.a - ox
                    if abs(m.d) > 1e-6 {
                        let yd = m.d * (oy - pos[i].y) + m.ty      // pos.y is y-up (positions(_:))
                        pos[i].y = oy - (floor(yd + 1e-3) - m.ty) / m.d
                    }
                }
            }
            ctx.saveGState()
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.setAllowsFontSubpixelQuantization(false)
            ctx.setShouldSubpixelQuantizeFonts(false)
        } else {
            ctx.saveGState()
        }
        ctx.saveGState()
        ctx.translateBy(x: CGFloat(run.origin.x), y: CGFloat(run.origin.y))
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        if let fill { ctx.setFillColor(fill) }
        if let (w, c) = stroke {
            ctx.setStrokeColor(c)
            ctx.setLineWidth(w)
            ctx.setTextDrawingMode(fill != nil ? .fillStroke : .stroke)
        } else {
            ctx.setTextDrawingMode(.fill)
        }
        CTFontDrawGlyphs(font, glyphs, pos, glyphs.count, ctx)
        ctx.restoreGState()
        ctx.restoreGState()
    }

    private func drawGlyphRun(_ run: HydraGlyphRun, ctx: CGContext, state: State) {
        guard let font = font(run) else { return }
        // text-shadow: the last listed first, each a silhouette of the glyphs.
        if let shadows = run.shadows {
            for s in shadows.reversed() {
                let far = (CGFloat(run.size) * 4 + abs(CGFloat(s.offset.y)) + 4 * CGFloat(s.blur) + 64).rounded()
                let dev = Self.deviceVector(ctx, CGSize(width: CGFloat(s.offset.x), height: CGFloat(s.offset.y) + far))
                let scaleNow = hypot(ctx.ctm.a, ctx.ctm.b)
                ctx.saveGState()
                ctx.setShadow(offset: dev, blur: CGFloat(s.blur) * scaleNow, color: cg(s.color))
                ctx.translateBy(x: 0, y: -far)
                drawGlyphs(run, font: font, ctx: ctx, fill: run.hasColorGlyphs == true ? nil : UIColor.black.cgColor, stroke: nil)
                ctx.restoreGState()
            }
        }
        let fill = run.fill.map { cg($0) }
        var stroke: (CGFloat, CGColor)?
        if let w = run.strokeWidth, w > 0, let c = run.strokeColor { stroke = (CGFloat(w), cg(c)) }
        if fill == nil && stroke == nil { return }
        drawGlyphs(run, font: font, ctx: ctx, fill: fill ?? (stroke == nil ? UIColor.black.cgColor : nil), stroke: stroke)
    }

    private func drawDecoration(_ d: HydraDecoration, ctx: CGContext, state: State) {
        func body(_ c: CGContext, _ color: CGColor) {
            c.saveGState()
            if let clips = d.clipRects { c.clip(to: clips.map { $0.cg }) }
            if let rects = d.rects {
                c.setFillColor(color)
                c.fill(rects.map { $0.cg })
            }
            if let p = d.path {
                c.setStrokeColor(color)
                c.setLineWidth(CGFloat(d.strokeWidth ?? 1))
                c.setLineCap(.butt)
                if let dash = d.dash, !dash.isEmpty { c.setLineDash(phase: 0, lengths: dash.map { CGFloat($0) }) }
                c.addPath(p.cgPath)
                c.strokePath()
            }
            c.restoreGState()
        }
        if let shadows = d.shadows {
            for s in shadows.reversed() {
                let far: CGFloat = 512
                let dev = Self.deviceVector(ctx, CGSize(width: CGFloat(s.offset.x), height: CGFloat(s.offset.y) + far))
                let scaleNow = hypot(ctx.ctm.a, ctx.ctm.b)
                ctx.saveGState()
                ctx.setShadow(offset: dev, blur: CGFloat(s.blur) * scaleNow, color: cg(s.color))
                ctx.translateBy(x: 0, y: -far)
                body(ctx, cg(d.color))
                ctx.restoreGState()
            }
        }
        body(ctx, cg(d.color))
    }

    // MARK: Vector graphics

    private func drawVector(_ g: HydraVectorGraphic, ctx: CGContext, state: State) {
        ctx.saveGState()
        ctx.clip(to: g.viewport.cg)
        for item in g.items {
            ctx.saveGState()
            if let t = item.transform, !t.isIdentity { ctx.concatenate(t.affine) }
            let path = item.path.cgPath
            let group = (item.opacity ?? 1) < 1
            if group {
                ctx.setAlpha(CGFloat(item.opacity ?? 1))
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            }
            if let fill = item.fill {
                switch fill {
                case .color(let c):
                    ctx.setFillColor(cg(c))
                    ctx.addPath(path)
                    ctx.fillPath(using: item.fillEvenOdd == true ? .evenOdd : .winding)
                case .gradient(let gr):
                    ctx.saveGState()
                    ctx.addPath(path)
                    ctx.clip(using: item.fillEvenOdd == true ? .evenOdd : .winding)
                    drawPaintGradient(gr, bounds: path.boundingBoxOfPath, ctx: ctx)
                    ctx.restoreGState()
                }
            }
            if let stroke = item.stroke, let w = item.strokeWidth, w > 0 {
                ctx.setLineWidth(CGFloat(w))
                switch item.lineCap { case "round": ctx.setLineCap(.round); case "square": ctx.setLineCap(.square); default: ctx.setLineCap(.butt) }
                switch item.lineJoin { case "round": ctx.setLineJoin(.round); case "bevel": ctx.setLineJoin(.bevel); default: ctx.setLineJoin(.miter) }
                if let m = item.miterLimit { ctx.setMiterLimit(CGFloat(m)) }
                if let dash = item.dash, !dash.isEmpty { ctx.setLineDash(phase: CGFloat(item.dashPhase ?? 0), lengths: dash.map { CGFloat($0) }) }
                switch stroke {
                case .color(let c):
                    ctx.setStrokeColor(cg(c))
                    ctx.addPath(path)
                    ctx.strokePath()
                case .gradient(let gr):
                    ctx.saveGState()
                    ctx.addPath(path)
                    ctx.replacePathWithStrokedPath()
                    ctx.clip()
                    drawPaintGradient(gr, bounds: path.boundingBoxOfPath.insetBy(dx: -CGFloat(w), dy: -CGFloat(w)), ctx: ctx)
                    ctx.restoreGState()
                }
            }
            if group { ctx.endTransparencyLayer() }
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    /// An SVG gradient paint, its points in document coordinates (already clipped to the shape).
    private func drawPaintGradient(_ g: HydraGradient, bounds: CGRect, ctx: CGContext) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        switch g.kind {
        case .linear:
            if let sh = shading(Ramp(g, scale: 1), space: space, make: {
                CGShading(axialSpace: space, start: g.start.cg, end: g.end.cg, function: $0, extendStart: true, extendEnd: true)
            }) { ctx.drawShading(sh) }
        default:
            let r = CGFloat(max(g.radius?.w ?? 1, g.radius?.h ?? 1, 0.001))
            if let sh = shading(Ramp(g, scale: 1), space: space, make: {
                CGShading(radialSpace: space, start: g.start.cg, startRadius: 0, end: g.start.cg, endRadius: r,
                          function: $0, extendStart: true, extendEnd: true)
            }) { ctx.drawShading(sh) }
        }
    }

    // MARK: Helpers

    /// A user-space vector in device space (the shadow-offset space of a bitmap
    /// context). `CGContext.convertToDeviceSpace(_: CGSize)` returns absolute
    /// values, which loses the y flip.
    private static func deviceVector(_ ctx: CGContext, _ v: CGSize) -> CGSize {
        let m = ctx.ctm
        return CGSize(width: m.a * v.width + m.c * v.height, height: m.b * v.width + m.d * v.height)
    }

    private func roundedPath(_ rr: HydraRoundedRect) -> CGPath {
        let r = rr.rect.cg
        guard let radii = rr.radii, !radii.isZero else { return CGPath(rect: r, transform: nil) }
        return CSSBorderPainter.path(r, cornersOf(radii))
    }

    private func cg(_ c: HydraColor) -> CGColor {
        let space = CGColorSpace(name: CGColorSpace.extendedSRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGColor(colorSpace: space, components: [CGFloat(c.r), CGFloat(c.g), CGFloat(c.b), CGFloat(c.a)])
            ?? UIColor.black.cgColor
    }

    private func cgBlend(_ b: HydraBlendMode) -> CGBlendMode? {
        switch b {
        case .normal: return .normal
        case .multiply: return .multiply
        case .screen: return .screen
        case .overlay: return .overlay
        case .darken: return .darken
        case .lighten: return .lighten
        case .colorDodge: return .colorDodge
        case .colorBurn: return .colorBurn
        case .hardLight: return .hardLight
        case .softLight: return .softLight
        case .difference: return .difference
        case .exclusion: return .exclusion
        case .hue: return .hue
        case .saturation: return .saturation
        case .color: return .color
        case .luminosity: return .luminosity
        case .plusLighter: return .plusLighter
        case .plusDarker: return .plusDarker
        }
    }
}

private nonisolated extension Array {
    subscript(safe i: Int) -> Element? { i >= 0 && i < count ? self[i] : nil }
}
#endif
