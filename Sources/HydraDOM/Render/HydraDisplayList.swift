import Foundation
import CoreGraphics
#if canImport(CoreText)
import CoreText
#endif

// MARK: - HydraDOM v2 display list (phase 1, 2026-09-30)
//
// A flat, backend-agnostic list of draw commands for one laid-out document:
// document coordinates (CSS px = points, y down, origin at the top-left of the
// initial containing block), stacking order already resolved (commands paint
// in list order, later on top), colours in sRGB with straight alpha.
//
// Producers: `HydraDisplayListBuilder` (a read-only walk of the layout output
// the UIKit renderer consumes). Consumers: `HydraCGPainter` (CoreGraphics; the
// phone's CPU path and the future Apple Watch backend) and the Metal backend.
// The contract is `DISPLAY_LIST.md` next to this file — every command there
// names the CSS rule it comes from. Keep this file free of UIKit/Metal imports.

/// One display list = one paint of one document.
nonisolated struct HydraDisplayList: Codable {
    /// Bumped on any incompatible change to the command payloads.
    static let formatVersion = 1

    var version: Int = HydraDisplayList.formatVersion
    /// Monotonic per model; lets a backend skip re-uploading an unchanged list.
    var generation: Int = 0
    /// The layout viewport (ICB) size.
    var viewport: HydraSize = .zero
    /// Size of the document's scrollable area (≥ viewport).
    var documentSize: HydraSize = .zero
    /// The canvas background (the root/body background colour propagated to the
    /// canvas, CSS Backgrounds 3 §2.11.2); fills the whole canvas before command 0.
    var canvasColor: HydraColor = .white
    var fonts: [HydraFontFace] = []
    var images: [HydraImageEntry] = []
    var commands: [HydraCommand] = []
    /// Debug: base URL of the page.
    var url: String?

    // MARK: Serialization

    /// Compact binary form (binary property list of the Codable model).
    func encodedBinary() throws -> Data {
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        return try enc.encode(self)
    }

    static func decode(binary data: Data) throws -> HydraDisplayList {
        try PropertyListDecoder().decode(HydraDisplayList.self, from: data)
    }

    /// Human-readable JSON (debug dumps, `HYDRADOM_DUMP=1`).
    func encodedJSON(pretty: Bool = false) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try enc.encode(self)
    }

    static func decode(json data: Data) throws -> HydraDisplayList {
        try JSONDecoder().decode(HydraDisplayList.self, from: data)
    }
}

// MARK: - Geometry primitives (encoded as flat arrays)

nonisolated struct HydraPoint: Codable, Hashable {
    var x: Float
    var y: Float
    static let zero = HydraPoint(x: 0, y: 0)
    init(x: Float, y: Float) { self.x = x; self.y = y }
    init(_ p: CGPoint) { x = Float(p.x); y = Float(p.y) }
    var cg: CGPoint { CGPoint(x: CGFloat(x), y: CGFloat(y)) }
    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer(); try c.encode(x); try c.encode(y)
    }
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer(); x = try c.decode(Float.self); y = try c.decode(Float.self)
    }
}

nonisolated struct HydraSize: Codable, Hashable {
    var w: Float
    var h: Float
    static let zero = HydraSize(w: 0, h: 0)
    init(w: Float, h: Float) { self.w = w; self.h = h }
    init(_ s: CGSize) { w = Float(s.width); h = Float(s.height) }
    var cg: CGSize { CGSize(width: CGFloat(w), height: CGFloat(h)) }
    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer(); try c.encode(w); try c.encode(h)
    }
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer(); w = try c.decode(Float.self); h = try c.decode(Float.self)
    }
}

nonisolated struct HydraRect: Codable, Hashable {
    var x: Float
    var y: Float
    var w: Float
    var h: Float
    static let zero = HydraRect(x: 0, y: 0, w: 0, h: 0)
    init(x: Float, y: Float, w: Float, h: Float) { self.x = x; self.y = y; self.w = w; self.h = h }
    init(_ r: CGRect) {
        x = Float(r.minX); y = Float(r.minY); w = Float(r.width); h = Float(r.height)
    }
    var cg: CGRect { CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h)) }
    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(x); try c.encode(y); try c.encode(w); try c.encode(h)
    }
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        x = try c.decode(Float.self); y = try c.decode(Float.self)
        w = try c.decode(Float.self); h = try c.decode(Float.self)
    }
}

