// WebGLTextures.swift
//
// WebGL (2026-10-22): texture objects — binding, parameters, image specification (texImage /
// texSubImage / texStorage / compressed / copyTex*), mipmap generation, and the per-draw
// completeness check (an incomplete texture samples as (0, 0, 0, 1), GL ES 3.0 §3.8.14).
//
// A GL texture is one Metal texture holding every level (and the 6 faces of a cube) at the base
// level's size; levels defined at another size or format make the texture mipmap-incomplete but
// keep their bytes out. Uploads go straight into the Metal texture (`replace`) unless the GPU may
// still read it, then through a staging buffer + blit in the command stream (GL's ordering).

import Foundation
import Metal

nonisolated struct WebGLPixels {
    /// Tightly packed rows, first row = GL row 0 (already flipped / premultiplied as requested).
    var bytes: [UInt8]
    var width: Int
    var height: Int
    var depth: Int = 1
}

extension WebGLContext {

    // MARK: Binding

    func createTexture() -> Int {
        let t = WebGLTextureObject(name: newName())
        textures[t.name] = t
        return t.name
    }

    func activeTexture(_ unit: Int) {
        let u = unit - GL.TEXTURE0
        guard u >= 0, u < units.count else { return error(GL.INVALID_ENUM) }
        activeUnit = u
    }

    func validTextureTarget(_ target: Int) -> Bool {
        target == GL.TEXTURE_2D || target == GL.TEXTURE_CUBE_MAP || (webgl2 && (target == GL.TEXTURE_3D || target == GL.TEXTURE_2D_ARRAY))
    }

    func bindTexture(_ target: Int, _ n: Int) {
        guard validTextureTarget(target) else { return error(GL.INVALID_ENUM) }
        var t: WebGLTextureObject?
        if n != 0 {
            guard let x = textures[n], !x.deleted else { return error(GL.INVALID_OPERATION) }
            if x.target != 0 && x.target != target { return error(GL.INVALID_OPERATION) }
            if x.target == 0 {
                x.target = target
                x.levels = Array(repeating: Array(repeating: nil, count: 16), count: x.faces)
                if target == GL.TEXTURE_CUBE_MAP || target == GL.TEXTURE_3D || target == GL.TEXTURE_2D_ARRAY { x.params.wrapR = GL.REPEAT }
            }
            t = x
        }
        switch target {
        case GL.TEXTURE_2D: units[activeUnit].tex2D = t
        case GL.TEXTURE_CUBE_MAP: units[activeUnit].cube = t
        case GL.TEXTURE_3D: units[activeUnit].tex3D = t
        default: units[activeUnit].tex2DArray = t
        }
    }

    func boundTexture(_ target: Int) -> WebGLTextureObject?? {
        switch target {
        case GL.TEXTURE_2D: return .some(units[activeUnit].tex2D)
        case GL.TEXTURE_CUBE_MAP: return .some(units[activeUnit].cube)
        case GL.TEXTURE_3D where webgl2: return .some(units[activeUnit].tex3D)
        case GL.TEXTURE_2D_ARRAY where webgl2: return .some(units[activeUnit].tex2DArray)
        default: return nil
        }
    }

    /// The texture an image target (TEXTURE_2D, a cube face, …) refers to, plus the face.
    func imageTarget(_ target: Int, dims: Int) -> (WebGLTextureObject, Int)? {
        var bindTarget = target
        var face = 0
        if target >= GL.TEXTURE_CUBE_MAP_POSITIVE_X && target < GL.TEXTURE_CUBE_MAP_POSITIVE_X + 6 && dims == 2 {
            bindTarget = GL.TEXTURE_CUBE_MAP
            face = target - GL.TEXTURE_CUBE_MAP_POSITIVE_X
        } else if dims == 2 && target != GL.TEXTURE_2D {
            error(GL.INVALID_ENUM); return nil
        } else if dims == 3 && target != GL.TEXTURE_3D && target != GL.TEXTURE_2D_ARRAY {
            error(GL.INVALID_ENUM); return nil
        }
        guard let bb = boundTexture(bindTarget) else { error(GL.INVALID_ENUM); return nil }
        guard let t = bb else { error(GL.INVALID_OPERATION); return nil }
        return (t, face)
    }

    func deleteTexture(_ n: Int) {
        guard let t = textures[n] else { return }
        t.deleted = true
        textures[n] = nil
        for i in units.indices {
            if units[i].tex2D === t { units[i].tex2D = nil }
            if units[i].cube === t { units[i].cube = nil }
            if units[i].tex3D === t { units[i].tex3D = nil }
            if units[i].tex2DArray === t { units[i].tex2DArray = nil }
        }
        for f in [drawFramebuffer, readFramebuffer].compactMap({ $0 }) {
            for i in f.colors.indices where f.colors[i].texture === t { f.colors[i] = WebGLAttachment() }
            if f.depth.texture === t { f.depth = WebGLAttachment() }
            if f.stencil.texture === t { f.stencil = WebGLAttachment() }
        }
    }

    // MARK: Parameters

    func texParameter(_ target: Int, _ pname: Int, int v: Int, float fv: Float) {
        guard let bb = boundTexture(target) else { return error(GL.INVALID_ENUM) }
        guard let t = bb else { return error(GL.INVALID_OPERATION) }
        applyParam(&t.params, pname, int: v, float: fv, texture: t)
    }

