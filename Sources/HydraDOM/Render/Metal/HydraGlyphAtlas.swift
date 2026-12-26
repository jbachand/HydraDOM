import Foundation
import CoreGraphics
import CoreText
import Metal
import Accelerate

/// Glyph atlas of the HydraDOM v2 Metal painter, grown from simple's `Atlas.swift`.
///
/// simple rasterised a glyph per (font, size, glyph) at the device scale. Pages draw
/// shaped CoreText runs (glyph ids + pen positions, not strings), so this keys glyphs by
/// face (PostScript name + variation axes + font matrix), pixel size, glyph id, a
/// horizontal **subpixel bucket** (¼ px), and a variant: fill, stroke of width w
/// (`-webkit-text-stroke`), Gaussian-blurred silhouette (`text-shadow`), colour bitmap
/// (emoji), or synthetic bold. Shelf-packed into up to 6 R8 pages and 2 RGBA pages of
/// 2048²; when they are all full the painter resets the atlas and recompiles the list.
final class HydraGlyphAtlas {
    struct Key: Hashable {
        var face: Int          // interned face key
        var sizeQ: Int32       // pixel size × 64
        var glyph: UInt16
        var sub: UInt8         // subpixel bucket 0...3
        var kind: UInt8        // 0 fill, 1 stroke, 2 blur, 3 colour
        var param: Int32       // stroke width / blur σ in px × 64
        var bold: Bool
    }

    struct Entry {
        var page: Int
        var uv: SIMD4<Float>
        /// Offset of the bitmap's top-left from the pen (device px, y down) and its size.
        var origin: SIMD2<Float>
        var size: SIMD2<Float>
        var empty: Bool { size.x <= 0 || size.y <= 0 }
    }

    static let pageSize = 2048
    static let maxGrayPages = 6
    static let maxColorPages = 2
    /// Bitmaps larger than this (device px) are not atlas material; the compiler draws
    /// those glyphs as path masks.
    static let maxGlyphPixels = 900

    let device: MTLDevice
    private(set) var pages: [MTLTexture] = []
    private var pageIsColor: [Bool] = []
    private var shelves: [(x: Int, y: Int, h: Int)] = []
    private var entries: [Key: Entry] = [:]
    private var faceKeys: [String: Int] = [:]
    /// The faces behind `faceKeys` (their addresses are part of the keys).
    private var keptGraphicsFonts: [CGFont] = []
    /// Set when a glyph did not fit; the painter resets and recompiles.
    private(set) var overflowed = false
    /// Bumped by `reset()`; compiled scenes remember the epoch they were built in.
    private(set) var epoch = 0
    private(set) var bytes = 0

    init(device: MTLDevice) {
        self.device = device
    }

    func reset() {
        pages.removeAll(); pageIsColor.removeAll(); shelves.removeAll(); entries.removeAll()
        overflowed = false
        bytes = 0
        epoch += 1
    }