/// Per-corner elliptical radii, already *used* values (CSS Backgrounds 3
/// §5.5: percentages resolved, overlapping curves scaled down). Encoded as
/// `[tlW, tlH, trW, trH, brW, brH, blW, blH]`.
nonisolated struct HydraCornerRadii: Codable, Hashable {
    var topLeft: HydraSize
    var topRight: HydraSize
    var bottomRight: HydraSize
    var bottomLeft: HydraSize
    static let zero = HydraCornerRadii(topLeft: .zero, topRight: .zero, bottomRight: .zero, bottomLeft: .zero)
    init(topLeft: HydraSize, topRight: HydraSize, bottomRight: HydraSize, bottomLeft: HydraSize) {
        self.topLeft = topLeft; self.topRight = topRight; self.bottomRight = bottomRight; self.bottomLeft = bottomLeft
    }
    var isZero: Bool {
        [topLeft, topRight, bottomRight, bottomLeft].allSatisfy { $0.w <= 0 || $0.h <= 0 }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        for s in [topLeft, topRight, bottomRight, bottomLeft] { try c.encode(s.w); try c.encode(s.h) }
    }
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        func s() throws -> HydraSize { HydraSize(w: try c.decode(Float.self), h: try c.decode(Float.self)) }
        topLeft = try s(); topRight = try s(); bottomRight = try s(); bottomLeft = try s()
    }
}

nonisolated struct HydraRoundedRect: Codable, Hashable {
    var rect: HydraRect
    /// nil = square corners.
    var radii: HydraCornerRadii?
}

/// sRGB, straight (unpremultiplied) alpha, components 0...1. Encoded `[r,g,b,a]`.
nonisolated struct HydraColor: Codable, Hashable {
    var r: Float
    var g: Float
    var b: Float
    var a: Float
    static let white = HydraColor(r: 1, g: 1, b: 1, a: 1)
    static let black = HydraColor(r: 0, g: 0, b: 0, a: 1)
    static let clear = HydraColor(r: 0, g: 0, b: 0, a: 0)
    init(r: Float, g: Float, b: Float, a: Float) { self.r = r; self.g = g; self.b = b; self.a = a }
    var isTransparent: Bool { a <= 0 }
    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(r); try c.encode(g); try c.encode(b); try c.encode(a)
    }
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        r = try c.decode(Float.self); g = try c.decode(Float.self)
        b = try c.decode(Float.self); a = try c.decode(Float.self)
    }
}

/// A 4×4 matrix in Core Animation's convention (row vectors: p' = p · M,
/// translation in m41/m42/m43), mapping a layer's content (document)
/// coordinates to the coordinates of the enclosing layer. A 2D affine
/// `(a b c d tx ty)` is `m11=a m12=b m21=c m22=d m41=tx m42=ty`. Encoded as the
/// 16 values `m11 m12 … m44`, row by row.
nonisolated struct HydraTransform: Codable, Hashable {
    var m: [Float]
    static let identity = HydraTransform(m: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1])
    init(m: [Float]) { self.m = m.count == 16 ? m : HydraTransform.identity.m }
    init(affine t: CGAffineTransform) {
        m = [Float(t.a), Float(t.b), 0, 0, Float(t.c), Float(t.d), 0, 0, 0, 0, 1, 0, Float(t.tx), Float(t.ty), 0, 1]
    }
    var isIdentity: Bool { m == HydraTransform.identity.m }
    /// True when the matrix is a 2D affine (no z, no perspective).
    var isAffine: Bool {
        m[2] == 0 && m[3] == 0 && m[6] == 0 && m[7] == 0 && m[8] == 0 && m[9] == 0
            && m[10] == 1 && m[11] == 0 && m[14] == 0 && m[15] == 1
    }
    /// The 2D affine part (exact when `isAffine`; otherwise the z = 0 plane
    /// projected without perspective).
    var affine: CGAffineTransform {
        CGAffineTransform(a: CGFloat(m[0]), b: CGFloat(m[1]), c: CGFloat(m[4]), d: CGFloat(m[5]),
                          tx: CGFloat(m[12]), ty: CGFloat(m[13]))
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        for v in m { try c.encode(v) }
    }
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        var out: [Float] = []
        while !c.isAtEnd { out.append(try c.decode(Float.self)) }
        m = out.count == 16 ? out : HydraTransform.identity.m
    }
}