    func applyParam(_ p: inout WebGLSamplerParams, _ pname: Int, int v: Int, float fv: Float, texture: WebGLTextureObject?) {
        let wraps = [GL.REPEAT, GL.CLAMP_TO_EDGE, GL.MIRRORED_REPEAT]
        switch pname {
        case GL.TEXTURE_MIN_FILTER:
            guard [GL.NEAREST, GL.LINEAR, GL.NEAREST_MIPMAP_NEAREST, GL.LINEAR_MIPMAP_NEAREST, GL.NEAREST_MIPMAP_LINEAR, GL.LINEAR_MIPMAP_LINEAR].contains(v) else { return error(GL.INVALID_ENUM) }
            p.minFilter = v
        case GL.TEXTURE_MAG_FILTER:
            guard v == GL.NEAREST || v == GL.LINEAR else { return error(GL.INVALID_ENUM) }
            p.magFilter = v
        case GL.TEXTURE_WRAP_S: guard wraps.contains(v) else { return error(GL.INVALID_ENUM) }; p.wrapS = v
        case GL.TEXTURE_WRAP_T: guard wraps.contains(v) else { return error(GL.INVALID_ENUM) }; p.wrapT = v
        case GL.TEXTURE_WRAP_R where webgl2: guard wraps.contains(v) else { return error(GL.INVALID_ENUM) }; p.wrapR = v
        case GL.TEXTURE_MIN_LOD where webgl2: p.minLod = fv
        case GL.TEXTURE_MAX_LOD where webgl2: p.maxLod = fv
        case GL.TEXTURE_COMPARE_MODE where webgl2:
            guard v == GL.NONE || v == GL.COMPARE_REF_TO_TEXTURE else { return error(GL.INVALID_ENUM) }
            p.compareMode = v
        case GL.TEXTURE_COMPARE_FUNC where webgl2:
            guard Self.compareFuncs.contains(v) else { return error(GL.INVALID_ENUM) }
            p.compareFunc = v
        case GL.TEXTURE_MAX_ANISOTROPY_EXT where enabledExtensions.contains("EXT_texture_filter_anisotropic"):
            guard fv >= 1 else { return error(GL.INVALID_VALUE) }
            p.maxAnisotropy = min(fv, 16)
        case GL.TEXTURE_BASE_LEVEL where webgl2 && texture != nil:
            guard v >= 0 else { return error(GL.INVALID_VALUE) }
            texture!.baseLevel = v
        case GL.TEXTURE_MAX_LEVEL where webgl2 && texture != nil:
            guard v >= 0 else { return error(GL.INVALID_VALUE) }
            texture!.maxLevel = v
        default:
            error(GL.INVALID_ENUM)
        }
    }

    func getTexParameter(_ target: Int, _ pname: Int) -> Double? {
        guard let bb = boundTexture(target) else { error(GL.INVALID_ENUM); return nil }
        guard let t = bb else { error(GL.INVALID_OPERATION); return nil }
        let p = t.params
        switch pname {
        case GL.TEXTURE_MIN_FILTER: return Double(p.minFilter)
        case GL.TEXTURE_MAG_FILTER: return Double(p.magFilter)
        case GL.TEXTURE_WRAP_S: return Double(p.wrapS)
        case GL.TEXTURE_WRAP_T: return Double(p.wrapT)
        case GL.TEXTURE_WRAP_R where webgl2: return Double(p.wrapR)
        case GL.TEXTURE_MIN_LOD where webgl2: return Double(p.minLod)
        case GL.TEXTURE_MAX_LOD where webgl2: return Double(p.maxLod)
        case GL.TEXTURE_COMPARE_MODE where webgl2: return Double(p.compareMode)
        case GL.TEXTURE_COMPARE_FUNC where webgl2: return Double(p.compareFunc)
        case GL.TEXTURE_BASE_LEVEL where webgl2: return Double(t.baseLevel)
        case GL.TEXTURE_MAX_LEVEL where webgl2: return Double(t.maxLevel)
        case GL.TEXTURE_IMMUTABLE_FORMAT where webgl2: return t.immutable ? 1 : 0
        case GL.TEXTURE_IMMUTABLE_LEVELS where webgl2: return Double(t.immutableLevels)
        case GL.TEXTURE_MAX_ANISOTROPY_EXT where enabledExtensions.contains("EXT_texture_filter_anisotropic"): return Double(p.maxAnisotropy)
        default: error(GL.INVALID_ENUM); return nil
        }
    }

    // MARK: Allocation

