import Foundation
import CoreGraphics
import simd
#if canImport(QuartzCore)
import QuartzCore
#endif

// MARK: - CSS Transforms 1 / 2
//
// One model for `transform`, the individual `translate` / `rotate` / `scale`
// properties, `transform-origin`, `transform-box`, `perspective`,
// `perspective-origin`, `transform-style` and `backface-visibility`, shared by
// the value parser, layout (`computeVisualRects`: `getBoundingClientRect`),
// the renderer (the view's layer transform) and CSSOM serialisation
// (`getComputedStyle(el).transform`).
//
// The function list is kept *as specified* — an ordered list, percentages
// unresolved — because a `translate(50%)` is a percentage of the reference box
// (Transforms 1 §6), which only layout knows. `matrix(referenceBox:)` folds it
// into a 4x4 (§6: multiply left to right).
//
// Matrices are column-vector 4x4s (`CSSMatrix3D`, simd column-major): a point
// maps as `M * (x, y, z, 1)`. The DOMMatrix / `matrix3d()` names map as
// mCR = column C, row R = `s[C-1][R-1]`, which is also `CATransform3D.mCR`.

/// A `<length-percentage>` of a transform: `px + fraction × reference`.
nonisolated public struct CSSTransformLength: Sendable, Hashable {
    public var px: CGFloat
    /// The percentage as a fraction (50 % = 0.5).
    public var fraction: CGFloat

    public init(px: CGFloat = 0, fraction: CGFloat = 0) {
        self.px = px
        self.fraction = fraction
    }

    public static let zero = CSSTransformLength()
    public static let half = CSSTransformLength(fraction: 0.5)

    public func resolve(_ reference: CGFloat) -> CGFloat { px + fraction * reference }
}

// MARK: - 4x4 matrix