/// A vector path: `ops` (one byte per segment) consuming points from `pts`
/// (flat `x,y` pairs): 0 moveTo(1 pt) · 1 lineTo(1) · 2 quadTo(2: control, end)
/// · 3 cubicTo(3: c1, c2, end) · 4 close(0).
nonisolated struct HydraPath: Codable, Hashable {
    var ops: [UInt8] = []
    var pts: [Float] = []

    enum Op: UInt8 { case move = 0, line = 1, quad = 2, cubic = 3, close = 4 }

    init() {}

    init(_ path: CGPath) {
        var ops: [UInt8] = []
        var pts: [Float] = []
        path.applyWithBlock { el in
            let e = el.pointee
            func add(_ n: Int) { for i in 0..<n { pts.append(Float(e.points[i].x)); pts.append(Float(e.points[i].y)) } }
            switch e.type {
            case .moveToPoint: ops.append(Op.move.rawValue); add(1)
            case .addLineToPoint: ops.append(Op.line.rawValue); add(1)
            case .addQuadCurveToPoint: ops.append(Op.quad.rawValue); add(2)
            case .addCurveToPoint: ops.append(Op.cubic.rawValue); add(3)
            case .closeSubpath: ops.append(Op.close.rawValue)
            @unknown default: break
            }
        }
        self.ops = ops
        self.pts = pts
    }

    var isEmpty: Bool { ops.isEmpty }

    var cgPath: CGPath {
        let p = CGMutablePath()
        var i = 0
        func pt() -> CGPoint {
            defer { i += 2 }
            return i + 1 < pts.count ? CGPoint(x: CGFloat(pts[i]), y: CGFloat(pts[i + 1])) : .zero
        }
        for op in ops {
            switch Op(rawValue: op) {
            case .move: p.move(to: pt())
            case .line: if p.isEmpty { p.move(to: pt()) } else { p.addLine(to: pt()) }
            case .quad: let c = pt(); let e = pt(); p.addQuadCurve(to: e, control: c)
            case .cubic: let c1 = pt(); let c2 = pt(); let e = pt(); p.addCurve(to: e, control1: c1, control2: c2)
            case .close: p.closeSubpath()
            case .none: break
            }
        }
        return p
    }
}

// MARK: - Resource tables

/// A font face used by glyph runs. In process the painter uses the exact
/// `CTFont` from `HydraResources`; out of process (snapshot, watch) a backend
/// re-creates it from `postScriptName` (system / registered web font) or `url`.
nonisolated struct HydraFontFace: Codable, Equatable {
    var id: Int
    var postScriptName: String
    var family: String
    /// CSS weight 1...1000 (the face's, not the requested one).
    var weight: Float
    var italic: Bool
    /// Variation axis values (`'wght' 650` …) applied to the face, tag → value.
    var variations: [String: Float]?
    /// The `@font-face` source this face was loaded from (web fonts only).
    var url: String?
}

/// An image the list draws: an `<img>`/`<picture>` bitmap, a CSS `url()`
/// background / mask / list-style / content image, a canvas or video frame.
nonisolated struct HydraImageEntry: Codable, Equatable {
    enum Kind: String, Codable { case image, canvas, video, svgImage }
    var id: Int
    var kind: Kind = .image
    /// Absolute URL (images), or nil for a canvas/video bitmap.
    var url: String?
    /// Bitmap size in pixels (0×0 while not decoded yet).
    var pixelWidth: Int = 0
    var pixelHeight: Int = 0
    /// Natural size in CSS px (pixels / image density).
    var naturalSize: HydraSize = .zero
    /// True when the bitmap is in `HydraResources.images[id]` at list time.
    var decoded: Bool = false
    /// The DOM node owning a canvas/video bitmap (UUID string).
    var nodeID: String?
}

/// In-process resources the serialized list refers to by id: decoded bitmaps
/// and the exact CoreText fonts the layout shaped with. Not serialized.
/// Immutable after the builder publishes the list (safe to read off-main).
nonisolated final class HydraResources {
    var images: [Int: CGImage] = [:]
    #if canImport(CoreText)
    var fonts: [Int: CTFont] = [:]
    #endif
    init() {}
}

// MARK: - Commands

/// Painting of a solid colour, a gradient or an image, used by SVG fills and
/// strokes and by text whose glyphs show a background (`background-clip: text`).
nonisolated enum HydraPaint: Codable, Hashable {
    case color(HydraColor)
    case gradient(HydraGradient)

    private enum K: String, CodingKey { case color, gradient }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        switch self {
        case .color(let v): try c.encode(v, forKey: .color)
        case .gradient(let v): try c.encode(v, forKey: .gradient)
        }
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        if let v = try c.decodeIfPresent(HydraColor.self, forKey: .color) { self = .color(v); return }
        self = .gradient(try c.decode(HydraGradient.self, forKey: .gradient))
    }
}