    /// Ensures `t` has a Metal texture for its base size / format, reallocating when level 0 changes.
    @discardableResult
    func allocate(_ t: WebGLTextureObject, format: WebGLFormat, width: Int, height: Int, depth: Int, levels: Int? = nil, zeroFill: Bool = true) -> Bool {
        let isCube = t.target == GL.TEXTURE_CUBE_MAP
        let maxDim = max(width, height, t.target == GL.TEXTURE_3D ? depth : 1)
        let full = maxDim > 0 ? Int(log2(Double(maxDim))) + 1 : 1
        let count = levels ?? full
        if let tex = t.texture, t.format == format, t.width == width, t.height == height, t.depth == depth, t.levelCount == count, tex.pixelFormat == format.pixelFormat {
            return true
        }
        guard width > 0, height > 0, depth > 0 else {
            t.texture = nil; t.width = width; t.height = height; t.depth = depth; t.format = format
            return true
        }
        let d = MTLTextureDescriptor()
        d.pixelFormat = format.pixelFormat
        d.width = width
        d.height = height
        switch t.target {
        case GL.TEXTURE_CUBE_MAP: d.textureType = .typeCube
        case GL.TEXTURE_3D: d.textureType = .type3D; d.depth = depth
        case GL.TEXTURE_2D_ARRAY: d.textureType = .type2DArray; d.arrayLength = depth
        default: d.textureType = .type2D
        }
        d.mipmapLevelCount = max(1, min(count, full))
        var usage: MTLTextureUsage = [.shaderRead]
        if format.renderable && !format.isInteger || format.renderable { usage.insert(.renderTarget) }
        if t.target == GL.TEXTURE_3D { usage.remove(.renderTarget) }
        d.usage = usage
        d.storageMode = format.isDepth || format.isStencil ? .private : .shared
        d.swizzle = format.swizzle
        guard let tex = device.makeTexture(descriptor: d) else { error(GL.OUT_OF_MEMORY); return false }
        tex.label = "rn.webgl.tex\(t.name)"
        _ = isCube
        t.texture = tex
        t.format = format
        t.width = width
        t.height = height
        t.depth = depth
        t.levelCount = d.mipmapLevelCount
        t.generation += 1
        t.lastUse = 0
        endEncoderIfSamples(t)
        // WebGL: undefined texture contents read as zero. A shared texture is zeroed on the CPU (an
        // immediate write, ordered with the CPU uploads that follow); a private one (depth / stencil)
        // with a pass, after which uploads go through the command stream too.
        if zeroFill {
            clearNewImage(tex, format: format)
            if tex.storageMode == .private { t.lastUse = commandSerial }
        }
        return true
    }

    // MARK: Uploads