nonisolated public struct CSSMatrix3D: Hashable, @unchecked Sendable {
    public var s: simd_double4x4

    public init(_ s: simd_double4x4) { self.s = s }

    public static let identity = CSSMatrix3D(matrix_identity_double4x4)

    /// `matrix3d()` argument order: m11, m12, m13, m14, m21, … m44
    /// (column-major).
    public init(columnMajor v: [Double]) {
        precondition(v.count == 16)
        s = simd_double4x4(columns: (
            SIMD4(v[0], v[1], v[2], v[3]),
            SIMD4(v[4], v[5], v[6], v[7]),
            SIMD4(v[8], v[9], v[10], v[11]),
            SIMD4(v[12], v[13], v[14], v[15])))
    }

    /// `matrix(a, b, c, d, e, f)`.
    public init(a: Double, b: Double, c: Double, d: Double, e: Double, f: Double) {
        self.init(columnMajor: [a, b, 0, 0, c, d, 0, 0, 0, 0, 1, 0, e, f, 0, 1])
    }

    public var columnMajor: [Double] {
        (0..<4).flatMap { c in (0..<4).map { r in s[c][r] } }
    }

    public static func == (l: CSSMatrix3D, r: CSSMatrix3D) -> Bool { l.s == r.s }
    public func hash(into h: inout Hasher) { for v in columnMajor { h.combine(v) } }

    /// Row `r`, column `c` (0-based).
    @inline(__always) public func at(_ r: Int, _ c: Int) -> Double { s[c][r] }

    public static func * (l: CSSMatrix3D, r: CSSMatrix3D) -> CSSMatrix3D { CSSMatrix3D(l.s * r.s) }

    public static func translate(_ x: Double, _ y: Double, _ z: Double = 0) -> CSSMatrix3D {
        var m = matrix_identity_double4x4
        m[3] = SIMD4(x, y, z, 1)
        return CSSMatrix3D(m)
    }

    public static func scale(_ x: Double, _ y: Double, _ z: Double = 1) -> CSSMatrix3D {
        CSSMatrix3D(simd_double4x4(diagonal: SIMD4(x, y, z, 1)))
    }

    /// Transforms 2 §13 `rotate3d()`: a clockwise rotation (y down) by `angle`
    /// radians about the unit vector (x, y, z). A zero vector is the identity.
    public static func rotate(x: Double, y: Double, z: Double, angle: Double) -> CSSMatrix3D {
        let len = (x * x + y * y + z * z).squareRoot()
        guard len > 0, angle != 0 else { return .identity }
        let (x, y, z) = (x / len, y / len, z / len)
        // Exact quarter turns: keep 0 / ±1 exact (sin(π) is 1e-16).
        func snap(_ v: Double) -> Double {
            let r = v.rounded()
            return abs(v - r) < 1e-12 ? r : v
        }
        let sc = snap(sin(angle / 2) * cos(angle / 2)), sq = snap(sin(angle / 2) * sin(angle / 2))
        var m = matrix_identity_double4x4
        m[0][0] = 1 - 2 * (y * y + z * z) * sq
        m[0][1] = 2 * (x * y * sq + z * sc)
        m[0][2] = 2 * (x * z * sq - y * sc)
        m[1][0] = 2 * (x * y * sq - z * sc)
        m[1][1] = 1 - 2 * (x * x + z * z) * sq
        m[1][2] = 2 * (y * z * sq + x * sc)
        m[2][0] = 2 * (x * z * sq + y * sc)
        m[2][1] = 2 * (y * z * sq - x * sc)
        m[2][2] = 1 - 2 * (x * x + y * y) * sq
        return CSSMatrix3D(m)
    }

    /// `skew(ax, ay)` in radians: [[1, tan ax], [tan ay, 1]].
    public static func skew(_ ax: Double, _ ay: Double) -> CSSMatrix3D {
        var m = matrix_identity_double4x4
        m[1][0] = tan(ax)
        m[0][1] = tan(ay)
        return CSSMatrix3D(m)
    }

    /// `perspective(d)`: m34 = −1/d. `nil` (`none`) is the identity.
    public static func perspective(_ d: Double?) -> CSSMatrix3D {
        guard let d else { return .identity }
        var m = matrix_identity_double4x4
        m[2][3] = -1 / max(d, 1)
        return CSSMatrix3D(m)
    }

    /// Transforms 2 §6.1 flattening: z → 0.
    public static let flatten = CSSMatrix3D.scale(1, 1, 0)

    public var isIdentity: Bool { s == matrix_identity_double4x4 }

    /// A 2D matrix (CSSOM `is2D`): serialised as `matrix()`.
    public var is2D: Bool {
        // m13 m14 m23 m24 m31 m32 m34 m43 are 0, m33 and m44 are 1.
        func z(_ r: Int, _ c: Int) -> Bool { abs(at(r, c)) < 1e-12 }
        return z(2, 0) && z(3, 0) && z(2, 1) && z(3, 1) && z(0, 2) && z(1, 2) && z(3, 2) && z(2, 3)
            && abs(at(2, 2) - 1) < 1e-12 && abs(at(3, 3) - 1) < 1e-12
    }

    public var inverse: CSSMatrix3D? {
        let d = simd_determinant(s)
        guard d.isFinite, abs(d) > 1e-12 else { return nil }
        return CSSMatrix3D(s.inverse)
    }

    /// Maps the point (x, y, 0) and divides by w. `nil` behind the viewer.
    public func map(_ x: Double, _ y: Double) -> CGPoint? {
        let v = s * SIMD4(x, y, 0, 1)
        guard v.w > 1e-9 else { return nil }
        return CGPoint(x: v.x / v.w, y: v.y / v.w)
    }

    /// Bounding box of `rect`'s four projected corners (getBoundingClientRect).
    public func bounds(of rect: CGRect) -> CGRect {
        let pts = [(rect.minX, rect.minY), (rect.maxX, rect.minY), (rect.minX, rect.maxY), (rect.maxX, rect.maxY)]
            .compactMap { map(Double($0.0), Double($0.1)) }
        guard let first = pts.first else { return CGRect(origin: rect.origin, size: .zero) }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in pts.dropFirst() {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// The plane-to-plane map of this matrix: points (x, y, 0, 1) in, z of the
    /// result dropped (rows and columns x, y, w). Composing these is exactly
    /// composing the matrices with a flattening between them.
    public var homography: simd_double3x3 {
        simd_double3x3(columns: (
            SIMD3(at(0, 0), at(1, 0), at(3, 0)),
            SIMD3(at(0, 1), at(1, 1), at(3, 1)),
            SIMD3(at(0, 3), at(1, 3), at(3, 3))))
    }

    /// Transforms 2 §6.3: the back face shows when the inverse's m33 is negative.
    public var showsBackface: Bool {
        guard let inv = inverse else { return false }
        return inv.at(2, 2) < 0
    }

    /// CSSOM serialisation: `matrix(a, b, c, d, e, f)` for a 2D matrix, else
    /// `matrix3d(…)` in column-major order.
    public var cssText: String {
        let n = { (v: Double) -> String in Self.cssNumber(abs(v) < 5e-7 ? 0 : v) }
        if is2D {
            return "matrix(\(n(at(0, 0))), \(n(at(1, 0))), \(n(at(0, 1))), \(n(at(1, 1))), \(n(at(0, 3))), \(n(at(1, 3))))"
        }
        return "matrix3d(" + columnMajor.map(n).joined(separator: ", ") + ")"
    }

    /// WebKit's number formatting (same rule as `ComputedStyleSerializer.num`,
    /// which `Style/` may not depend on): integers bare, else 6 significant
    /// digits with trailing zeros trimmed.
    static func cssNumber(_ v: Double) -> String {
        if !v.isFinite { return "0" }
        if abs(v.rounded() - v) < 1e-6 { return String(Int(v.rounded())) }
        var s = String(format: "%.6g", v)
        if s.contains("e") { s = String(format: "%.4f", v) }
        while s.contains("."), s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s == "-0" ? "0" : s
    }

    public var affine: CGAffineTransform {
        CGAffineTransform(a: at(0, 0), b: at(1, 0), c: at(0, 1), d: at(1, 1), tx: at(0, 3), ty: at(1, 3))
    }

    #if canImport(QuartzCore)
    /// `CATransform3D` uses the same mCR names (row vectors, the transpose).
    public var caTransform: CATransform3D {
        var t = CATransform3D()
        t.m11 = at(0, 0); t.m12 = at(1, 0); t.m13 = at(2, 0); t.m14 = at(3, 0)
        t.m21 = at(0, 1); t.m22 = at(1, 1); t.m23 = at(2, 1); t.m24 = at(3, 1)
        t.m31 = at(0, 2); t.m32 = at(1, 2); t.m33 = at(2, 2); t.m34 = at(3, 2)
        t.m41 = at(0, 3); t.m42 = at(1, 3); t.m43 = at(2, 3); t.m44 = at(3, 3)
        return t
    }

    /// A plane-to-plane map as a layer transform that never produces a z:
    /// whatever Core Animation does with z (flattening per layer or not), the
    /// result is the same.
    public static func caTransform(homography h: simd_double3x3) -> CATransform3D {
        var t = CATransform3DIdentity
        t.m11 = h[0][0]; t.m12 = h[0][1]; t.m14 = h[0][2]
        t.m21 = h[1][0]; t.m22 = h[1][1]; t.m24 = h[1][2]
        t.m41 = h[2][0]; t.m42 = h[2][1]; t.m44 = h[2][2]
        return t
    }
    #endif
}

// MARK: - Functions

nonisolated public enum CSSTransformFunction: Sendable, Hashable {
    /// translate/translateX/Y/Z/3d: x, y (percentages of the reference box), z (px).
    case translate(CSSTransformLength, CSSTransformLength, CGFloat)
    case scale(CGFloat, CGFloat, CGFloat)
    /// rotate/rotateX/Y/Z/3d: axis and angle in radians.
    case rotate(x: CGFloat, y: CGFloat, z: CGFloat, angle: CGFloat)
    /// skew/skewX/skewY, radians.
    case skew(CGFloat, CGFloat)
    /// matrix() / matrix3d().
    case matrix(CSSMatrix3D)
    /// perspective(); `nil` = `none`.
    case perspective(CGFloat?)

    public func matrix(reference: CGSize) -> CSSMatrix3D {
        switch self {
        case .translate(let x, let y, let z):
            return .translate(Double(x.resolve(reference.width)), Double(y.resolve(reference.height)), Double(z))
        case .scale(let x, let y, let z):
            return .scale(Double(x), Double(y), Double(z))
        case .rotate(let x, let y, let z, let a):
            return .rotate(x: Double(x), y: Double(y), z: Double(z), angle: Double(a))
        case .skew(let ax, let ay):
            return .skew(Double(ax), Double(ay))
        case .matrix(let m):
            return m
        case .perspective(let d):
            return .perspective(d.map(Double.init))
        }
    }
}

/// The `transform` property: an ordered function list (Transforms 1 §6).
nonisolated public struct CSSTransform: Sendable, Hashable {
    public var functions: [CSSTransformFunction] = []

    public init() {}
    public init(functions: [CSSTransformFunction]) { self.functions = functions }

    /// No function to apply (`none`).
    public var isIdentity: Bool { functions.isEmpty }

    /// The functions multiplied left to right, percentages of `reference`.
    public func matrix(reference: CGSize) -> CSSMatrix3D {
        var m = CSSMatrix3D.identity
        for f in functions { m = m * f.matrix(reference: reference) }
        return m
    }

    // Compatibility view for code written against the old summed model
    // (translate · scale · rotate, percentages as 0): the 2D matrix of the
    // list decomposed into those three. Setting one rebuilds the list.
    private var decomposed: (tx: CGFloat, ty: CGFloat, sx: CGFloat, sy: CGFloat, deg: CGFloat) {
        let m = matrix(reference: .zero)
        let a = m.at(0, 0), b = m.at(1, 0), c = m.at(0, 1), d = m.at(1, 1)
        var rot = atan2(-c, a)
        var sx = (a * a + c * c).squareRoot()
        if a * d - b * c < 0 { sx = -sx; rot = atan2(c, -a) }
        let sy = b * sin(rot) + d * cos(rot)
        return (CGFloat(m.at(0, 3)), CGFloat(m.at(1, 3)), CGFloat(sx), CGFloat(sy), CGFloat(rot * 180 / .pi))
    }
    private mutating func recompose(_ v: (tx: CGFloat, ty: CGFloat, sx: CGFloat, sy: CGFloat, deg: CGFloat)) {
        functions = [.translate(.init(px: v.tx), .init(px: v.ty), 0), .scale(v.sx, v.sy, 1),
                     .rotate(x: 0, y: 0, z: 1, angle: v.deg * .pi / 180)]
    }
    public var translateX: CGFloat {
        get { decomposed.tx }
        set { var v = decomposed; v.tx = newValue; recompose(v) }
    }
    public var translateY: CGFloat {
        get { decomposed.ty }
        set { var v = decomposed; v.ty = newValue; recompose(v) }
    }
    public var scaleX: CGFloat {
        get { decomposed.sx }
        set { var v = decomposed; v.sx = newValue; recompose(v) }
    }
    public var scaleY: CGFloat {
        get { decomposed.sy }
        set { var v = decomposed; v.sy = newValue; recompose(v) }
    }
    public var rotateDegrees: CGFloat {
        get { decomposed.deg }
        set { var v = decomposed; v.deg = newValue; recompose(v) }
    }
}

/// `transform-origin` / `perspective-origin` (Transforms 1 §6.1).
nonisolated public struct CSSTransformOrigin: Sendable, Hashable {
    public var x: CSSTransformLength = .half
    public var y: CSSTransformLength = .half
    /// px (`transform-origin` only).
    public var z: CGFloat = 0

    public init(x: CSSTransformLength = .half, y: CSSTransformLength = .half, z: CGFloat = 0) {
        self.x = x
        self.y = y
        self.z = z
    }

    /// The point in border-box coordinates, `box` being the reference box.
    public func resolve(in box: CGRect) -> (x: Double, y: Double, z: Double) {
        (Double(box.minX + x.resolve(box.width)), Double(box.minY + y.resolve(box.height)), Double(z))
    }
}

/// `transform-box` (Transforms 1 §6.2). For a CSS box `fill-box` is the
/// content box and `stroke-box` / `view-box` the border box.
nonisolated public enum CSSTransformBox: UInt8, Sendable, Hashable {
    case viewBox, borderBox, contentBox, fillBox, strokeBox
}

/// The transform-related properties other than `transform` and
/// `transform-origin` (kept together so `ResolvedStyle` grows by one field).
nonisolated public struct CSSTransformRendering: Sendable, Hashable {
    /// Transforms 2 §5.1 individual properties, 0 or 1 function each.
    public var translate: [CSSTransformFunction] = []
    public var rotate: [CSSTransformFunction] = []
    public var scale: [CSSTransformFunction] = []
    /// `perspective` (`nil` = `none`), px.
    public var perspective: CGFloat? = nil
    public var perspectiveOrigin = CSSTransformOrigin()
    /// `transform-style: preserve-3d` (specified; see `usedPreserve3D`).
    public var preserve3D = false
    /// `backface-visibility: hidden`.
    public var backfaceHidden = false
    public var box: CSSTransformBox = .viewBox

    public init() {}

    public var hasIndividualTransform: Bool { !translate.isEmpty || !rotate.isEmpty || !scale.isEmpty }
}

// MARK: - Style queries

nonisolated extension ResolvedStyle {
    /// Something to apply: a `transform` function or an individual property.
    public var hasAppliedTransform: Bool {
        !transform.functions.isEmpty || transformRendering.hasIndividualTransform
    }

    /// Transforms 2 §6.1: `preserve-3d` is used as `flat` under a grouping
    /// property (overflow other than visible/clip, opacity < 1, filter,
    /// clip-path, mask, isolation, mix-blend-mode).
    public var usedPreserve3D: Bool {
        guard transformRendering.preserve3D else { return false }
        let o = computedOverflow
        if (o.x != .visible && o.x != .clip) || (o.y != .visible && o.y != .clip) { return false }
        if opacity < 1 || hasFilter || clipPath != nil || maskImage != nil || isolationIsolate || mixBlendMode != nil {
            return false
        }
        return true
    }

    /// The reference box (Transforms 1 §6.2) in border-box coordinates.
    public func transformReferenceBox(borderBox size: CGSize) -> CGRect {
        switch transformRendering.box {
        case .contentBox, .fillBox:
            let bt = border.topWidth ?? border.width, br = border.rightWidth ?? border.width
            let bb = border.bottomWidth ?? border.width, bl = border.leftWidth ?? border.width
            return CGRect(x: bl + padding.left, y: bt + padding.top,
                          width: max(0, size.width - bl - br - padding.left - padding.right),
                          height: max(0, size.height - bt - bb - padding.top - padding.bottom))
        case .viewBox, .borderBox, .strokeBox:
            return CGRect(origin: .zero, size: size)
        }
    }

    /// Transforms 2 §6 (the current transformation matrix, local part), in
    /// border-box coordinates: T(origin) · translate · rotate · scale ·
    /// <transform> · T(−origin). `nil` when there is nothing to apply.
    public func transformMatrix(borderBox size: CGSize) -> CSSMatrix3D? {
        guard hasAppliedTransform else { return nil }
        let ref = transformReferenceBox(borderBox: size)
        let o = transformOrigin.resolve(in: ref)
        var m = CSSMatrix3D.translate(o.x, o.y, o.z)
        let r = transformRendering
        for f in r.translate + r.rotate + r.scale { m = m * f.matrix(reference: ref.size) }
        m = m * transform.matrix(reference: ref.size)
        return m * .translate(-o.x, -o.y, -o.z)
    }

    /// Transforms 2 §6.2 `perspective` as applied to this box's children, in
    /// its border-box coordinates: T(p-origin) · perspective(d) · T(−p-origin).
    public func perspectiveMatrix(borderBox size: CGSize) -> CSSMatrix3D? {
        guard let d = transformRendering.perspective else { return nil }
        let ref = transformReferenceBox(borderBox: size)
        let o = transformRendering.perspectiveOrigin.resolve(in: ref)
        return .translate(o.x, o.y) * .perspective(Double(d)) * .translate(-o.x, -o.y)
    }

    /// CSSOM §6.7.2 resolved `transform`: `none`, or the matrix of the
    /// function list (the individual properties and the origin are not part
    /// of it), percentages of the reference box.
    public func computedTransformCSS(borderBox size: CGSize) -> String {
        guard transformIsSet || !transform.functions.isEmpty else { return "none" }
        return transform.matrix(reference: transformReferenceBox(borderBox: size).size).cssText
    }
}

// MARK: - Geometry shared by layout and the renderer

nonisolated enum CSSTransformGeometry {
    /// Transforms 1 §3 "transformable element": not a non-replaced inline box
    /// (nor a box-less / column element).
    static let replacedTags: Set<String> = [
        "img", "video", "canvas", "svg", "input", "select", "textarea", "button", "iframe",
        "object", "embed", "audio", "progress", "meter"
    ]

    static func isTransformable(_ style: ResolvedStyle, tag: String?) -> Bool {
        switch style.computedDisplayCSS {
        case "inline", "ruby":
            return replacedTags.contains(tag?.lowercased() ?? "")
        case "none", "contents", "table-column", "table-column-group":
            return false
        default:
            return true
        }
    }

    /// One box of the chain: its style and untransformed border box (document
    /// coordinates).
    struct Box {
        var style: ResolvedStyle
        var rect: CGRect
        var tag: String?
    }

    /// The box's own matrix in its border-box coordinates (nil = none).
    static func own(_ b: Box) -> CSSMatrix3D? {
        guard isTransformable(b.style, tag: b.tag) else { return nil }
        return b.style.transformMatrix(borderBox: b.rect.size)
    }

    /// child-local → parent-local: parent's perspective · offset · own.
    static func local(_ child: Box, parent: Box?) -> CSSMatrix3D {
        let origin = parent?.rect.origin ?? .zero
        var m = CSSMatrix3D.translate(Double(child.rect.minX - origin.x), Double(child.rect.minY - origin.y))
        if let o = own(child) { m = m * o }
        if let p = parent, let pp = p.style.perspectiveMatrix(borderBox: p.rect.size) { m = pp * m }
        return m
    }

    /// The layer transform of `child`'s view (about its centre, as Core
    /// Animation applies it with the default anchor point), given its
    /// ancestors `chain` (parent first, continuing while the last one is
    /// `preserve-3d`). Returns nil for the identity; `hidden` when the back
    /// face shows under `backface-visibility: hidden`.
    static func layerTransform(_ child: Box, chain: [Box]) -> (homography: simd_double3x3, hidden: Bool)? {
        let parent = chain.first
        let parentPreserves = parent?.style.usedPreserve3D ?? false
        let hasOwn = own(child) != nil
        guard hasOwn || (parentPreserves && child.style.transformRendering.backfaceHidden) else { return nil }
        // Ctx(i): chain[i]-local → the plane of its 3D rendering context root.
        func ctx(_ i: Int) -> CSSMatrix3D {
            let l = local(chain[i], parent: i + 1 < chain.count ? chain[i + 1] : nil)
            if i + 1 < chain.count, chain[i + 1].style.usedPreserve3D {
                return ctx(i + 1) * l
            }
            return l
        }
        let localE = local(child, parent: parent)
        let ctxE: CSSMatrix3D
        var x: simd_double3x3
        if parentPreserves {
            let ctxP = ctx(0)
            ctxE = ctxP * localE
            let hp = ctxP.homography
            guard abs(simd_determinant(hp)) > 1e-12 else { return (matrix_identity_double3x3, true) }
            x = hp.inverse * ctxE.homography
        } else {
            ctxE = localE
            x = localE.homography
        }
        let hidden = child.style.transformRendering.backfaceHidden && ctxE.showsBackface
        let c = SIMD2(Double(child.rect.width / 2), Double(child.rect.height / 2))
        let off = SIMD2(Double(child.rect.minX - (parent?.rect.minX ?? 0)), Double(child.rect.minY - (parent?.rect.minY ?? 0)))
        func t2(_ v: SIMD2<Double>) -> simd_double3x3 {
            simd_double3x3(columns: (SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(v.x, v.y, 1)))
        }
        x = t2(-(off + c)) * x * t2(c)
        // Normalise so w of the centre stays 1 (Core Animation divides anyway).
        if abs(x[2][2]) > 1e-12 { x = x * (1 / x[2][2]) }
        return (x, hidden)
    }
}

// MARK: - Parsing (Transforms 1 §7, Transforms 2 §5, §13)

nonisolated extension CSSValueParser {
    /// Splits at top-level commas (`commas: true`) or white space.
    static func transformTokens(_ s: String, commas: Bool) -> [String] {
        var out: [String] = []
        var cur = ""
        var depth = 0
        for ch in s {
            if ch == "(" { depth += 1 }
            if ch == ")" { depth -= 1 }
            let sep = commas ? ch == "," : ch.isWhitespace
            if depth == 0 && sep {
                let t = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty || commas { out.append(t) }
                cur = ""
            } else {
                cur.append(ch)
            }
        }
        let t = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty || (commas && !out.isEmpty) { out.append(t) }
        return out
    }

    func transformLengthPercentage(_ token: String) -> CSSTransformLength? {
        guard let lp = parseLengthPercentage(token, allowNegative: true) else { return nil }
        switch lp {
        case .px(let v): return CSSTransformLength(px: v)
        case .percent(let f): return CSSTransformLength(fraction: f)
        case .calc(let c):
            if let lin = c.linearParts { return CSSTransformLength(px: CGFloat(lin.scalar), fraction: CGFloat(lin.percent / 100)) }
            return CSSTransformLength(px: CGFloat(c.evaluate(percentBase: 0) ?? 0))
        }
    }

    func transformLength(_ token: String) -> CGFloat? {
        guard let lp = parseLengthPercentage(token, allowNegative: true, allowPercent: false),
              case .px(let v) = lp else { return nil }
        return v
    }

    /// `<number>` (and, for `scale`, `<percentage>`).
    static func transformNumber(_ token: String, allowPercent: Bool = false) -> CGFloat? {
        let t = token.trimmingCharacters(in: .whitespaces).lowercased()
        guard let (n, unit) = scanNumeric(t) else { return nil }
        if unit.isEmpty { return CGFloat(n) }
        if unit == "%" && allowPercent { return CGFloat(n / 100) }
        return nil
    }

    /// `<angle>` (or unitless 0) in radians.
    func transformAngle(_ token: String) -> CGFloat? {
        let t = token.trimmingCharacters(in: .whitespaces).lowercased()
        if CSSCalc.isMathFunction(t) {
            guard let r = CSSCalc.evaluate(t, accepts: [.angle], percentAs: nil, resolve: pxForCalcDimension),
                  let deg = r.value.evaluate(percentBase: nil) else { return nil }
            return CGFloat(deg * .pi / 180)
        }
        guard let (n, unit) = Self.scanNumeric(t) else { return nil }
        switch unit {
        case "deg": return CGFloat(n * .pi / 180)
        case "rad": return CGFloat(n)
        case "grad": return CGFloat(n * .pi / 200)
        case "turn": return CGFloat(n * 2 * .pi)
        case "": return n == 0 ? 0 : nil
        default: return nil
        }
    }

    /// `<transform-list>` | `none`. `nil` = invalid; `[]` = `none`.
    func parseTransformList(_ value: String, accepting: ((String, [String]) -> Bool)? = nil) -> [CSSTransformFunction]? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.lowercased() == "none" { return [] }
        var out: [CSSTransformFunction] = []
        var rest = Substring(v)
        while !rest.isEmpty {
            rest = rest.drop(while: { $0.isWhitespace })
            guard !rest.isEmpty else { break }
            guard let open = rest.firstIndex(of: "(") else { return nil }
            let name = rest[rest.startIndex..<open].lowercased()
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
            var depth = 0
            var close: Substring.Index?
            var i = open
            while i < rest.endIndex {
                if rest[i] == "(" { depth += 1 }
                if rest[i] == ")" { depth -= 1; if depth == 0 { close = i; break } }
                i = rest.index(after: i)
            }
            guard let close else { return nil }
            let inner = String(rest[rest.index(after: open)..<close])
            let arguments = Self.transformTokens(inner, commas: true)
            guard accepting?(name, arguments) != false, let f = transformFunction(name, arguments) else { return nil }
            out.append(f)
            rest = rest[rest.index(after: close)...]
        }
        return out.isEmpty ? nil : out
    }

    /// DOMMatrix has no reference element. Reject lengths that need its font, containing block or viewport.
    static func independentTransform(_ source: String) -> ([Double], Bool)? {
        var flat = true
        let list = CSSValueParser().parseTransformList(source) { name, arguments in
            switch name {
            case "matrix3d", "translate3d", "translatez", "scale3d", "scalez", "rotate3d",
                 "rotatex", "rotatey", "rotatez", "perspective": flat = false
            default: break
            }
            return arguments.allSatisfy { argument in
                guard let (value, unit) = Self.scanNumeric(argument.lowercased()), value.isFinite else { return false }
                switch unit {
                case "", "px", "cm", "mm", "q", "in", "pc", "pt", "deg", "rad", "grad", "turn": return true
                default: return false
                }
            }
        }
        guard let list else { return nil }
        return (list.reduce(CSSMatrix3D.identity) { $0 * $1.matrix(reference: .zero) }.columnMajor, flat)
    }

    private func transformFunction(_ name: String, _ a: [String]) -> CSSTransformFunction? {
        guard !a.contains(where: { $0.isEmpty }) else { return nil }
        func lp(_ i: Int) -> CSSTransformLength? { transformLengthPercentage(a[i]) }
        func num(_ i: Int) -> CGFloat? { Self.transformNumber(a[i], allowPercent: true) }
        switch (name, a.count) {
        case ("translate", 1), ("translate", 2):
            guard let x = lp(0) else { return nil }
            let y = a.count > 1 ? lp(1) : .zero
            return y.map { .translate(x, $0, 0) }
        case ("translatex", 1): return lp(0).map { .translate($0, .zero, 0) }
        case ("translatey", 1): return lp(0).map { .translate(.zero, $0, 0) }
        case ("translatez", 1): return transformLength(a[0]).map { .translate(.zero, .zero, $0) }
        case ("translate3d", 3):
            guard let x = lp(0), let y = lp(1), let z = transformLength(a[2]) else { return nil }
            return .translate(x, y, z)
        case ("scale", 1), ("scale", 2):
            guard let x = num(0) else { return nil }
            let y = a.count > 1 ? num(1) : x
            return y.map { .scale(x, $0, 1) }
        case ("scalex", 1): return num(0).map { .scale($0, 1, 1) }
        case ("scaley", 1): return num(0).map { .scale(1, $0, 1) }
        case ("scalez", 1): return num(0).map { .scale(1, 1, $0) }
        case ("scale3d", 3):
            guard let x = num(0), let y = num(1), let z = num(2) else { return nil }
            return .scale(x, y, z)
        case ("rotate", 1), ("rotatez", 1): return transformAngle(a[0]).map { .rotate(x: 0, y: 0, z: 1, angle: $0) }
        case ("rotatex", 1): return transformAngle(a[0]).map { .rotate(x: 1, y: 0, z: 0, angle: $0) }
        case ("rotatey", 1): return transformAngle(a[0]).map { .rotate(x: 0, y: 1, z: 0, angle: $0) }
        case ("rotate3d", 4):
            guard let x = Self.transformNumber(a[0]), let y = Self.transformNumber(a[1]),
                  let z = Self.transformNumber(a[2]), let ang = transformAngle(a[3]) else { return nil }
            return .rotate(x: x, y: y, z: z, angle: ang)
        case ("skew", 1), ("skew", 2):
            guard let x = transformAngle(a[0]) else { return nil }
            let y = a.count > 1 ? transformAngle(a[1]) : 0
            return y.map { .skew(x, $0) }
        case ("skewx", 1): return transformAngle(a[0]).map { .skew($0, 0) }
        case ("skewy", 1): return transformAngle(a[0]).map { .skew(0, $0) }
        case ("matrix", 6):
            let n = a.compactMap { Self.transformNumber($0) }
            guard n.count == 6 else { return nil }
            return .matrix(CSSMatrix3D(a: Double(n[0]), b: Double(n[1]), c: Double(n[2]),
                                       d: Double(n[3]), e: Double(n[4]), f: Double(n[5])))
        case ("matrix3d", 16):
            let n = a.compactMap { Self.transformNumber($0) }
            guard n.count == 16 else { return nil }
            return .matrix(CSSMatrix3D(columnMajor: n.map(Double.init)))
        case ("perspective", 1):
            if a[0].lowercased() == "none" { return .perspective(nil) }
            guard let d = transformLength(a[0]), d >= 0 else { return nil }
            return .perspective(d)
        default:
            return nil
        }
    }

    /// `transform-origin` (`allowZ`) / `perspective-origin` (Transforms 1 §6.1,
    /// Transforms 2 §6.2).
    func parseTransformOriginValue(_ value: String, allowZ: Bool) -> CSSTransformOrigin? {
        let toks = Self.transformTokens(value.lowercased(), commas: false)
        guard !toks.isEmpty, toks.count <= (allowZ ? 3 : 2) else { return nil }
        let kw: [String: (axis: Character, v: CGFloat)] = [
            "left": ("x", 0), "right": ("x", 1), "top": ("y", 0), "bottom": ("y", 1), "center": ("c", 0.5)
        ]
        func pos(_ t: String) -> CSSTransformLength? {
            if let k = kw[t] { return CSSTransformLength(fraction: k.v) }
            return transformLengthPercentage(t)
        }
        var o = CSSTransformOrigin()
        if toks.count == 1 {
            let t = toks[0]
            if let k = kw[t] {
                if k.axis == "y" { o.y = CSSTransformLength(fraction: k.v) } else { o.x = CSSTransformLength(fraction: k.v) }
                return o
            }
            guard let x = transformLengthPercentage(t) else { return nil }
            o.x = x
            return o
        }
        var a = toks[0], b = toks[1]
        let aIsY = kw[a]?.axis == "y", bIsX = kw[b]?.axis == "x"
        if aIsY || bIsX {
            // Keyword pairs in either order (`top left`); lengths do not swap.
            guard kw[a] != nil, kw[b] != nil, !(aIsY && kw[b]?.axis == "y"), !(bIsX && kw[a]?.axis == "x") else { return nil }
            swap(&a, &b)
        } else if kw[a]?.axis == "y" || kw[b]?.axis == "x" {
            return nil
        }
        guard let x = pos(a), let y = pos(b) else { return nil }
        o.x = x
        o.y = y
        if toks.count == 3 {
            guard let z = transformLength(toks[2]) else { return nil }
            o.z = z
        }
        return o
    }

    /// Transforms 2 §5.1 `translate`: none | <lp> [<lp> <length>?]?
    func parseTranslateProperty(_ value: String) -> [CSSTransformFunction]? {
        let toks = Self.transformTokens(value.lowercased(), commas: false)
        if toks == ["none"] { return [] }
        guard (1...3).contains(toks.count), let x = transformLengthPercentage(toks[0]) else { return nil }
        let y = toks.count > 1 ? transformLengthPercentage(toks[1]) : .zero
        let z = toks.count > 2 ? transformLength(toks[2]) : 0
        guard let y, let z else { return nil }
        return [.translate(x, y, z)]
    }

    /// `rotate`: none | <angle> | [x | y | z | <number>{3}] && <angle>
    func parseRotateProperty(_ value: String) -> [CSSTransformFunction]? {
        let toks = Self.transformTokens(value.lowercased(), commas: false)
        if toks == ["none"] { return [] }
        var angle: CGFloat?
        var rest: [String] = []
        for t in toks {
            // A bare number (even `0`) belongs to the axis; the angle has a unit.
            if angle == nil, Self.transformNumber(t) == nil, let a = transformAngle(t) {
                angle = a
            } else {
                rest.append(t)
            }
        }
        if angle == nil, toks.count == 1, let a = transformAngle(toks[0]) {   // `rotate: 0`
            angle = a
            rest = []
        }
        guard let angle else { return nil }
        switch rest.count {
        case 0: return [.rotate(x: 0, y: 0, z: 1, angle: angle)]
        case 1:
            switch rest[0] {
            case "x": return [.rotate(x: 1, y: 0, z: 0, angle: angle)]
            case "y": return [.rotate(x: 0, y: 1, z: 0, angle: angle)]
            case "z": return [.rotate(x: 0, y: 0, z: 1, angle: angle)]
            default: return nil
            }
        case 3:
            let n = rest.compactMap { Self.transformNumber($0) }
            guard n.count == 3 else { return nil }
            return [.rotate(x: n[0], y: n[1], z: n[2], angle: angle)]
        default:
            return nil
        }
    }

    /// `scale`: none | [<number> | <percentage>]{1,3}
    func parseScaleProperty(_ value: String) -> [CSSTransformFunction]? {
        let toks = Self.transformTokens(value.lowercased(), commas: false)
        if toks == ["none"] { return [] }
        let n = toks.compactMap { Self.transformNumber($0, allowPercent: true) }
        guard (1...3).contains(toks.count), n.count == toks.count else { return nil }
        return [.scale(n[0], n.count > 1 ? n[1] : n[0], n.count > 2 ? n[2] : 1)]
    }

    /// Every transform property; `false` = invalid (nothing written).
    func applyTransformProperty(_ property: String, _ value: String, to style: inout ResolvedStyle) -> Bool {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch property {
        case "transform", "-webkit-transform":
            guard let list = parseTransformList(value) else { return false }
            style.transform = CSSTransform(functions: list)
            style.transformIsSet = !list.isEmpty   // `translate(0)` still counts
        case "transform-origin", "-webkit-transform-origin":
            guard let o = parseTransformOriginValue(value, allowZ: true) else { return false }
            style.transformOrigin = o
        case "translate":
            guard let f = parseTranslateProperty(value) else { return false }
            style.transformRendering.translate = f
        case "rotate":
            guard let f = parseRotateProperty(value) else { return false }
            style.transformRendering.rotate = f
        case "scale":
            guard let f = parseScaleProperty(value) else { return false }
            style.transformRendering.scale = f
        case "perspective", "-webkit-perspective":
            if lower == "none" { style.transformRendering.perspective = nil; return true }
            guard let d = transformLength(value), d >= 0 else { return false }
            style.transformRendering.perspective = max(d, 1)
        case "perspective-origin", "-webkit-perspective-origin":
            guard let o = parseTransformOriginValue(value, allowZ: false) else { return false }
            style.transformRendering.perspectiveOrigin = o
        case "transform-style", "-webkit-transform-style":
            switch lower {
            case "flat": style.transformRendering.preserve3D = false
            case "preserve-3d": style.transformRendering.preserve3D = true
            default: return false
            }
        case "backface-visibility", "-webkit-backface-visibility":
            switch lower {
            case "visible": style.transformRendering.backfaceHidden = false
            case "hidden": style.transformRendering.backfaceHidden = true
            default: return false
            }
        case "transform-box":
            switch lower {
            case "view-box": style.transformRendering.box = .viewBox
            case "border-box": style.transformRendering.box = .borderBox
            case "content-box": style.transformRendering.box = .contentBox
            case "fill-box": style.transformRendering.box = .fillBox
            case "stroke-box": style.transformRendering.box = .strokeBox
            default: return false
            }
        default:
            return false
        }
        return true
    }

    /// The properties `applyTransformProperty` handles.
    static let transformProperties: Set<String> = [
        "transform", "-webkit-transform", "transform-origin", "-webkit-transform-origin",
        "translate", "rotate", "scale", "perspective", "-webkit-perspective",
        "perspective-origin", "-webkit-perspective-origin", "transform-style",
        "-webkit-transform-style", "backface-visibility", "-webkit-backface-visibility", "transform-box"
    ]
}