/// CSS `mix-blend-mode` / `background-blend-mode` (Compositing 1 §5.3).
nonisolated enum HydraBlendMode: String, Codable {
    case normal, multiply, screen, overlay, darken, lighten, colorDodge, colorBurn, hardLight, softLight
    case difference, exclusion, hue, saturation, color, luminosity, plusLighter, plusDarker
}

/// Clip of a layer, in the layer's content coordinates (it moves with the
/// layer's `transform`).
nonisolated enum HydraClip: Codable, Hashable {
    case rect(HydraRect)
    case roundedRect(HydraRoundedRect)
    /// `clip-path` / an SVG clip: the path, filled with the non-zero rule
    /// unless `evenOdd`.
    case path(HydraPath, evenOdd: Bool)
    /// `background-clip: text`: the union of these glyph runs' outlines.
    case glyphs([HydraGlyphRun])

    private enum K: String, CodingKey { case rect, roundedRect, path, evenOdd, glyphs }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        switch self {
        case .rect(let r): try c.encode(r, forKey: .rect)
        case .roundedRect(let r): try c.encode(r, forKey: .roundedRect)
        case .path(let p, let eo): try c.encode(p, forKey: .path); if eo { try c.encode(eo, forKey: .evenOdd) }
        case .glyphs(let g): try c.encode(g, forKey: .glyphs)
        }
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        if let r = try c.decodeIfPresent(HydraRect.self, forKey: .rect) { self = .rect(r); return }
        if let r = try c.decodeIfPresent(HydraRoundedRect.self, forKey: .roundedRect) { self = .roundedRect(r); return }
        if let p = try c.decodeIfPresent(HydraPath.self, forKey: .path) {
            self = .path(p, evenOdd: try c.decodeIfPresent(Bool.self, forKey: .evenOdd) ?? false); return
        }
        self = .glyphs(try c.decode([HydraGlyphRun].self, forKey: .glyphs))
    }
}

/// One CSS filter function (Filter Effects 1 §5); amounts as CSS numbers
/// (1 = 100 %), `hueRotate` in degrees, lengths in px.
nonisolated enum HydraFilter: Codable, Hashable {
    case blur(Float)
    case brightness(Float)
    case contrast(Float)
    case grayscale(Float)
    case hueRotate(Float)
    case invert(Float)
    case opacity(Float)
    case saturate(Float)
    case sepia(Float)
    case dropShadow(offset: HydraPoint, blur: Float, color: HydraColor)

    private enum K: String, CodingKey { case op, v, offset, blur, color }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        switch self {
        case .blur(let v): try c.encode("blur", forKey: .op); try c.encode(v, forKey: .v)
        case .brightness(let v): try c.encode("brightness", forKey: .op); try c.encode(v, forKey: .v)
        case .contrast(let v): try c.encode("contrast", forKey: .op); try c.encode(v, forKey: .v)
        case .grayscale(let v): try c.encode("grayscale", forKey: .op); try c.encode(v, forKey: .v)
        case .hueRotate(let v): try c.encode("hueRotate", forKey: .op); try c.encode(v, forKey: .v)
        case .invert(let v): try c.encode("invert", forKey: .op); try c.encode(v, forKey: .v)
        case .opacity(let v): try c.encode("opacity", forKey: .op); try c.encode(v, forKey: .v)
        case .saturate(let v): try c.encode("saturate", forKey: .op); try c.encode(v, forKey: .v)
        case .sepia(let v): try c.encode("sepia", forKey: .op); try c.encode(v, forKey: .v)
        case .dropShadow(let o, let b, let col):
            try c.encode("dropShadow", forKey: .op); try c.encode(o, forKey: .offset)
            try c.encode(b, forKey: .blur); try c.encode(col, forKey: .color)
        }
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        let op = try c.decode(String.self, forKey: .op)
        func v() throws -> Float { try c.decode(Float.self, forKey: .v) }
        switch op {
        case "blur": self = .blur(try v())
        case "brightness": self = .brightness(try v())
        case "contrast": self = .contrast(try v())
        case "grayscale": self = .grayscale(try v())
        case "hueRotate": self = .hueRotate(try v())
        case "invert": self = .invert(try v())
        case "opacity": self = .opacity(try v())
        case "saturate": self = .saturate(try v())
        case "sepia": self = .sepia(try v())
        default:
            self = .dropShadow(offset: try c.decode(HydraPoint.self, forKey: .offset),
                               blur: try c.decode(Float.self, forKey: .blur),
                               color: try c.decode(HydraColor.self, forKey: .color))
        }
    }
}