    /// Writes `pixels` into level / face (slice) of `t` at (x, y, z).
    func upload(_ t: WebGLTextureObject, level: Int, slice: Int, x: Int, y: Int, z: Int, w: Int, h: Int, d: Int, metalBytes: [UInt8], bytesPerPixel: Int) {
        guard let tex = t.texture, w > 0, h > 0, d > 0, level < tex.mipmapLevelCount else { return }
        let rowBytes = w * bytesPerPixel
        let imageBytes = rowBytes * h
        let inUse = t.lastUse >= commandSerial || t.lastUse > completed.serial
        if !inUse && tex.storageMode == .shared {
            metalBytes.withUnsafeBytes { raw in
                if tex.textureType == .type3D {
                    tex.replace(region: MTLRegionMake3D(x, y, z, w, h, d), mipmapLevel: level, slice: 0, withBytes: raw.baseAddress!,
                                bytesPerRow: rowBytes, bytesPerImage: imageBytes)
                } else {
                    for k in 0..<d {
                        tex.replace(region: MTLRegionMake2D(x, y, w, h), mipmapLevel: level, slice: slice + z + k,
                                    withBytes: raw.baseAddress! + k * imageBytes, bytesPerRow: rowBytes, bytesPerImage: imageBytes)
                    }
                }
            }
            return
        }
        // In the command stream: staging buffer + blit.
        guard let staging = metalBytes.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 4), options: .storageModeShared) }) else { return }
        endEncoder()
        recordInBuffer { cb in
            guard let blit = cb.makeBlitCommandEncoder() else { return }
            if tex.textureType == .type3D {
                blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: rowBytes, sourceBytesPerImage: imageBytes,
                          sourceSize: MTLSizeMake(w, h, d), to: tex, destinationSlice: 0, destinationLevel: level,
                          destinationOrigin: MTLOriginMake(x, y, z))
            } else {
                for k in 0..<d {
                    blit.copy(from: staging, sourceOffset: k * imageBytes, sourceBytesPerRow: rowBytes, sourceBytesPerImage: imageBytes,
                              sourceSize: MTLSizeMake(w, h, 1), to: tex, destinationSlice: slice + z + k, destinationLevel: level,
                              destinationOrigin: MTLOriginMake(x, y, 0))
                }
            }
            blit.endEncoding()
        }
        t.lastUse = commandSerial
    }

    /// Reads tightly packed source rows from client memory honouring the unpack state; nil = too small.
    func unpackClient(_ src: UnsafeRawBufferPointer, width: Int, height: Int, depth: Int, format: Int, type: Int, image: Bool) -> [UInt8]? {
        guard let bpp = WebGLFormats.sourcePixelSize(format: format, type: type) else { return nil }
        let rowLength = unpackRowLength > 0 ? unpackRowLength : width
        let imageHeight = unpackImageHeight > 0 ? unpackImageHeight : height
        let rowStride = MSLLayout.roundUp(rowLength * bpp, unpackAlignment)
        let imageStride = rowStride * imageHeight
        let skip = unpackSkipImages * imageStride + unpackSkipRows * rowStride + unpackSkipPixels * bpp
        let tight = width * bpp
        // GL ES 3.0 §3.7.1: the last row need not be padded.
        let needed = depth > 0 && height > 0 ? skip + (depth - 1) * imageStride + (height - 1) * rowStride + tight : 0
        guard src.count >= needed else { return nil }
        var out = [UInt8](repeating: 0, count: tight * height * depth)
        out.withUnsafeMutableBytes { o in
            for k in 0..<depth {
                for r in 0..<height {
                    let srcRow = unpackFlipY ? height - 1 - r : r
                    memcpy(o.baseAddress! + (k * height + r) * tight, src.baseAddress! + skip + k * imageStride + srcRow * rowStride, tight)
                }
            }
        }
        if unpackPremultiply && format == GL.RGBA && type == GL.UNSIGNED_BYTE { Self.premultiply(&out) }
        return out
    }

    static func premultiply(_ px: inout [UInt8]) {
        var i = 0
        while i + 3 < px.count {
            let a = UInt16(px[i + 3])
            if a != 255 {
                px[i] = UInt8((UInt16(px[i]) * a + 127) / 255)
                px[i + 1] = UInt8((UInt16(px[i + 1]) * a + 127) / 255)
                px[i + 2] = UInt8((UInt16(px[i + 2]) * a + 127) / 255)
            }
            i += 4
        }
    }

    enum PixelSource {
        case none
        case client(UnsafeRawBufferPointer, arrayKind: Int)
        case image(rgba: [UInt8], width: Int, height: Int, premultiplied: Bool)   // top row first
        case pbo(offset: Int)
    }

    /// texImage2D / texImage3D.
    func texImage(target: Int, level: Int, internalFormat: Int, width: Int, height: Int, depth: Int, border: Int,
                  format: Int, type: Int, source: PixelSource, dims: Int) {
        guard let (t, face) = imageTarget(target, dims: dims) else { return }
        if t.immutable { return error(GL.INVALID_OPERATION) }
        guard level >= 0, level < 16, width >= 0, height >= 0, depth >= 0, border == 0 else { return error(GL.INVALID_VALUE) }
        let maxSize = t.target == GL.TEXTURE_CUBE_MAP ? maxCubeMapSize : t.target == GL.TEXTURE_3D ? max3DTextureSize : maxTextureSize
        guard width <= maxSize >> level, height <= maxSize >> level else { return error(GL.INVALID_VALUE) }
        if t.target == GL.TEXTURE_CUBE_MAP && width != height { return error(GL.INVALID_VALUE) }
        // WebGL 1: internalformat must equal format and be unsized.
        if !webgl2 && internalFormat != format { return error(GL.INVALID_OPERATION) }
        guard let sized = sizedInternal(internalFormat, format: format, type: type) else { return }
        guard let fmt = WebGLFormats.info(sized) else { return error(GL.INVALID_ENUM) }
        if fmt.isDepth && (t.target != GL.TEXTURE_2D && !(webgl2 && t.target == GL.TEXTURE_2D_ARRAY)) { return error(GL.INVALID_OPERATION) }
        if fmt.isDepth && level != 0 && !webgl2 { return error(GL.INVALID_OPERATION) }
        if case .image = source, fmt.isDepth { return error(GL.INVALID_OPERATION) }
        // Bytes.
        var srcBytes: [UInt8]?
        switch source {
        case .none:
            srcBytes = nil
        case .client(let buf, let kind):
            if kind != 0 && kind != WebGLFormats.expectedArrayKind(type) && !(kind == 8 && type == GL.UNSIGNED_BYTE) {
                return error(GL.INVALID_OPERATION)
            }
            guard let b = unpackClient(buf, width: width, height: height, depth: max(depth, 1), format: format, type: type, image: false) else {
                return error(GL.INVALID_OPERATION)
            }
            srcBytes = b
        case .image(let rgba, let w, let h, let premul):
            var px = rgba
            if premul != unpackPremultiply {
                if unpackPremultiply { Self.premultiply(&px) } else { Self.unpremultiply(&px) }
            }
            if unpackFlipY { px = Self.flipRows(px, width: w, height: h, bpp: 4) }
            guard let packed = WebGLFormats.packFromRGBA8(px, count: w * h, format: format, type: type) else { return error(GL.INVALID_OPERATION) }
            srcBytes = packed
        case .pbo(let offset):
            guard let pb = pixelUnpackBuffer, let mb = pb.buffer else { return error(GL.INVALID_OPERATION) }
            let raw = UnsafeRawBufferPointer(start: mb.contents() + offset, count: max(0, pb.size - offset))
            guard offset >= 0, let b = unpackClient(raw, width: width, height: height, depth: max(depth, 1), format: format, type: type, image: false) else {
                return error(GL.INVALID_OPERATION)
            }
            srcBytes = b
        }
        let d = dims == 3 ? depth : 1
        // (Re)allocate on a level-0 respecification; other levels must fit the existing allocation.
        if level == 0 || t.texture == nil {
            let bw = level == 0 ? width : width << level, bh = level == 0 ? height : height << level
            let bd = dims == 3 && t.target == GL.TEXTURE_3D ? (level == 0 ? depth : depth << level) : d
            if !(t.format == fmt && t.width == bw && t.height == bh && t.depth == bd && t.texture != nil) {
                for f in 0..<t.levels.count { for l in 0..<16 { t.levels[f][l] = nil } }
                // Levels are zeroed as they are defined (below), not all at once.
                guard allocate(t, format: fmt, width: bw, height: bh, depth: bd, zeroFill: fmt.isDepth || fmt.isStencil) else { return }
            }
        }
        let fits = t.format == fmt && width == max(1, t.width >> level) && height == max(1, t.height >> level)
            && (t.target != GL.TEXTURE_3D || depth == max(1, t.depth >> level)) && (t.target != GL.TEXTURE_2D_ARRAY || depth == t.depth)
            && level < t.levelCount
        if t.levels.isEmpty { t.levels = Array(repeating: Array(repeating: nil, count: 16), count: t.faces) }
        t.levels[face][level] = (width, height, d, sized)
        t.generation += 1
        guard fits else { return }   // an inconsistent level: defined, never sampled
        if let srcBytes, width > 0, height > 0 {
            guard let metal = srcBytes.withUnsafeBytes({ WebGLFormats.convert($0, width: width, height: height * max(d, 1), format: format, type: type, to: fmt) }) else {
                return error(GL.INVALID_OPERATION)
            }
            upload(t, level: level, slice: t.target == GL.TEXTURE_CUBE_MAP ? face : 0, x: 0, y: 0, z: 0, w: width, h: height, d: max(d, 1),
                   metalBytes: metal, bytesPerPixel: fmt.metalBytes)
        } else if width > 0, height > 0, !(fmt.isDepth || fmt.isStencil), fmt.metalBytes > 0 {
            // A new level without data reads as zero.
            let zero = [UInt8](repeating: 0, count: width * height * max(d, 1) * fmt.metalBytes)
            upload(t, level: level, slice: t.target == GL.TEXTURE_CUBE_MAP ? face : 0, x: 0, y: 0, z: 0, w: width, h: height, d: max(d, 1),
                   metalBytes: zero, bytesPerPixel: fmt.metalBytes)
        }
    }

    func sizedInternal(_ internalFormat: Int, format: Int, type: Int) -> Int? {
        let unsized = [GL.RGBA, GL.RGB, GL.LUMINANCE, GL.ALPHA, GL.LUMINANCE_ALPHA, GL.DEPTH_COMPONENT, GL.DEPTH_STENCIL, GL.SRGB_EXT, GL.SRGB_ALPHA_EXT]
        if unsized.contains(internalFormat) {
            if !webgl2 {
                if type == GL.FLOAT && !enabledExtensions.contains("OES_texture_float") { error(GL.INVALID_ENUM); return nil }
                if type == GL.HALF_FLOAT_OES && !enabledExtensions.contains("OES_texture_half_float") { error(GL.INVALID_ENUM); return nil }
                if (format == GL.DEPTH_COMPONENT || format == GL.DEPTH_STENCIL) && !enabledExtensions.contains("WEBGL_depth_texture") { error(GL.INVALID_ENUM); return nil }
                if (format == GL.SRGB_EXT || format == GL.SRGB_ALPHA_EXT) && !enabledExtensions.contains("EXT_sRGB") { error(GL.INVALID_ENUM); return nil }
                if type == GL.HALF_FLOAT { error(GL.INVALID_ENUM); return nil }
            }
            guard let s = WebGLFormats.sizedFormat(internal: internalFormat, format: format, type: type) else {
                error(WebGLFormats.components(format) == nil ? GL.INVALID_ENUM : GL.INVALID_OPERATION)
                return nil
            }
            return s
        }
        guard webgl2 else { error(GL.INVALID_ENUM); return nil }
        guard WebGLFormats.info(internalFormat) != nil else { error(GL.INVALID_ENUM); return nil }
        return internalFormat
    }

    static func unpremultiply(_ px: inout [UInt8]) {
        var i = 0
        while i + 3 < px.count {
            let a = Int(px[i + 3])
            if a != 255 && a != 0 {
                px[i] = UInt8(min(255, (Int(px[i]) * 255 + a / 2) / a))
                px[i + 1] = UInt8(min(255, (Int(px[i + 1]) * 255 + a / 2) / a))
                px[i + 2] = UInt8(min(255, (Int(px[i + 2]) * 255 + a / 2) / a))
            }
            i += 4
        }
    }

    static func flipRows(_ px: [UInt8], width: Int, height: Int, bpp: Int) -> [UInt8] {
        var out = px
        let row = width * bpp
        px.withUnsafeBytes { s in
            out.withUnsafeMutableBytes { o in
                for r in 0..<height { memcpy(o.baseAddress! + r * row, s.baseAddress! + (height - 1 - r) * row, row) }
            }
        }
        return out
    }

    /// texSubImage2D / texSubImage3D.
    func texSubImage(target: Int, level: Int, x: Int, y: Int, z: Int, width: Int, height: Int, depth: Int,
                     format: Int, type: Int, source: PixelSource, dims: Int) {
        guard let (t, face) = imageTarget(target, dims: dims) else { return }
        guard level >= 0, level < 16, x >= 0, y >= 0, z >= 0, width >= 0, height >= 0, depth >= 0 else { return error(GL.INVALID_VALUE) }
        guard face < t.levels.count, let def = t.levels[face][level] else { return error(GL.INVALID_OPERATION) }
        guard x + width <= def.w, y + height <= def.h, (dims == 2 || z + depth <= def.d) else { return error(GL.INVALID_VALUE) }
        guard let fmt = WebGLFormats.info(def.format) else { return error(GL.INVALID_OPERATION) }
        var srcBytes: [UInt8]
        var w = width, h = height
        switch source {
        case .none: return error(GL.INVALID_VALUE)
        case .client(let buf, let kind):
            if kind != 0 && kind != WebGLFormats.expectedArrayKind(type) && !(kind == 8 && type == GL.UNSIGNED_BYTE) { return error(GL.INVALID_OPERATION) }
            guard let b = unpackClient(buf, width: width, height: height, depth: max(depth, 1), format: format, type: type, image: false) else {
                return error(GL.INVALID_OPERATION)
            }
            srcBytes = b
        case .image(let rgba, let iw, let ih, let premul):
            var px = rgba
            if premul != unpackPremultiply { if unpackPremultiply { Self.premultiply(&px) } else { Self.unpremultiply(&px) } }
            if unpackFlipY { px = Self.flipRows(px, width: iw, height: ih, bpp: 4) }
            guard let packed = WebGLFormats.packFromRGBA8(px, count: iw * ih, format: format, type: type) else { return error(GL.INVALID_OPERATION) }
            srcBytes = packed
            w = iw; h = ih
            guard x + w <= def.w, y + h <= def.h else { return error(GL.INVALID_VALUE) }
        case .pbo(let offset):
            guard let pb = pixelUnpackBuffer, let mb = pb.buffer, offset >= 0 else { return error(GL.INVALID_OPERATION) }
            let raw = UnsafeRawBufferPointer(start: mb.contents() + offset, count: max(0, pb.size - offset))
            guard let b = unpackClient(raw, width: width, height: height, depth: max(depth, 1), format: format, type: type, image: false) else {
                return error(GL.INVALID_OPERATION)
            }
            srcBytes = b
        }
        guard w > 0, h > 0 else { return }
        let fits = t.format == fmt && def.w == max(1, t.width >> level) && def.h == max(1, t.height >> level) && level < t.levelCount
        guard fits else { return }
        let d = dims == 3 ? max(depth, 1) : 1
        guard let metal = srcBytes.withUnsafeBytes({ WebGLFormats.convert($0, width: w, height: h * d, format: format, type: type, to: fmt) }) else {
            return error(GL.INVALID_OPERATION)
        }
        upload(t, level: level, slice: t.target == GL.TEXTURE_CUBE_MAP ? face : 0, x: x, y: y, z: z, w: w, h: h, d: d,
               metalBytes: metal, bytesPerPixel: fmt.metalBytes)
    }

    func texStorage(target: Int, levels: Int, internalFormat: Int, width: Int, height: Int, depth: Int, dims: Int) {
        guard let bb = boundTexture(target) else { return error(GL.INVALID_ENUM) }
        guard let t = bb else { return error(GL.INVALID_OPERATION) }
        if t.immutable { return error(GL.INVALID_OPERATION) }
        guard levels >= 1, width >= 1, height >= 1, depth >= 1 else { return error(GL.INVALID_VALUE) }
        if dims == 2 && (target == GL.TEXTURE_3D || target == GL.TEXTURE_2D_ARRAY) { return error(GL.INVALID_ENUM) }
        if dims == 3 && (target == GL.TEXTURE_2D || target == GL.TEXTURE_CUBE_MAP) { return error(GL.INVALID_ENUM) }
        guard let fmt = WebGLFormats.info(internalFormat), internalFormat != GL.RGBA, internalFormat != GL.RGB else { return error(GL.INVALID_ENUM) }
        let maxDim = max(width, height, target == GL.TEXTURE_3D ? depth : 1)
        guard levels <= Int(log2(Double(maxDim))) + 1 else { return error(GL.INVALID_OPERATION) }
        if target == GL.TEXTURE_CUBE_MAP && width != height { return error(GL.INVALID_VALUE) }
        let d = dims == 3 ? depth : 1
        guard allocate(t, format: fmt, width: width, height: height, depth: d, levels: levels) else { return }
        t.immutable = true
        t.immutableLevels = levels
        t.levels = Array(repeating: Array(repeating: nil, count: 16), count: t.faces)
        for f in 0..<t.faces {
            for l in 0..<levels {
                t.levels[f][l] = (max(1, width >> l), max(1, height >> l),
                                  target == GL.TEXTURE_3D ? max(1, depth >> l) : d, internalFormat)
            }
        }
    }

    // MARK: Compressed textures

    static func compressedFormat(_ f: Int) -> (MTLPixelFormat, blockW: Int, blockH: Int, blockBytes: Int)? {
        switch f {
        // ETC2 / EAC (WEBGL_compressed_texture_etc)
        case 0x9270: return (.eac_r11Unorm, 4, 4, 8)            // COMPRESSED_R11_EAC
        case 0x9271: return (.eac_r11Snorm, 4, 4, 8)
        case 0x9272: return (.eac_rg11Unorm, 4, 4, 16)
        case 0x9273: return (.eac_rg11Snorm, 4, 4, 16)
        case 0x9274: return (.etc2_rgb8, 4, 4, 8)               // COMPRESSED_RGB8_ETC2
        case 0x9275: return (.etc2_rgb8_srgb, 4, 4, 8)
        case 0x9276: return (.etc2_rgb8a1, 4, 4, 8)
        case 0x9277: return (.etc2_rgb8a1_srgb, 4, 4, 8)
        case 0x9278: return (.eac_rgba8, 4, 4, 16)              // COMPRESSED_RGBA8_ETC2_EAC
        case 0x9279: return (.eac_rgba8_srgb, 4, 4, 16)
        case 0x8D64: return (.etc2_rgb8, 4, 4, 8)               // ETC1_RGB8_OES (ETC1 ⊂ ETC2)
        // PVRTC
        case 0x8C00: return (.pvrtc_rgb_4bpp, 4, 4, 8)
        case 0x8C01: return (.pvrtc_rgb_2bpp, 8, 4, 8)
        case 0x8C02: return (.pvrtc_rgba_4bpp, 4, 4, 8)
        case 0x8C03: return (.pvrtc_rgba_2bpp, 8, 4, 8)
        default: break
        }
        // ASTC LDR (KHR_texture_compression_astc_ldr): 0x93B0… (+0x20 for sRGB)
        let astc: [(Int, Int, MTLPixelFormat, MTLPixelFormat)] = [
            (4, 4, .astc_4x4_ldr, .astc_4x4_srgb), (5, 4, .astc_5x4_ldr, .astc_5x4_srgb), (5, 5, .astc_5x5_ldr, .astc_5x5_srgb),
            (6, 5, .astc_6x5_ldr, .astc_6x5_srgb), (6, 6, .astc_6x6_ldr, .astc_6x6_srgb), (8, 5, .astc_8x5_ldr, .astc_8x5_srgb),
            (8, 6, .astc_8x6_ldr, .astc_8x6_srgb), (8, 8, .astc_8x8_ldr, .astc_8x8_srgb), (10, 5, .astc_10x5_ldr, .astc_10x5_srgb),
            (10, 6, .astc_10x6_ldr, .astc_10x6_srgb), (10, 8, .astc_10x8_ldr, .astc_10x8_srgb), (10, 10, .astc_10x10_ldr, .astc_10x10_srgb),
            (12, 10, .astc_12x10_ldr, .astc_12x10_srgb), (12, 12, .astc_12x12_ldr, .astc_12x12_srgb),
        ]
        if f >= 0x93B0 && f < 0x93B0 + astc.count { let a = astc[f - 0x93B0]; return (a.2, a.0, a.1, 16) }
        if f >= 0x93D0 && f < 0x93D0 + astc.count { let a = astc[f - 0x93D0]; return (a.3, a.0, a.1, 16) }
        return nil
    }

    func compressedTexImage(target: Int, level: Int, internalFormat: Int, width: Int, height: Int, data: UnsafeRawBufferPointer, sub: (x: Int, y: Int)?) {
        guard let (t, face) = imageTarget(target, dims: 2) else { return }
        guard let (pf, bw, bh, bb) = Self.compressedFormat(internalFormat) else { return error(GL.INVALID_ENUM) }
        let isPVR = [0x8C00, 0x8C01, 0x8C02, 0x8C03].contains(internalFormat)
        let blocksW = max(isPVR ? 2 : 1, (width + bw - 1) / bw), blocksH = max(isPVR ? 2 : 1, (height + bh - 1) / bh)
        let need = blocksW * blocksH * bb
        guard data.count == need || (isPVR && data.count >= need) else { return error(GL.INVALID_VALUE) }
        var fmt = WebGLFormat(sized: internalFormat, pixelFormat: pf, metalBytes: 0)
        fmt.renderable = false
        if sub == nil {
            if t.immutable { return error(GL.INVALID_OPERATION) }
            if level == 0 {
                for f in 0..<t.levels.count { for l in 0..<16 { t.levels[f][l] = nil } }
                guard allocate(t, format: fmt, width: width, height: height, depth: 1) else { return }
            }
            if t.levels.isEmpty { t.levels = Array(repeating: Array(repeating: nil, count: 16), count: t.faces) }
            t.levels[face][level] = (width, height, 1, internalFormat)
        }
        guard let tex = t.texture, level < tex.mipmapLevelCount, t.format?.sized == internalFormat else { return }
        let x = sub?.x ?? 0, y = sub?.y ?? 0
        let rowBytes = blocksW * bb
        let doReplace = {
            data.withUnsafeBytes { _ in }
            tex.replace(region: MTLRegionMake2D(x, y, width, height), mipmapLevel: level, slice: t.target == GL.TEXTURE_CUBE_MAP ? face : 0,
                        withBytes: data.baseAddress!, bytesPerRow: isPVR ? 0 : rowBytes, bytesPerImage: 0)
        }
        if t.lastUse >= commandSerial || t.lastUse > completed.serial {
            endEncoder()
            if let staging = device.makeBuffer(bytes: data.baseAddress!, length: max(data.count, 4), options: .storageModeShared) {
                let dslice = t.target == GL.TEXTURE_CUBE_MAP ? face : 0
                let rb = isPVR ? 0 : rowBytes
                recordInBuffer { cb in
                    guard let blit = cb.makeBlitCommandEncoder() else { return }
                    blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: rb, sourceBytesPerImage: need,
                              sourceSize: MTLSizeMake(width, height, 1), to: tex, destinationSlice: dslice,
                              destinationLevel: level, destinationOrigin: MTLOriginMake(x, y, 0))
                    blit.endEncoding()
                }
            }
            t.lastUse = commandSerial
        } else {
            doReplace()
        }
    }

    // MARK: Mipmaps

    func generateMipmap(_ target: Int) {
        guard let bb = boundTexture(target) else { return error(GL.INVALID_ENUM) }
        guard let t = bb, let tex = t.texture, let fmt = t.format, !t.levels.isEmpty else { return error(GL.INVALID_OPERATION) }
        for f in 0..<t.faces where t.levels[f][0] == nil { return error(GL.INVALID_OPERATION) }
        if !webgl2 && (!Self.isPOT(t.width) || !Self.isPOT(t.height)) { return error(GL.INVALID_OPERATION) }
        if fmt.isDepth || fmt.isStencil || fmt.isInteger || !fmt.filterable || fmt.metalBytes == 0 { return error(GL.INVALID_OPERATION) }
        if t.target == GL.TEXTURE_CUBE_MAP && t.width != t.height { return error(GL.INVALID_OPERATION) }
        let levels = t.immutable ? t.immutableLevels : t.levelCount
        for f in 0..<t.faces {
            for l in 1..<max(levels, 1) {
                t.levels[f][l] = (max(1, t.width >> l), max(1, t.height >> l), t.target == GL.TEXTURE_3D ? max(1, t.depth >> l) : t.depth, fmt.sized)
            }
        }
        guard tex.mipmapLevelCount > 1 else { return }
        endEncoder()
        recordInBuffer { cb in
            guard let blit = cb.makeBlitCommandEncoder() else { return }
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
        }
        t.lastUse = commandSerial
        t.generation += 1
    }

    static func isPOT(_ n: Int) -> Bool { n > 0 && (n & (n - 1)) == 0 }

    // MARK: Completeness (per draw)

    /// The Metal texture to bind for `t` under `p`, or nil when incomplete (bind the black stand-in).
    func completeTexture(_ t: WebGLTextureObject?, params p: WebGLSamplerParams, kind: GLSLSamplerKind) -> MTLTexture? {
        guard let t, !t.deleted, let tex = t.texture, let fmt = t.format, t.width > 0, t.height > 0, !t.levels.isEmpty else { return nil }
        // The sampler kind must match the texture target.
        switch kind.dim {
        case .d2: if t.target != GL.TEXTURE_2D { return nil }
        case .cube: if t.target != GL.TEXTURE_CUBE_MAP { return nil }
        case .d3: if t.target != GL.TEXTURE_3D { return nil }
        case .array2D: if t.target != GL.TEXTURE_2D_ARRAY { return nil }
        }
        let base = min(t.baseLevel, 15)
        for f in 0..<t.faces {
            guard let l0 = t.levels[f][base], l0.format == fmt.sized, l0.w == max(1, t.width >> base), l0.h == max(1, t.height >> base) else { return nil }
        }
        if p.usesMips {
            let maxDim = max(t.width, t.height, t.target == GL.TEXTURE_3D ? t.depth : 1) >> base
            let q = min(base + Int(log2(Double(max(maxDim, 1)))), t.maxLevel)
            if q >= tex.mipmapLevelCount { return nil }
            for f in 0..<t.faces {
                for l in base...max(base, q) {
                    guard let lv = t.levels[f][l], lv.format == fmt.sized, lv.w == max(1, t.width >> l), lv.h == max(1, t.height >> l) else { return nil }
                }
            }
        }
        if !webgl2 && (!Self.isPOT(t.width) || !Self.isPOT(t.height)) {
            if p.usesMips || p.wrapS != GL.CLAMP_TO_EDGE || p.wrapT != GL.CLAMP_TO_EDGE { return nil }
        }
        let linear = p.magFilter == GL.LINEAR || [GL.LINEAR, GL.LINEAR_MIPMAP_NEAREST, GL.NEAREST_MIPMAP_LINEAR, GL.LINEAR_MIPMAP_LINEAR].contains(p.minFilter)
        if fmt.isInteger && linear { return nil }
        if fmt.isFloat && linear && (fmt.pixelFormat == .rgba32Float || fmt.pixelFormat == .rg32Float || fmt.pixelFormat == .r32Float) {
            if !enabledExtensions.contains("OES_texture_float_linear") { return nil }
        }
        if fmt.isFloat && linear && !webgl2 && (fmt.pixelFormat == .rgba16Float) && !enabledExtensions.contains("OES_texture_half_float_linear") { return nil }
        if fmt.isDepth && !kind.isShadow && p.compareMode == GL.NONE && linear && webgl2 { return nil }
        if kind.isShadow != (fmt.isDepth && p.compareMode == GL.COMPARE_REF_TO_TEXTURE) && webgl2 && kind.isShadow { return nil }
        if kind.resultScalar != .float && !fmt.isInteger { return nil }
        if kind.resultScalar == .float && fmt.isInteger { return nil }
        if kind.resultScalar == .int && !fmt.isSigned { return nil }
        if kind.resultScalar == .uint && fmt.isSigned { return nil }
        t.lastUse = commandSerial
        return tex
    }
}
