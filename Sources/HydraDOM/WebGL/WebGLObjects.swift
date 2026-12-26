// WebGLObjects.swift
//
// WebGL (2026-10-22): the GL objects a context owns (buffers, textures, renderbuffers,
// framebuffers, shaders, programs, vertex arrays, samplers, queries, syncs) and the Metal
// resources behind them. Every object lives on the page's JS thread; the GPU only sees Metal
// objects, kept alive by the command buffers that use them.

import Foundation
import Metal

nonisolated class WebGLObject {
    let name: Int
    var deleted = false
    init(name: Int) { self.name = name }
}

// MARK: - Buffers

nonisolated final class WebGLBufferObject: WebGLObject {
    /// The current storage. Replaced (copy-on-write) when written while the GPU may still read it.
    var buffer: MTLBuffer?
    var size = 0
    var usage = GL.STATIC_DRAW
    /// The first target it was bound to (WebGL 2 §5.1: an element buffer stays one).
    var boundTarget = 0
    /// Serial of the last command buffer that read it (`WebGLContext.commandSerial`).
    var lastUse: UInt64 = 0
    /// Bumped by every write (index-range cache key).
    var version = 0
    var maxIndexCache: [Int: Int] = [:]     // (offset, count, type) hash → max index
    /// UNSIGNED_BYTE index buffers converted to UInt16 (Metal has no 8-bit indices), by version.
    var u16Copy: (version: Int, buffer: MTLBuffer)?

    var bytes: UnsafeMutableRawPointer? { buffer?.contents() }
}

// MARK: - Textures

nonisolated struct WebGLSamplerParams: Hashable {
    var minFilter = GL.NEAREST_MIPMAP_LINEAR
    var magFilter = GL.LINEAR
    var wrapS = GL.REPEAT
    var wrapT = GL.REPEAT
    var wrapR = GL.REPEAT
    var minLod: Float = -1000
    var maxLod: Float = 1000
    var compareMode = GL.NONE
    var compareFunc = GL.LEQUAL
    var maxAnisotropy: Float = 1

    var usesMips: Bool { minFilter != GL.NEAREST && minFilter != GL.LINEAR }
}

nonisolated final class WebGLTextureObject: WebGLObject {
    var target = 0                         // 0 until first bound
    var texture: MTLTexture?
    var format: WebGLFormat?
    var width = 0, height = 0, depth = 1   // level 0 (depth = layers for arrays, 6 faces for cubes are separate)
    var levelCount = 1                     // Metal levels allocated
    /// Defined images: [face][level] → size; nil when undefined.
    var levels: [[(w: Int, h: Int, d: Int, format: Int)?]] = []
    var params = WebGLSamplerParams()
    var baseLevel = 0
    var maxLevel = 1000
    var immutable = false
    var immutableLevels = 0
    var lastUse: UInt64 = 0
    /// Bumped on every respecification (framebuffer attachment caches).
    var generation = 0
    /// A view with the format's swizzle (luminance / alpha formats).
    var swizzledView: MTLTexture?

    var faces: Int { target == GL.TEXTURE_CUBE_MAP ? 6 : 1 }
}

// MARK: - Renderbuffers

nonisolated final class WebGLRenderbufferObject: WebGLObject {
    var texture: MTLTexture?
    var format: WebGLFormat?
    var internalFormat = GL.RGBA4
    var width = 0, height = 0
    var samples = 0
    var everBound = false
    var generation = 0
}

// MARK: - Framebuffers

nonisolated struct WebGLAttachment {
    var texture: WebGLTextureObject?
    var renderbuffer: WebGLRenderbufferObject?
    var level = 0
    var face = 0                 // cube face index
    var layer = 0                // 3D / array layer
    var isEmpty: Bool { texture == nil && renderbuffer == nil }

    var metalTexture: MTLTexture? { texture?.texture ?? renderbuffer?.texture }
    var format: WebGLFormat? { texture?.format ?? renderbuffer?.format }
    var samples: Int { renderbuffer?.samples ?? 0 }
    var size: (Int, Int) {
        if let t = texture { return (max(1, t.width >> level), max(1, t.height >> level)) }
        if let r = renderbuffer { return (r.width, r.height) }
        return (0, 0)
    }
    var objectName: Int { texture?.name ?? renderbuffer?.name ?? 0 }
}

nonisolated final class WebGLFramebufferObject: WebGLObject {
    var colors: [WebGLAttachment] = Array(repeating: WebGLAttachment(), count: 8)
    var depth = WebGLAttachment()
    var stencil = WebGLAttachment()
    /// DEPTH_STENCIL_ATTACHMENT was used (depth and stencil are the same image).
    var depthStencil = false
    var drawBuffers: [Int] = [GL.COLOR_ATTACHMENT0, 0, 0, 0, 0, 0, 0, 0]
    var readBuffer = GL.COLOR_ATTACHMENT0
    var everBound = false
}

// MARK: - Shaders / programs

nonisolated final class WebGLShaderObject: WebGLObject {
    let type: Int
    var source = ""
    var compiled = false
    var log = ""
    var ast: GLSLShaderAST?
    var attachedCount = 0
    init(name: Int, type: Int) { self.type = type; super.init(name: name) }
}