/// How one background/mask image layer repeats over its painting area
/// (Backgrounds 3 §3.4–3.9, already resolved): tiles of `tile.size` start at
/// `tile.origin` and step by `tile.size + spacing` on each repeating axis,
/// in both directions, until they cover `area`; nothing paints outside `area`.
nonisolated struct HydraTiling: Codable, Hashable {
    /// The painting area (`background-clip` box), possibly rounded.
    var area: HydraRoundedRect
    /// The first tile (position + used `background-size`, after `round`).
    var tile: HydraRect
    var repeatX: Bool
    var repeatY: Bool
    /// Extra gap between tiles (`space`); zero otherwise.
    var spacing: HydraSize = .zero
}

/// A CSS gradient image (Images 3 §3), geometry resolved against its tile:
/// all points are in the coordinates of `HydraTiling.tile` (0,0 = tile origin).
nonisolated struct HydraGradient: Codable, Hashable {
    enum Kind: String, Codable { case linear, radial, conic }
    struct Stop: Codable, Hashable {
        /// Position along the gradient line / ray (0 = start, 1 = end); may lie
        /// outside 0...1 for repeating gradients. Hints already expanded.
        var offset: Float
        var color: HydraColor
    }
    var kind: Kind
    var repeating: Bool = false
    /// Interpolated in premultiplied sRGB (the CSS default).
    var stops: [Stop]
    /// linear: gradient line start / end. radial: `start` = centre.
    /// conic: `start` = centre.
    var start: HydraPoint
    var end: HydraPoint = .zero
    /// radial: ending-shape radii (ellipse) — the 1.0 stop.
    var radius: HydraSize?
    /// conic: `from` angle in degrees (0 = up, clockwise).
    var startAngle: Float?
}

/// `text-shadow` / decoration shadow (TD3 §5): offset, blur radius (CSS:
/// Gaussian σ = blur / 2), colour.
nonisolated struct HydraShadow: Codable, Hashable {
    var offset: HydraPoint
    var blur: Float
    var color: HydraColor
}

/// A run of positioned glyphs in one font, already shaped by CoreText with
/// the layout's attributes (`InlineTextPainter` / `CoreTextMeasurer`).
nonisolated struct HydraGlyphRun: Codable, Hashable {
    var fontID: Int
    /// Point size the glyphs are drawn at.
    var size: Float
    /// Synthetic bold (`font-synthesis-weight`): stroke the outline by size/24 extra.
    var syntheticBold: Bool?
    /// Synthetic oblique (`font-synthesis-style`): horizontal skew, tan(angle).
    var skew: Float?
    /// Baseline origin of glyph 0's pen position, document coordinates.
    var origin: HydraPoint
    var glyphs: [UInt16]
    /// Per glyph: pen position relative to `origin`, x right / **y down**
    /// (document direction). Encoded flat `[x0, y0, x1, y1, …]`.
    var positions: [Float]
    /// Fill (`-webkit-text-fill-color`); `nil` = not filled (stroke only / clip).
    var fill: HydraColor?
    /// `-webkit-text-stroke`: width in px (centred on the outline), colour.
    var strokeWidth: Float?
    var strokeColor: HydraColor?
    /// `text-shadow`, painted under the glyphs, last listed first.
    var shadows: [HydraShadow]?
    /// Colour bitmap glyphs (emoji: sbix / COLR); draw through the font engine.
    var hasColorGlyphs: Bool?
    /// Where the glyphs' characters come from (text selection, `HydraTextSelection.swift`); backends ignore it.
    /// nil = clip runs, generated text with no node, `HYDRADOM_TEXT_SELECTION_LEGACY=1`.
    var text: HydraGlyphText? = nil
}

/// A glyph run's characters (text selection): the text node, the run's piece of the node's formatter text
/// (collapsed white space, `text-transform` applied: `InlineTextSource`) and where each glyph's character is.
nonisolated struct HydraGlyphText: Codable, Hashable {
    /// The text node's id (`Output.textNodes` holds the node).
    var node: String
    /// Index in the node's formatter text of the run's first character.
    var start: Int32
    /// The run's characters (UTF-16 count = the run's string length).
    var chars: String
    /// Per glyph: its character index from `start`.
    var indices: [Int32]
    /// The run's advance width (its right edge = origin.x + positions[0] + width).
    var width: Float
    var ascent: Float
    var descent: Float
    /// `user-select: none` in force: false (nil = selectable).
    var selectable: Bool? = nil
}

