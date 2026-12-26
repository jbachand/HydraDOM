// WebGLFormats.swift
//
// WebGL (2026-10-22): GL texture / renderbuffer formats → Metal pixel formats, and the CPU
// conversions an upload needs when Metal has no matching layout (RGB → RGBA, packed 16-bit
// formats, float → half / R11G11B10, luminance/alpha via texture swizzles).

import Foundation
import Metal

nonisolated struct WebGLFormat: Equatable {
    var sized: Int                    // GL sized internal format
    var pixelFormat: MTLPixelFormat
    var swizzle: MTLTextureSwizzleChannels = .init(red: .red, green: .green, blue: .blue, alpha: .alpha)
    var isDepth = false
    var isStencil = false
    var isInteger = false
    var isSigned = false
    var isFloat = false
    var isSRGB = false
    var renderable = true
    var filterable = true
    /// Bytes per pixel of the Metal format (0 for depth/stencil).
    var metalBytes: Int
    /// Color channels the format has (readPixels / blending reference).
    var channels: Int = 4

    static func == (a: WebGLFormat, b: WebGLFormat) -> Bool { a.sized == b.sized }
}

nonisolated enum WebGLFormats {

    static func swz(_ r: MTLTextureSwizzle, _ g: MTLTextureSwizzle, _ b: MTLTextureSwizzle, _ a: MTLTextureSwizzle) -> MTLTextureSwizzleChannels {
        MTLTextureSwizzleChannels(red: r, green: g, blue: b, alpha: a)
    }

    /// Sized internal format of a (format, type) pair given as unsized (WebGL 1 style) internal format.
    static func sizedFormat(internal ifmt: Int, format: Int, type: Int) -> Int? {
        switch ifmt {
        case GL.RGBA:
            switch type {
            case GL.UNSIGNED_BYTE: return GL.RGBA8
            case GL.UNSIGNED_SHORT_4_4_4_4: return GL.RGBA4
            case GL.UNSIGNED_SHORT_5_5_5_1: return GL.RGB5_A1
            case GL.FLOAT: return GL.RGBA32F
            case GL.HALF_FLOAT, GL.HALF_FLOAT_OES: return GL.RGBA16F
            default: return nil
            }
        case GL.RGB:
            switch type {
            case GL.UNSIGNED_BYTE: return GL.RGB8
            case GL.UNSIGNED_SHORT_5_6_5: return GL.RGB565
            case GL.FLOAT: return GL.RGB32F
            case GL.HALF_FLOAT, GL.HALF_FLOAT_OES: return GL.RGB16F
            default: return nil
            }
        case GL.LUMINANCE, GL.ALPHA, GL.LUMINANCE_ALPHA:
            switch type {
            case GL.UNSIGNED_BYTE: return ifmt          // unsized luminance/alpha kept as is
            case GL.FLOAT: return ifmt | 0x1_0000        // float variants (private codes)
            case GL.HALF_FLOAT, GL.HALF_FLOAT_OES: return ifmt | 0x2_0000
            default: return nil
            }
        case GL.DEPTH_COMPONENT:
            switch type {
            case GL.UNSIGNED_SHORT: return GL.DEPTH_COMPONENT16
            case GL.UNSIGNED_INT: return GL.DEPTH_COMPONENT24
            case GL.FLOAT: return GL.DEPTH_COMPONENT32F
            default: return nil
            }
        case GL.DEPTH_STENCIL:
            return type == GL.UNSIGNED_INT_24_8 ? GL.DEPTH24_STENCIL8 : type == GL.FLOAT_32_UNSIGNED_INT_24_8_REV ? GL.DEPTH32F_STENCIL8 : nil
        case GL.SRGB_EXT: return type == GL.UNSIGNED_BYTE ? GL.SRGB8 : nil
        case GL.SRGB_ALPHA_EXT: return type == GL.UNSIGNED_BYTE ? GL.SRGB8_ALPHA8 : nil
        default:
            return ifmt
        }
    }

    static func info(_ sized: Int) -> WebGLFormat? {
        func c(_ pf: MTLPixelFormat, _ bytes: Int, channels: Int = 4) -> WebGLFormat { WebGLFormat(sized: sized, pixelFormat: pf, metalBytes: bytes, channels: channels) }
        switch sized {
        case GL.RGBA8, GL.RGBA4, GL.RGB5_A1: return c(.rgba8Unorm, 4)
        case GL.RGB8, GL.RGB565: return c(.rgba8Unorm, 4, channels: 3)
        case GL.SRGB8_ALPHA8: var f = c(.rgba8Unorm_srgb, 4); f.isSRGB = true; return f
        case GL.SRGB8: var f = c(.rgba8Unorm_srgb, 4, channels: 3); f.isSRGB = true; f.renderable = false; return f
        case GL.R8: return c(.r8Unorm, 1, channels: 1)
        case GL.RG8: return c(.rg8Unorm, 2, channels: 2)
        case GL.R8_SNORM: var f = c(.r8Snorm, 1, channels: 1); f.renderable = false; return f
        case GL.RG8_SNORM: var f = c(.rg8Snorm, 2, channels: 2); f.renderable = false; return f
        case GL.RGB8_SNORM: var f = c(.rgba8Snorm, 4, channels: 3); f.renderable = false; return f
        case GL.RGBA8_SNORM: var f = c(.rgba8Snorm, 4); f.renderable = false; return f
        case GL.RGB10_A2: return c(.rgb10a2Unorm, 4)
        case GL.RGB10_A2UI: var f = c(.rgb10a2Uint, 4); f.isInteger = true; f.filterable = false; return f
        case GL.LUMINANCE: var f = c(.r8Unorm, 1); f.swizzle = swz(.red, .red, .red, .one); f.renderable = false; return f
        case GL.ALPHA: var f = c(.r8Unorm, 1); f.swizzle = swz(.zero, .zero, .zero, .red); f.renderable = false; return f
        case GL.LUMINANCE_ALPHA: var f = c(.rg8Unorm, 2); f.swizzle = swz(.red, .red, .red, .green); f.renderable = false; return f
        case GL.LUMINANCE | 0x1_0000: var f = c(.r32Float, 4); f.swizzle = swz(.red, .red, .red, .one); f.isFloat = true; f.renderable = false; return f
        case GL.ALPHA | 0x1_0000: var f = c(.r32Float, 4); f.swizzle = swz(.zero, .zero, .zero, .red); f.isFloat = true; f.renderable = false; return f
        case GL.LUMINANCE_ALPHA | 0x1_0000: var f = c(.rg32Float, 8); f.swizzle = swz(.red, .red, .red, .green); f.isFloat = true; f.renderable = false; return f
        case GL.LUMINANCE | 0x2_0000: var f = c(.r16Float, 2); f.swizzle = swz(.red, .red, .red, .one); f.isFloat = true; f.renderable = false; return f
        case GL.ALPHA | 0x2_0000: var f = c(.r16Float, 2); f.swizzle = swz(.zero, .zero, .zero, .red); f.isFloat = true; f.renderable = false; return f
        case GL.LUMINANCE_ALPHA | 0x2_0000: var f = c(.rg16Float, 4); f.swizzle = swz(.red, .red, .red, .green); f.isFloat = true; f.renderable = false; return f
        case GL.R16F: var f = c(.r16Float, 2, channels: 1); f.isFloat = true; return f
        case GL.RG16F: var f = c(.rg16Float, 4, channels: 2); f.isFloat = true; return f
        case GL.RGB16F: var f = c(.rgba16Float, 8, channels: 3); f.isFloat = true; return f
        case GL.RGBA16F: var f = c(.rgba16Float, 8); f.isFloat = true; return f
        case GL.R32F: var f = c(.r32Float, 4, channels: 1); f.isFloat = true; return f
        case GL.RG32F: var f = c(.rg32Float, 8, channels: 2); f.isFloat = true; return f
        case GL.RGB32F: var f = c(.rgba32Float, 16, channels: 3); f.isFloat = true; return f
        case GL.RGBA32F: var f = c(.rgba32Float, 16); f.isFloat = true; return f
        case GL.R11F_G11F_B10F: var f = c(.rg11b10Float, 4, channels: 3); f.isFloat = true; return f
        case GL.RGB9_E5: var f = c(.rgb9e5Float, 4, channels: 3); f.isFloat = true; f.renderable = false; return f
        case GL.R8I: return int(.r8Sint, 1, 1, signed: true)
        case GL.R8UI: return int(.r8Uint, 1, 1, signed: false)
        case GL.R16I: return int(.r16Sint, 2, 1, signed: true)
        case GL.R16UI: return int(.r16Uint, 2, 1, signed: false)
        case GL.R32I: return int(.r32Sint, 4, 1, signed: true)
        case GL.R32UI: return int(.r32Uint, 4, 1, signed: false)
        case GL.RG8I: return int(.rg8Sint, 2, 2, signed: true)
        case GL.RG8UI: return int(.rg8Uint, 2, 2, signed: false)
        case GL.RG16I: return int(.rg16Sint, 4, 2, signed: true)
        case GL.RG16UI: return int(.rg16Uint, 4, 2, signed: false)
        case GL.RG32I: return int(.rg32Sint, 8, 2, signed: true)
        case GL.RG32UI: return int(.rg32Uint, 8, 2, signed: false)
        case GL.RGB8I: var f = int(.rgba8Sint, 4, 3, signed: true); f.renderable = false; return f
        case GL.RGB8UI: var f = int(.rgba8Uint, 4, 3, signed: false); f.renderable = false; return f
        case GL.RGB16I: var f = int(.rgba16Sint, 8, 3, signed: true); f.renderable = false; return f
        case GL.RGB16UI: var f = int(.rgba16Uint, 8, 3, signed: false); f.renderable = false; return f
        case GL.RGB32I: var f = int(.rgba32Sint, 16, 3, signed: true); f.renderable = false; return f
        case GL.RGB32UI: var f = int(.rgba32Uint, 16, 3, signed: false); f.renderable = false; return f
        case GL.RGBA8I: return int(.rgba8Sint, 4, 4, signed: true)
        case GL.RGBA8UI: return int(.rgba8Uint, 4, 4, signed: false)
        case GL.RGBA16I: return int(.rgba16Sint, 8, 4, signed: true)
        case GL.RGBA16UI: return int(.rgba16Uint, 8, 4, signed: false)
        case GL.RGBA32I: return int(.rgba32Sint, 16, 4, signed: true)
        case GL.RGBA32UI: return int(.rgba32Uint, 16, 4, signed: false)
        case GL.DEPTH_COMPONENT16:
            var f = c(.depth16Unorm, 2, channels: 1); f.isDepth = true; f.filterable = false; return f
        case GL.DEPTH_COMPONENT24, GL.DEPTH_COMPONENT32F:
            var f = c(.depth32Float, 4, channels: 1); f.isDepth = true; f.filterable = false; return f
        case GL.DEPTH24_STENCIL8, GL.DEPTH32F_STENCIL8, GL.DEPTH_STENCIL:
            var f = c(.depth32Float_stencil8, 8, channels: 1); f.isDepth = true; f.isStencil = true; f.filterable = false
            f.sized = sized == GL.DEPTH_STENCIL ? GL.DEPTH24_STENCIL8 : sized
            return f
        case GL.STENCIL_INDEX8:
            var f = c(.stencil8, 1, channels: 1); f.isStencil = true; f.filterable = false; return f
        default:
            return nil
        }
    }

    private static func int(_ pf: MTLPixelFormat, _ bytes: Int, _ channels: Int, signed: Bool) -> WebGLFormat {
        var f = WebGLFormat(sized: 0, pixelFormat: pf, metalBytes: bytes, channels: channels)
        f.isInteger = true; f.isSigned = signed; f.filterable = false
        return f
    }

    /// Renderbuffer internal formats → the sized texture format they behave as.
    static func renderbufferFormat(_ ifmt: Int, webgl2: Bool, colorBufferFloat: Bool) -> WebGLFormat? {
        switch ifmt {
        case GL.RGBA4, GL.RGB565, GL.RGB5_A1, GL.RGBA8, GL.SRGB8_ALPHA8, GL.R8, GL.RG8, GL.RGB10_A2,
             GL.DEPTH_COMPONENT16, GL.STENCIL_INDEX8:
            guard let f = info(ifmt) else { return nil }
            if !webgl2 && [GL.RGBA8, GL.R8, GL.RG8, GL.RGB10_A2].contains(ifmt) && ifmt != GL.RGBA8 { return nil }
            var g = f; g.sized = ifmt
            return g
        case GL.DEPTH_STENCIL, GL.DEPTH24_STENCIL8: return info(GL.DEPTH24_STENCIL8)
        case GL.DEPTH_COMPONENT24, GL.DEPTH_COMPONENT32F, GL.DEPTH32F_STENCIL8:
            return webgl2 ? info(ifmt) : nil
        case GL.R16F, GL.RG16F, GL.RGBA16F, GL.R32F, GL.RG32F, GL.RGBA32F, GL.R11F_G11F_B10F:
            return colorBufferFloat ? info(ifmt) : nil
        case GL.R8I, GL.R8UI, GL.R16I, GL.R16UI, GL.R32I, GL.R32UI, GL.RG8I, GL.RG8UI, GL.RG16I, GL.RG16UI, GL.RG32I,
             GL.RG32UI, GL.RGBA8I, GL.RGBA8UI, GL.RGBA16I, GL.RGBA16UI, GL.RGBA32I, GL.RGBA32UI, GL.RGB10_A2UI:
            return webgl2 ? info(ifmt) : nil
        default:
            return nil
        }
    }

    // MARK: Source pixel layouts

    static func components(_ format: Int) -> Int? {
        switch format {
        case GL.RED, GL.RED_INTEGER, GL.ALPHA, GL.LUMINANCE, GL.DEPTH_COMPONENT: return 1
        case GL.RG, GL.RG_INTEGER, GL.LUMINANCE_ALPHA, GL.DEPTH_STENCIL: return 2
        case GL.RGB, GL.RGB_INTEGER, GL.SRGB_EXT: return 3
        case GL.RGBA, GL.RGBA_INTEGER, GL.SRGB_ALPHA_EXT: return 4
        default: return nil
        }
    }

    /// Bytes per source pixel for (format, type).
    static func sourcePixelSize(format: Int, type: Int) -> Int? {
        switch type {
        case GL.UNSIGNED_SHORT_4_4_4_4, GL.UNSIGNED_SHORT_5_5_5_1, GL.UNSIGNED_SHORT_5_6_5: return 2
        case GL.UNSIGNED_INT_2_10_10_10_REV, GL.UNSIGNED_INT_10F_11F_11F_REV, GL.UNSIGNED_INT_5_9_9_9_REV, GL.UNSIGNED_INT_24_8: return 4
        case GL.FLOAT_32_UNSIGNED_INT_24_8_REV: return 8
        default: break
        }
        guard let n = components(format) else { return nil }
        if format == GL.DEPTH_STENCIL { return nil }
        switch type {
        case GL.UNSIGNED_BYTE, GL.BYTE: return n
        case GL.UNSIGNED_SHORT, GL.SHORT, GL.HALF_FLOAT, GL.HALF_FLOAT_OES: return n * 2
        case GL.UNSIGNED_INT, GL.INT, GL.FLOAT: return n * 4
        default: return nil
        }
    }

    /// The JS typed-array kind a pixel source of `type` must be (WebGL §5.14.8).
    static func expectedArrayKind(_ type: Int) -> Int {
        switch type {
        case GL.UNSIGNED_BYTE: return 1          // Uint8Array / Uint8ClampedArray
        case GL.BYTE: return 2                   // Int8Array
        case GL.UNSIGNED_SHORT, GL.UNSIGNED_SHORT_4_4_4_4, GL.UNSIGNED_SHORT_5_5_5_1, GL.UNSIGNED_SHORT_5_6_5,
             GL.HALF_FLOAT, GL.HALF_FLOAT_OES: return 3   // Uint16Array
        case GL.SHORT: return 4
        case GL.UNSIGNED_INT, GL.UNSIGNED_INT_2_10_10_10_REV, GL.UNSIGNED_INT_10F_11F_11F_REV, GL.UNSIGNED_INT_5_9_9_9_REV,
             GL.UNSIGNED_INT_24_8: return 5      // Uint32Array
        case GL.INT: return 6
        case GL.FLOAT: return 7                  // Float32Array
        default: return 0
        }
    }

    // MARK: Conversion to the Metal layout

    /// Converts `rows` of tightly packed source pixels (format, type) into the Metal layout of `dst`.
    /// Nil when the combination is not supported.
    static func convert(_ src: UnsafeRawBufferPointer, width: Int, height: Int, format: Int, type: Int, to dst: WebGLFormat) -> [UInt8]? {
        guard let spp = sourcePixelSize(format: format, type: type) else { return nil }
        let count = width * height
        guard src.count >= count * spp else { return nil }
        let pf = dst.pixelFormat
        let n = components(format) ?? 4
        // Same layout: copy.
        if spp == dst.metalBytes && !needsConversion(format: format, type: type, dst: dst) {
            return Array(UnsafeRawBufferPointer(start: src.baseAddress, count: count * spp))
        }
        var out = [UInt8](repeating: 0, count: count * dst.metalBytes)
        out.withUnsafeMutableBytes { o in
            let b = src.bindMemory(to: UInt8.self)
            switch (type, pf) {
            case (GL.UNSIGNED_BYTE, .rgba8Unorm), (GL.UNSIGNED_BYTE, .rgba8Unorm_srgb), (GL.UNSIGNED_BYTE, .rgba8Uint):
                // RGB → RGBA
                for i in 0..<count {
                    for k in 0..<3 { o[i * 4 + k] = k < n ? b[i * n + k] : 0 }
                    o[i * 4 + 3] = n == 4 ? b[i * 4 + 3] : (pf == .rgba8Uint ? 1 : 255)
                }
            case (GL.BYTE, .rgba8Snorm), (GL.BYTE, .rgba8Sint):
                for i in 0..<count {
                    for k in 0..<3 { o[i * 4 + k] = k < n ? b[i * n + k] : 0 }
                    o[i * 4 + 3] = n == 4 ? b[i * 4 + 3] : (pf == .rgba8Sint ? 1 : 127)
                }
            case (GL.UNSIGNED_SHORT_4_4_4_4, _):
                let s = src.bindMemory(to: UInt16.self)
                for i in 0..<count {
                    let v = s[i]
                    let r = (v >> 12) & 15, g = (v >> 8) & 15, bl = (v >> 4) & 15, a = v & 15
                    o[i * 4] = UInt8(r * 17); o[i * 4 + 1] = UInt8(g * 17); o[i * 4 + 2] = UInt8(bl * 17); o[i * 4 + 3] = UInt8(a * 17)
                }
            case (GL.UNSIGNED_SHORT_5_5_5_1, _):
                let s = src.bindMemory(to: UInt16.self)
                for i in 0..<count {
                    let v = s[i]
                    let r = (v >> 11) & 31, g = (v >> 6) & 31, bl = (v >> 1) & 31
                    o[i * 4] = UInt8((r * 255 + 15) / 31); o[i * 4 + 1] = UInt8((g * 255 + 15) / 31)
                    o[i * 4 + 2] = UInt8((bl * 255 + 15) / 31); o[i * 4 + 3] = (v & 1) != 0 ? 255 : 0
                }
            case (GL.UNSIGNED_SHORT_5_6_5, _):
                let s = src.bindMemory(to: UInt16.self)
                for i in 0..<count {
                    let v = s[i]
                    let r = (v >> 11) & 31, g = (v >> 5) & 63, bl = v & 31
                    o[i * 4] = UInt8((r * 255 + 15) / 31); o[i * 4 + 1] = UInt8((g * 255 + 31) / 63)
                    o[i * 4 + 2] = UInt8((bl * 255 + 15) / 31); o[i * 4 + 3] = 255
                }
            case (GL.FLOAT, .rgba32Float), (GL.INT, .rgba32Sint), (GL.UNSIGNED_INT, .rgba32Uint):
                let s = src.bindMemory(to: UInt32.self)
                let d = o.bindMemory(to: UInt32.self)
                let one: UInt32 = type == GL.FLOAT ? Float(1).bitPattern : 1
                for i in 0..<count {
                    for k in 0..<4 { d[i * 4 + k] = k < n ? s[i * n + k] : (k == 3 ? one : 0) }
                }
            case (GL.HALF_FLOAT, .rgba16Float), (GL.HALF_FLOAT_OES, .rgba16Float), (GL.SHORT, .rgba16Sint), (GL.UNSIGNED_SHORT, .rgba16Uint):
                let s = src.bindMemory(to: UInt16.self)
                let d = o.bindMemory(to: UInt16.self)
                let one: UInt16 = (type == GL.HALF_FLOAT || type == GL.HALF_FLOAT_OES) ? 0x3C00 : 1
                for i in 0..<count {
                    for k in 0..<4 { d[i * 4 + k] = k < n ? s[i * n + k] : (k == 3 ? one : 0) }
                }
            case (GL.FLOAT, .rgba16Float), (GL.FLOAT, .rg16Float), (GL.FLOAT, .r16Float):
                let s = src.bindMemory(to: Float.self)
                let d = o.bindMemory(to: UInt16.self)
                let dn = pf == .rgba16Float ? 4 : pf == .rg16Float ? 2 : 1
                for i in 0..<count {
                    for k in 0..<dn { d[i * dn + k] = k < n ? Float16(s[i * n + k]).bitPattern : (k == 3 ? 0x3C00 : 0) }
                }
            case (GL.FLOAT, .rg11b10Float), (GL.HALF_FLOAT, .rg11b10Float), (GL.HALF_FLOAT_OES, .rg11b10Float):
                let d = o.bindMemory(to: UInt32.self)
                for i in 0..<count {
                    var c: [Float] = [0, 0, 0]
                    for k in 0..<min(3, n) {
                        c[k] = type == GL.FLOAT ? src.load(fromByteOffset: (i * n + k) * 4, as: Float.self)
                            : Float(Float16(bitPattern: src.load(fromByteOffset: (i * n + k) * 2, as: UInt16.self)))
                    }
                    d[i] = packR11G11B10(c[0], c[1], c[2])
                }
            case (GL.FLOAT, .rgb9e5Float), (GL.HALF_FLOAT, .rgb9e5Float), (GL.HALF_FLOAT_OES, .rgb9e5Float):
                let d = o.bindMemory(to: UInt32.self)
                for i in 0..<count {
                    var c: [Float] = [0, 0, 0]
                    for k in 0..<min(3, n) {
                        c[k] = type == GL.FLOAT ? src.load(fromByteOffset: (i * n + k) * 4, as: Float.self)
                            : Float(Float16(bitPattern: src.load(fromByteOffset: (i * n + k) * 2, as: UInt16.self)))
                    }
                    d[i] = packRGB9E5(c[0], c[1], c[2])
                }
            case (GL.UNSIGNED_INT, .depth32Float):
                let s = src.bindMemory(to: UInt32.self)
                let d = o.bindMemory(to: Float.self)
                for i in 0..<count { d[i] = Float(Double(s[i]) / 4294967295.0) }
            case (GL.UNSIGNED_SHORT, .depth32Float):
                let s = src.bindMemory(to: UInt16.self)
                let d = o.bindMemory(to: Float.self)
                for i in 0..<count { d[i] = Float(s[i]) / 65535 }
            default:
                break
            }
        }
        return out
    }

    private static func needsConversion(format: Int, type: Int, dst: WebGLFormat) -> Bool {
        switch type {
        case GL.UNSIGNED_SHORT_4_4_4_4, GL.UNSIGNED_SHORT_5_5_5_1, GL.UNSIGNED_SHORT_5_6_5: return true
        case GL.FLOAT where dst.pixelFormat == .rgba16Float || dst.pixelFormat == .rg16Float || dst.pixelFormat == .r16Float
                         || dst.pixelFormat == .rg11b10Float || dst.pixelFormat == .rgb9e5Float: return true
        case GL.HALF_FLOAT where dst.pixelFormat == .rg11b10Float || dst.pixelFormat == .rgb9e5Float: return true
        case GL.UNSIGNED_INT where dst.pixelFormat == .depth32Float: return true
        case GL.UNSIGNED_SHORT where dst.pixelFormat == .depth32Float: return true
        default: return false
        }
    }

    static func packR11G11B10(_ r: Float, _ g: Float, _ b: Float) -> UInt32 {
        func f11(_ v: Float) -> UInt32 { packSmallFloat(v, mantissa: 6) }
        func f10(_ v: Float) -> UInt32 { packSmallFloat(v, mantissa: 5) }
        return f11(r) | (f11(g) << 11) | (f10(b) << 22)
    }

    /// Unsigned float with a 5-bit exponent and `mantissa` bits (R11G11B10).
    private static func packSmallFloat(_ v: Float, mantissa m: Int) -> UInt32 {
        if !(v > 0) { return 0 }
        if v.isInfinite { return 0x1F << m }
        let bits = v.bitPattern
        var exp = Int((bits >> 23) & 0xFF) - 127 + 15
        var man = (bits & 0x7FFFFF) >> UInt32(23 - m)
        if exp <= 0 {
            // denormal
            let shift = 1 - exp
            if shift > m + 1 { return 0 }
            man = ((bits & 0x7FFFFF) | 0x800000) >> UInt32(23 - m + shift)
            exp = 0
        } else if exp >= 31 {
            return (0x1E << m) | ((1 << m) - 1)
        }
        return (UInt32(exp) << m) | man
    }

    static func packRGB9E5(_ r: Float, _ g: Float, _ b: Float) -> UInt32 {
        let maxv: Float = 65408
        let rc = min(max(r, 0), maxv), gc = min(max(g, 0), maxv), bc = min(max(b, 0), maxv)
        let m = max(rc, gc, bc)
        var exp = max(-16, Int(floor(log2(max(m, 1e-30))))) + 1 + 15
        var denom = powf(2, Float(exp - 15 - 9))
        if Int((m / denom).rounded()) == 512 { exp += 1; denom *= 2 }
        let rm = UInt32((rc / denom).rounded()), gm = UInt32((gc / denom).rounded()), bm = UInt32((bc / denom).rounded())
        return (rm & 511) | ((gm & 511) << 9) | ((bm & 511) << 18) | (UInt32(max(exp, 0)) << 27)
    }

    /// RGBA8 (non-premultiplied) image pixels → the bytes of (format, type), for image-source uploads.
    static func packFromRGBA8(_ px: [UInt8], count: Int, format: Int, type: Int) -> [UInt8]? {
        let n = components(format) ?? 4
        func channel(_ i: Int, _ k: Int) -> UInt8 {
            switch format {
            case GL.LUMINANCE, GL.RED, GL.RED_INTEGER: return px[i * 4]
            case GL.ALPHA: return px[i * 4 + 3]
            case GL.LUMINANCE_ALPHA: return k == 0 ? px[i * 4] : px[i * 4 + 3]
            default: return px[i * 4 + k]
            }
        }
        switch type {
        case GL.UNSIGNED_BYTE:
            if n == 4 { return px }
            var out = [UInt8](repeating: 0, count: count * n)
            for i in 0..<count { for k in 0..<n { out[i * n + k] = channel(i, k) } }
            return out
        case GL.FLOAT:
            var out = [UInt8](repeating: 0, count: count * n * 4)
            out.withUnsafeMutableBytes { o in
                let d = o.bindMemory(to: Float.self)
                for i in 0..<count { for k in 0..<n { d[i * n + k] = Float(channel(i, k)) / 255 } }
            }
            return out
        case GL.HALF_FLOAT, GL.HALF_FLOAT_OES:
            var out = [UInt8](repeating: 0, count: count * n * 2)
            out.withUnsafeMutableBytes { o in
                let d = o.bindMemory(to: UInt16.self)
                for i in 0..<count { for k in 0..<n { d[i * n + k] = Float16(Float(channel(i, k)) / 255).bitPattern } }
            }
            return out
        case GL.UNSIGNED_SHORT_4_4_4_4:
            var out = [UInt8](repeating: 0, count: count * 2)
            out.withUnsafeMutableBytes { o in
                let d = o.bindMemory(to: UInt16.self)
                for i in 0..<count {
                    let r = UInt16(px[i * 4]) >> 4, g = UInt16(px[i * 4 + 1]) >> 4, b = UInt16(px[i * 4 + 2]) >> 4, a = UInt16(px[i * 4 + 3]) >> 4
                    d[i] = (r << 12) | (g << 8) | (b << 4) | a
                }
            }
            return out
        case GL.UNSIGNED_SHORT_5_5_5_1:
            var out = [UInt8](repeating: 0, count: count * 2)
            out.withUnsafeMutableBytes { o in
                let d = o.bindMemory(to: UInt16.self)
                for i in 0..<count {
                    let r = UInt16(px[i * 4]) >> 3, g = UInt16(px[i * 4 + 1]) >> 3, b = UInt16(px[i * 4 + 2]) >> 3, a: UInt16 = px[i * 4 + 3] >= 128 ? 1 : 0
                    d[i] = (r << 11) | (g << 6) | (b << 1) | a
                }
            }
            return out
        case GL.UNSIGNED_SHORT_5_6_5:
            var out = [UInt8](repeating: 0, count: count * 2)
            out.withUnsafeMutableBytes { o in
                let d = o.bindMemory(to: UInt16.self)
                for i in 0..<count {
                    let r = UInt16(px[i * 4]) >> 3, g = UInt16(px[i * 4 + 1]) >> 2, b = UInt16(px[i * 4 + 2]) >> 3
                    d[i] = (r << 11) | (g << 5) | b
                }
            }
            return out
        default:
            return nil
        }
    }
}