nonisolated final class WebGLProgramObject: WebGLObject {
    var vertex: WebGLShaderObject?
    var fragment: WebGLShaderObject?
    var attribBindings: [String: Int] = [:]
    var linked = false
    var linkLog = ""
    var linkCount = 0
    var validated = false
    var useCount = 0
    var linkedProgram: GLSLLinkedProgram?
    /// Uniform storage in the program's layout.
    var uniformData: [UInt8] = []
    /// Sampler unit per sampler slot (`linkedProgram.samplers`).
    var samplerUnits: [Int] = []
    /// getUniformLocation table: name → (leaf index, array element).
    var locationByName: [String: Int] = [:]
    var locations: [(leaf: Int, element: Int)] = []
    /// Uniform block bindings (block index → binding point).
    var blockBindings: [Int] = []
    /// Metal: the current link's compile (draws recorded earlier keep the one they captured).
    var compiled: WebGLCompiledProgram?
    /// Set while that compile may still be running; cleared once its result is folded in.
    var compileGroup: DispatchGroup?
    /// Transform feedback varyings (accepted, not implemented).
    var tfVaryings: [String] = []
    var tfMode = GL.SEPARATE_ATTRIBS
    /// Bumped by every successful link (uniform location objects from an older link are stale).
    var generation = 0
}

// MARK: - Vertex arrays

nonisolated struct WebGLVertexAttrib {
    var enabled = false
    var buffer: WebGLBufferObject?
    var size = 4
    var type = GL.FLOAT
    var normalized = false
    var integer = false
    var stride = 0              // as given (0 = tight)
    var offset = 0
    var divisor = 0

    var effectiveStride: Int {
        if stride != 0 { return stride }
        return size * WebGLVertexAttrib.typeSize(type, size: size)
    }
    static func typeSize(_ t: Int, size: Int) -> Int {
        switch t {
        case GL.BYTE, GL.UNSIGNED_BYTE: return 1
        case GL.SHORT, GL.UNSIGNED_SHORT, GL.HALF_FLOAT, GL.HALF_FLOAT_OES: return 2
        case GL.INT_2_10_10_10_REV, GL.UNSIGNED_INT_2_10_10_10_REV: return 1   // 4 bytes for size 4
        default: return 4
        }
    }
}

nonisolated final class WebGLVertexArrayObject: WebGLObject {
    var attribs: [WebGLVertexAttrib]
    var elementBuffer: WebGLBufferObject?
    var everBound = false
    init(name: Int, count: Int) {
        attribs = Array(repeating: WebGLVertexAttrib(), count: count)
        super.init(name: name)
    }
}

// MARK: - WebGL 2 objects

nonisolated final class WebGLSamplerObject: WebGLObject {
    var params = WebGLSamplerParams()
}

nonisolated final class WebGLQueryObject: WebGLObject {
    var target = 0
    var result: UInt64 = 0
    var available = false
    var serial: UInt64 = 0
}

nonisolated final class WebGLSyncObject: WebGLObject {
    var serial: UInt64 = 0
    var signaled = false
}

nonisolated final class WebGLTransformFeedbackObject: WebGLObject {
    var everBound = false
}

// MARK: - Pipeline key

nonisolated struct WebGLPipelineKey: Hashable {
    var colorFormats: [MTLPixelFormat]
    var depthFormat: MTLPixelFormat
    var stencilFormat: MTLPixelFormat
    var sampleCount: Int
    var blend: Bool
    var blendRGB: (src: Int, dst: Int, eq: Int)
    var blendAlpha: (src: Int, dst: Int, eq: Int)
    var writeMask: UInt8
    var alphaToCoverage: Bool
    var vertexLayout: [WebGLVertexLayoutEntry]
    var rasterDiscard: Bool

    static func == (a: WebGLPipelineKey, b: WebGLPipelineKey) -> Bool {
        a.colorFormats == b.colorFormats && a.depthFormat == b.depthFormat && a.stencilFormat == b.stencilFormat
            && a.sampleCount == b.sampleCount && a.blend == b.blend && a.blendRGB == b.blendRGB && a.blendAlpha == b.blendAlpha
            && a.writeMask == b.writeMask && a.alphaToCoverage == b.alphaToCoverage && a.vertexLayout == b.vertexLayout
            && a.rasterDiscard == b.rasterDiscard
    }
    func hash(into h: inout Hasher) {
        h.combine(colorFormats.map { $0.rawValue }); h.combine(depthFormat.rawValue); h.combine(stencilFormat.rawValue)
        h.combine(sampleCount); h.combine(blend); h.combine(blendRGB.src); h.combine(blendRGB.dst); h.combine(blendRGB.eq)
        h.combine(blendAlpha.src); h.combine(blendAlpha.dst); h.combine(blendAlpha.eq); h.combine(writeMask)
        h.combine(alphaToCoverage); h.combine(vertexLayout); h.combine(rasterDiscard)
    }
}

nonisolated struct WebGLVertexLayoutEntry: Hashable {
    var location: Int
    var format: UInt          // MTLVertexFormat raw value
    var offset: Int           // within the binding
    var stride: Int
    var stepFunction: UInt    // MTLVertexStepFunction raw
    var stepRate: Int
    var bufferIndex: Int
}