/// A text decoration line (TD3 §2, TD4 §4), WebKit's geometry already applied.
nonisolated struct HydraDecoration: Codable, Hashable {
    enum Style: String, Codable { case solid, double, dotted, dashed, wavy }
    var color: HydraColor
    /// solid/double: filled rects (double = two rects).
    var rects: [HydraRect]?
    /// dotted/dashed/wavy: a stroked path (butt caps) with this width and dash.
    var path: HydraPath?
    var strokeWidth: Float?
    var dash: [Float]?
    /// `text-decoration-skip-ink: auto`: the line is drawn only inside these rects.
    var clipRects: [HydraRect]?
    var shadows: [HydraShadow]?
}

nonisolated enum HydraBorderStyle: String, Codable {
    case none, hidden, solid, dotted, dashed, double, groove, ridge, inset, outset
}

nonisolated struct HydraBorder: Codable, Hashable {
    /// The border box.
    var rect: HydraRect
    var radii: HydraCornerRadii?
    /// top, right, bottom, left.
    var widths: [Float]
    var styles: [HydraBorderStyle]
    var colors: [HydraColor]
}

nonisolated struct HydraBoxShadow: Codable, Hashable {
    /// Outer: the border box (the shadow is never painted inside it).
    /// Inset: the padding box (the shadow is painted only inside it).
    var box: HydraRoundedRect
    var offset: HydraPoint
    /// CSS blur radius; Gaussian σ = blur / 2.
    var blur: Float
    var spread: Float
    var color: HydraColor
    var inset: Bool
}

nonisolated struct HydraImageDraw: Codable, Hashable {
    var imageID: Int
    /// Source rect in image pixels; nil = the whole image.
    var src: HydraRect?
    /// Destination of the whole (source) image, document coordinates. With
    /// `tiling`, this is the first tile (== tiling.tile).
    var dest: HydraRect
    var tiling: HydraTiling?
    /// Clip (the content box for `object-fit`, rounded for `border-radius`).
    var clip: HydraRoundedRect?
    /// `image-rendering`: smooth (default) / pixelated / crispEdges.
    var rendering: String?
    /// `object-fit` / `background-blend-mode` (informational / blend of the layer).
    var objectFit: String?
    var blend: HydraBlendMode?
    var opacity: Float?
}

nonisolated struct HydraGradientDraw: Codable, Hashable {
    var gradient: HydraGradient
    var tiling: HydraTiling
    var blend: HydraBlendMode?
}

nonisolated struct HydraOutline: Codable, Hashable {
    /// The border box the outline surrounds.
    var rect: HydraRect
    var radii: HydraCornerRadii?
    var width: Float
    var offset: Float
    var style: HydraBorderStyle
    var color: HydraColor
}

/// One shape of an SVG (SVG 2 §8–§13), already in document coordinates
/// through `transform`.
nonisolated struct HydraVectorItem: Codable, Hashable {
    var path: HydraPath
    var transform: HydraTransform?
    var fill: HydraPaint?
    var fillEvenOdd: Bool?
    var stroke: HydraPaint?
    var strokeWidth: Float?
    /// butt / round / square; miter / round / bevel.
    var lineCap: String?
    var lineJoin: String?
    var miterLimit: Float?
    var dash: [Float]?
    var dashPhase: Float?
    /// `opacity` × `fill-opacity` / `stroke-opacity` are folded into the paints;
    /// this is the group opacity of the shape.
    var opacity: Float?
}

nonisolated struct HydraVectorGraphic: Codable, Hashable {
    var nodeID: String?
    /// The `<svg>` viewport (content box), document coordinates; content is clipped to it.
    var viewport: HydraRect
    var items: [HydraVectorItem]
}

nonisolated struct HydraReplacedDraw: Codable, Hashable {
    var nodeID: String
    /// Bitmap of the current frame in the image table (nil until one exists).
    var imageID: Int?
    var rect: HydraRect
    var clip: HydraRoundedRect?
}

nonisolated struct HydraLayer: Codable, Hashable {
    var nodeID: String?
    /// The element's border box (rounded): the region `backdrop-filter` reads
    /// and the natural bounds of an offscreen surface. Optional.
    var bounds: HydraRoundedRect?
    var opacity: Float = 1
    var blend: HydraBlendMode?
    var transform: HydraTransform?
    var clip: HydraClip?
    var filters: [HydraFilter]?
    var backdropFilters: [HydraFilter]?
    /// `mask-image` (Masking 1 §7), alpha mode: the layer is multiplied by the
    /// mask's alpha.
    var mask: HydraMask?
    /// `backface-visibility: hidden`.
    var backfaceHidden: Bool?
    /// `position: fixed`: the content is in **viewport** coordinates and does not
    /// scroll with the document (or any scroller).
    var fixed: Bool?
    /// Stacking-context isolation (`isolation: isolate`, opacity, filters …):
    /// blends inside never reach the backdrop.
    var isolate: Bool?
    /// `position: sticky` (Position 3 §3.4): the layer's content is translated per
    /// frame by `HydraSticky.offset(scroll:)` of its scrollport's scroll offset (the
    /// document's, or scroller `scrollerID`'s). Phase 3, 2026-10-01.
    var sticky: HydraSticky?

    /// A layer that only clips and/or transforms needs no offscreen surface.
    var needsOffscreen: Bool {
        opacity < 1 || (blend.map { $0 != .normal } ?? false) || !(filters ?? []).isEmpty
            || !(backdropFilters ?? []).isEmpty || mask != nil
    }
}