    /// A stable key for a face: PostScript name, variation values and font matrix.
    func faceKey(_ font: CTFont) -> Int {
        // PostScript name + the face's data (`CGFont` identity, kept alive below so the address is never reused): web
        // fonts share PostScript names (a social site's three "Lite-Glyphs" icon fonts), and a name-only key drew one
        // file's glyph ids from another file.
        let graphics = CTFontCopyGraphicsFont(font, nil)
        var desc = (CTFontCopyPostScriptName(font) as String) + "#\(UInt(bitPattern: Unmanaged.passUnretained(graphics).toOpaque()))"
        if let v = CTFontCopyVariation(font) as? [AnyHashable: Any], !v.isEmpty {
            desc += "|" + v.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",")
        }
        let m = CTFontGetMatrix(font)
        if m != .identity { desc += "|m\(m.a),\(m.b),\(m.c),\(m.d)" }
        if let k = faceKeys[desc] { return k }
        let k = faceKeys.count + 1
        faceKeys[desc] = k
        keptGraphicsFonts.append(graphics)
        return k
    }

    /// The atlas entry for `glyph` of `font` (already at the run's point size) drawn at
    /// `scale` device px per point, `sub` quarter pixels right of the pixel grid.
    func entry(font: CTFont, face: Int, glyph: CGGlyph, scale: CGFloat, sub: Int,
               kind: UInt8, param: CGFloat = 0, bold: Bool = false, color: Bool = false) -> Entry? {
        let size = CTFontGetSize(font)
        let key = Key(face: face, sizeQ: Int32((size * scale * 64).rounded()), glyph: glyph, sub: UInt8(sub),
                      kind: color ? 3 : kind, param: Int32((param * 64).rounded()), bold: bold)
        if let e = entries[key] { return e }
        guard let e = rasterize(font: font, glyph: glyph, scale: scale, dx: CGFloat(sub) / 4,
                                kind: color ? 3 : kind, param: param, bold: bold) else { return nil }
        entries[key] = e
        return e
    }

    private func rasterize(font: CTFont, glyph: CGGlyph, scale: CGFloat, dx: CGFloat,
                           kind: UInt8, param: CGFloat, bold: Bool) -> Entry? {
        var g = glyph
        var bounds = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .default, &g, &bounds, 1)
        let none = Entry(page: 0, uv: .zero, origin: .zero, size: .zero)
        if bounds.isNull || bounds.isEmpty || !bounds.minX.isFinite { return none }
        let size = CTFontGetSize(font)
        let strokePx = kind == 1 ? param : 0
        let boldPx = bold ? size / 24 * scale : 0
        let blurPx = kind == 2 ? param : 0          // σ in device px
        let pad = Int(ceil(1 + strokePx / 2 + boldPx / 2 + blurPx * 3))
        let x0 = Int(floor(bounds.minX * scale + dx)) - pad
        let x1 = Int(ceil(bounds.maxX * scale + dx)) + pad
        let y0 = Int(floor(bounds.minY * scale)) - pad
        let y1 = Int(ceil(bounds.maxY * scale)) + pad
        let w = x1 - x0, h = y1 - y0
        guard w > 0, h > 0 else { return none }
        if w > Self.maxGlyphPixels || h > Self.maxGlyphPixels { return nil }
        let color = kind == 3
        let bpp = color ? 4 : 1
        var data = [UInt8](repeating: 0, count: w * h * bpp)
        let ok = data.withUnsafeMutableBytes { buf -> Bool in
            let ctx: CGContext?
            if color {
                ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            } else {
                ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            }
            guard let ctx else { return false }
            ctx.setAllowsFontSmoothing(false)
            ctx.setShouldSmoothFonts(false)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelQuantizeFonts(false)
            ctx.setAllowsFontSubpixelQuantization(false)
            if !color { ctx.setFillColor(gray: 1, alpha: 1); ctx.setStrokeColor(gray: 1, alpha: 1) }
            ctx.scaleBy(x: scale, y: scale)
            var pos = CGPoint(x: (dx - CGFloat(x0)) / scale, y: -CGFloat(y0) / scale)
            if kind == 1 {
                ctx.setTextDrawingMode(.stroke)
                ctx.setLineWidth(strokePx / scale)
            } else if bold {
                ctx.setTextDrawingMode(.fillStroke)
                ctx.setLineWidth(size / 24)
            } else {
                ctx.setTextDrawingMode(.fill)
            }
            CTFontDrawGlyphs(font, &g, &pos, 1, ctx)
            return true
        }
        guard ok else { return none }
        if blurPx > 0.05 { Self.blurPlanar8(&data, width: w, height: h, sigma: blurPx) }
        guard let (page, uv) = place(data, w: w, h: h, color: color) else {
            overflowed = true
            return nil
        }
        return Entry(page: page, uv: uv, origin: SIMD2(Float(x0), Float(-y1)), size: SIMD2(Float(w), Float(h)))
    }

    /// Three box passes ≈ a Gaussian of σ (the CSS shadow blur / 2, in px).
    static func blurPlanar8(_ data: inout [UInt8], width w: Int, height h: Int, sigma: CGFloat) {
        var k = Int((sqrt(12 * sigma * sigma / 3 + 1)).rounded())
        if k % 2 == 0 { k += 1 }
        guard k >= 3 else { return }
        var tmp = [UInt8](repeating: 0, count: data.count)
        data.withUnsafeMutableBytes { src in
            tmp.withUnsafeMutableBytes { dst in
                var a = vImage_Buffer(data: src.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                var b = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                for i in 0..<3 {
                    if i % 2 == 0 {
                        vImageBoxConvolve_Planar8(&a, &b, nil, 0, 0, UInt32(k), UInt32(k), 0, vImage_Flags(kvImageEdgeExtend))
                    } else {
                        vImageBoxConvolve_Planar8(&b, &a, nil, 0, 0, UInt32(k), UInt32(k), 0, vImage_Flags(kvImageEdgeExtend))
                    }
                }
            }
        }
        data = tmp   // three passes: a→b, b→a, a→b
    }

    // MARK: packing

    private func newPage(color: Bool) -> Int? {
        let count = pageIsColor.filter { $0 == color }.count
        guard count < (color ? Self.maxColorPages : Self.maxGrayPages), pages.count < 8 else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: color ? .rgba8Unorm : .r8Unorm,
                                                         width: Self.pageSize, height: Self.pageSize, mipmapped: false)
        d.usage = .shaderRead
        #if os(macOS)
        d.storageMode = .managed
        #else
        d.storageMode = .shared
        #endif
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        t.label = color ? "hydra.atlas.color" : "hydra.atlas.gray"
        let bpp = color ? 4 : 1
        let zero = [UInt8](repeating: 0, count: Self.pageSize * Self.pageSize * bpp)
        t.replace(region: MTLRegionMake2D(0, 0, Self.pageSize, Self.pageSize), mipmapLevel: 0,
                  withBytes: zero, bytesPerRow: Self.pageSize * bpp)
        pages.append(t); pageIsColor.append(color); shelves.append((1, 1, 0))
        bytes += Self.pageSize * Self.pageSize * bpp
        return pages.count - 1
    }

    private func place(_ data: [UInt8], w: Int, h: Int, color: Bool) -> (Int, SIMD4<Float>)? {
        let dim = Self.pageSize
        func tryPage(_ i: Int) -> SIMD4<Float>? {
            var s = shelves[i]
            if s.x + w + 1 > dim { s = (1, s.y + s.h + 1, 0) }
            if s.y + h + 1 > dim { return nil }
            let bpp = color ? 4 : 1
            data.withUnsafeBytes {
                pages[i].replace(region: MTLRegionMake2D(s.x, s.y, w, h), mipmapLevel: 0,
                                 withBytes: $0.baseAddress!, bytesPerRow: w * bpp)
            }
            let f = Float(dim)
            let uv = SIMD4(Float(s.x) / f, Float(s.y) / f, Float(s.x + w) / f, Float(s.y + h) / f)
            s.x += w + 1
            s.h = max(s.h, h)
            shelves[i] = s
            return uv
        }
        for i in pages.indices.reversed() where pageIsColor[i] == color {
            if let uv = tryPage(i) { return (i, uv) }
        }
        guard let i = newPage(color: color), let uv = tryPage(i) else { return nil }
        return (i, uv)
    }
}
