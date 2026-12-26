import Foundation
import CoreGraphics
import simd

// HydraDOM v2 — Metal backend (phase 2, 2026-09-30): the CPU mirrors of the structs in
// `HydraMetalShaders.metal`. Layouts must match byte for byte (all 16-byte members).

/// One primitive = one instanced quad (see the shader header for what each mode reads).
struct HInstance {
    var bounds: SIMD4<Float> = .zero
    var shape: SIMD4<Float> = .zero
    var rx: SIMD4<Float> = .zero
    var ry: SIMD4<Float> = .zero
    var color: SIMD4<Float> = .zero
    var p0: SIMD4<Float> = .zero
    var p1: SIMD4<Float> = .zero
    var p2: SIMD4<Float> = .zero
    /// mode, space, clip, aux
    var meta: SIMD4<UInt32> = .zero
}

/// One rounded-rect clip of a chain (`meta.x` = parent clip, 0 = none).
struct HClip {
    var rect: SIMD4<Float> = .zero
    var rx: SIMD4<Float> = .zero
    var ry: SIMD4<Float> = .zero
    /// device px -> clip local (a b c d), (tx ty aa _), rebuilt every frame
    var inv0: SIMD4<Float> = .zero
    var inv1: SIMD4<Float> = .zero
    var meta: SIMD4<UInt32> = .zero
}

struct HUniforms {
    var target: SIMD2<Float> = .zero
    var origin: SIMD2<Float> = .zero
    var scale: Float = 1
    var time: Float = 0
    var effects: Float = 0
    var pad: Float = 0
}

enum HMode: UInt32 {
    case fill = 0, border = 1, outerShadow = 2, insetShadow = 3, gradient = 4, image = 5
    case glyph = 6, colorGlyph = 7, mask = 8, composite = 9, line = 10, effects = 11, steel = 12
}

extension SIMD4 where Scalar == Float {
    init(_ r: CGRect) { self.init(Float(r.minX), Float(r.minY), Float(r.width), Float(r.height)) }
    init(_ c: HydraColor, alpha: Float = 1) {
        let a = Swift.max(0, Swift.min(1, c.a * alpha))
        self.init(c.r * a, c.g * a, c.b * a, a)   // premultiplied
    }
}

extension HydraRect {
    var simd: SIMD4<Float> { SIMD4(x, y, w, h) }
}

extension HydraCornerRadii {
    var simdX: SIMD4<Float> { SIMD4(topLeft.w, topRight.w, bottomRight.w, bottomLeft.w) }
    var simdY: SIMD4<Float> { SIMD4(topLeft.h, topRight.h, bottomRight.h, bottomLeft.h) }
}

extension simd_float4x4 {
    /// The display list's Core Animation matrix (row vectors, p' = p·M) as a column-vector
    /// matrix: M's rows stored as columns is Mᵀ in column-major order.
    init(hydra t: HydraTransform) {
        let m = t.m
        self.init(columns: (SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]),
                            SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15])))
    }
    static func translation(_ x: Float, _ y: Float) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4(x, y, 0, 1)
        return m
    }
    static func scale(_ s: Float) -> simd_float4x4 {
        simd_float4x4(diagonal: SIMD4(s, s, 1, 1))
    }
    /// Device-space bounding box of `r` (local) through this matrix; nil when a corner
    /// falls behind the eye (w ≤ 0).
    func bounds(of r: CGRect) -> CGRect? {
        var minX = Float.infinity, minY = Float.infinity, maxX = -Float.infinity, maxY = -Float.infinity
        for (x, y) in [(r.minX, r.minY), (r.maxX, r.minY), (r.minX, r.maxY), (r.maxX, r.maxY)] {
            let p = self * SIMD4(Float(x), Float(y), 0, 1)
            guard p.w > 1e-6 else { return nil }
            let q = SIMD2(p.x / p.w, p.y / p.w)
            minX = min(minX, q.x); minY = min(minY, q.y); maxX = max(maxX, q.x); maxY = max(maxY, q.y)
        }
        return CGRect(x: CGFloat(minX), y: CGFloat(minY), width: CGFloat(maxX - minX), height: CGFloat(maxY - minY))
    }
    /// True when the matrix is a 2D scale/translate (glyphs can sit on the pixel grid).
    var isAxisAlignedScaleTranslate: Bool {
        abs(columns.0.y) < 1e-5 && abs(columns.1.x) < 1e-5 && abs(columns.0.w) < 1e-6
            && abs(columns.1.w) < 1e-6 && abs(columns.3.w - 1) < 1e-6
    }
    /// Uniform-ish scale of the 2D part (glyph / mask raster size).
    var linearScale: Float {
        let sx = simd_length(SIMD2(columns.0.x, columns.0.y))
        let sy = simd_length(SIMD2(columns.1.x, columns.1.y))
        return max(sx, sy)
    }
}

/// GPU time spent on HydraDOM's own command buffers (Metal host-time seconds, overlaps merged). The
/// painter adds each completed buffer; an app reads the running total (the browser's CPU / GPU meter,
/// `ChromeUsageMeter`). Kept here so the painter does not name the browser (2026-12-22).
nonisolated enum HydraGPUBusy {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var busy: CFTimeInterval = 0
    nonisolated(unsafe) private static var lastEnd: CFTimeInterval = 0

    /// One completed command buffer. Called on Metal's completion thread.
    static func note(start: CFTimeInterval, end: CFTimeInterval) {
        guard end > start else { return }
        lock.lock()
        let from = max(start, lastEnd)
        if end > from { busy += end - from }
        lastEnd = max(lastEnd, end)
        lock.unlock()
    }

    static func seconds() -> CFTimeInterval {
        lock.lock(); defer { lock.unlock() }
        return busy
    }
}