/// A sticky box's constraint (the layout's `LayoutStickyConstraint`, document
/// coordinates at scroll offset 0). The commands of the layer are laid out at the
/// stuck position for scroll 0 (`layoutOffset` already applied); a painter moves
/// them by `offset(scroll:) − layoutOffset`.
nonisolated struct HydraSticky: Codable, Hashable {
    /// The box's normal-flow border box.
    var flowRect: HydraRect
    /// Where the border box may move (containing block content box minus margins).
    var limitRect: HydraRect
    /// The sticky view rectangle at scroll 0 (the scrollport, or the viewport).
    var scrollportRect: HydraRect
    var top: Float?
    var right: Float?
    var bottom: Float?
    var left: Float?
    var layoutOffset: HydraSize
    /// The scroller whose scrollport it is (node id); nil = the viewport / document.
    var scrollerID: String?

    /// WebKit `StickyPositionViewportConstraints::computeStickyOffset`.
    func offset(scroll: CGPoint) -> CGSize {
        let port = scrollportRect.cg.offsetBy(dx: scroll.x, dy: scroll.y)
        let box = flowRect.cg, limit = limitRect.cg
        var dx: CGFloat = 0, dy: CGFloat = 0
        if let right {
            var d = min(0, port.maxX - CGFloat(right) - box.maxX)
            let available = min(0, limit.minX - box.minX)
            if d < available { d = available }
            dx += d
        }
        if let left {
            var d = max(0, port.minX + CGFloat(left) - box.minX)
            let available = max(0, limit.maxX - box.maxX)
            if d > available { d = available }
            dx += d
        }
        if let bottom {
            var d = min(0, port.maxY - CGFloat(bottom) - box.maxY)
            let available = min(0, limit.minY - box.minY)
            if d < available { d = available }
            dy += d
        }
        if let top {
            var d = max(0, port.minY + CGFloat(top) - box.minY)
            let available = max(0, limit.maxY - box.maxY)
            if d > available { d = available }
            dy += d
        }
        return CGSize(width: dx, height: dy)
    }

    /// The translation to apply to the layer's commands at `scroll`.
    func translation(scroll: CGPoint) -> CGSize {
        let o = offset(scroll: scroll)
        return CGSize(width: o.width - CGFloat(layoutOffset.w), height: o.height - CGFloat(layoutOffset.h))
    }
}

nonisolated struct HydraMask: Codable, Hashable {
    enum Source: Codable, Hashable {
        case image(Int)
        case gradient(HydraGradient)
        private enum K: String, CodingKey { case image, gradient }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: K.self)
            switch self {
            case .image(let i): try c.encode(i, forKey: .image)
            case .gradient(let g): try c.encode(g, forKey: .gradient)
            }
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: K.self)
            if let i = try c.decodeIfPresent(Int.self, forKey: .image) { self = .image(i); return }
            self = .gradient(try c.decode(HydraGradient.self, forKey: .gradient))
        }
    }
    var source: Source
    var tiling: HydraTiling
    var luminance: Bool?
}

nonisolated struct HydraScroller: Codable, Hashable {
    var nodeID: String
    /// The scrollport (padding box) in document coordinates; content is clipped to it.
    var frame: HydraRoundedRect
    /// Scrollable overflow size; content commands are laid out at offset 0.
    var contentSize: HydraSize
    /// The scroll position at list time (`scrollLeft`, `scrollTop`).
    var offset: HydraPoint
}

nonisolated struct HydraHitRegion: Codable, Hashable {
    var nodeID: String
    var rect: HydraRect
    /// Resolved absolute URL when the region is (inside) a link.
    var href: String?
}

/// One draw command. Encoded `{"op": <name>, "d": <payload>}`.
nonisolated enum HydraCommand: Codable, Hashable {
    case beginLayer(HydraLayer)
    case endLayer
    case fillRect(rect: HydraRect, color: HydraColor, radii: HydraCornerRadii?)
    case strokeBorder(HydraBorder)
    case boxShadow(HydraBoxShadow)
    case gradient(HydraGradientDraw)
    case image(HydraImageDraw)
    case glyphRun(HydraGlyphRun)
    case decoration(HydraDecoration)
    case outline(HydraOutline)
    case svg(HydraVectorGraphic)
    case canvas(HydraReplacedDraw)
    case video(HydraReplacedDraw)
    case beginScroller(HydraScroller)
    case endScroller
    case hitRegion(HydraHitRegion)

    var opName: String {
        switch self {
        case .beginLayer: return "beginLayer"
        case .endLayer: return "endLayer"
        case .fillRect: return "fillRect"
        case .strokeBorder: return "strokeBorder"
        case .boxShadow: return "boxShadow"
        case .gradient: return "gradient"
        case .image: return "image"
        case .glyphRun: return "glyphRun"
        case .decoration: return "decoration"
        case .outline: return "outline"
        case .svg: return "svg"
        case .canvas: return "canvas"
        case .video: return "video"
        case .beginScroller: return "beginScroller"
        case .endScroller: return "endScroller"
        case .hitRegion: return "hitRegion"
        }
    }

    private struct FillRect: Codable { var rect: HydraRect; var color: HydraColor; var radii: HydraCornerRadii? }
    private enum K: String, CodingKey { case op, d }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        try c.encode(opName, forKey: .op)
        switch self {
        case .beginLayer(let v): try c.encode(v, forKey: .d)
        case .endLayer, .endScroller: break
        case .fillRect(let r, let col, let radii): try c.encode(FillRect(rect: r, color: col, radii: radii), forKey: .d)
        case .strokeBorder(let v): try c.encode(v, forKey: .d)
        case .boxShadow(let v): try c.encode(v, forKey: .d)
        case .gradient(let v): try c.encode(v, forKey: .d)
        case .image(let v): try c.encode(v, forKey: .d)
        case .glyphRun(let v): try c.encode(v, forKey: .d)
        case .decoration(let v): try c.encode(v, forKey: .d)
        case .outline(let v): try c.encode(v, forKey: .d)
        case .svg(let v): try c.encode(v, forKey: .d)
        case .canvas(let v): try c.encode(v, forKey: .d)
        case .video(let v): try c.encode(v, forKey: .d)
        case .beginScroller(let v): try c.encode(v, forKey: .d)
        case .hitRegion(let v): try c.encode(v, forKey: .d)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        let op = try c.decode(String.self, forKey: .op)
        switch op {
        case "beginLayer": self = .beginLayer(try c.decode(HydraLayer.self, forKey: .d))
        case "endLayer": self = .endLayer
        case "fillRect":
            let f = try c.decode(FillRect.self, forKey: .d)
            self = .fillRect(rect: f.rect, color: f.color, radii: f.radii)
        case "strokeBorder": self = .strokeBorder(try c.decode(HydraBorder.self, forKey: .d))
        case "boxShadow": self = .boxShadow(try c.decode(HydraBoxShadow.self, forKey: .d))
        case "gradient": self = .gradient(try c.decode(HydraGradientDraw.self, forKey: .d))
        case "image": self = .image(try c.decode(HydraImageDraw.self, forKey: .d))
        case "glyphRun": self = .glyphRun(try c.decode(HydraGlyphRun.self, forKey: .d))
        case "decoration": self = .decoration(try c.decode(HydraDecoration.self, forKey: .d))
        case "outline": self = .outline(try c.decode(HydraOutline.self, forKey: .d))
        case "svg": self = .svg(try c.decode(HydraVectorGraphic.self, forKey: .d))
        case "canvas": self = .canvas(try c.decode(HydraReplacedDraw.self, forKey: .d))
        case "video": self = .video(try c.decode(HydraReplacedDraw.self, forKey: .d))
        case "beginScroller": self = .beginScroller(try c.decode(HydraScroller.self, forKey: .d))
        case "endScroller": self = .endScroller
        case "hitRegion": self = .hitRegion(try c.decode(HydraHitRegion.self, forKey: .d))
        default:
            throw DecodingError.dataCorruptedError(forKey: .op, in: c, debugDescription: "unknown op \(op)")
        }
    }
}

nonisolated extension HydraDisplayList {
    /// Command counts by op (logs, parity reports).
    var opHistogram: [String: Int] {
        var out: [String: Int] = [:]
        for c in commands { out[c.opName, default: 0] += 1 }
        return out
    }
}
