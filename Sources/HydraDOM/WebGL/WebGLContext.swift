// WebGLContext.swift
//
// WebGL 1 / 2 on Metal (2026-10-22). One `WebGLContext` per `<canvas>.getContext('webgl'|'webgl2')`:
// the GL state machine, the object tables and the GL entry points (`WebGLBridge` decodes the JS
// calls into these). Drawing, render passes, pipelines and presentation are in
// `WebGLContextDraw.swift`; GLSL → MSL in `GLSLMetalEmitter.swift`.
//
// Threading: a context is used only on the thread that runs the page's JS (the page thread on
// JeffJS, main on JSC); Metal work is encoded there and committed at the end of the task that drew
// (`present`). Finished frames go to `CanvasBitmapStore` on main through `onPresent`.
//
// Conventions (see the emitter): Metal textures hold GL's rows in GL order (row 0 = y 0), so
// uploads, render targets, readPixels and sampling need no flip; only the presented canvas image
// is flipped (the present pass), and culling uses the opposite winding.

import Foundation
import Metal
import CoreGraphics

nonisolated final class WebGLContext {

    // MARK: Metal

    static let device: MTLDevice? = MTLCreateSystemDefaultDevice()
    let device: MTLDevice
    let queue: MTLCommandQueue

    // MARK: Identity

    let id: Int
    let webgl2: Bool
    struct Attributes {
        var alpha = true, depth = true, stencil = false, antialias = true
        var premultipliedAlpha = true, preserveDrawingBuffer = false
        var failIfMajorPerformanceCaveat = false
        var powerPreference = "default"
        var desynchronized = false
    }
    let attributes: Attributes
    /// Reads the canvas's current bitmap size (`width` / `height` attributes).
    var canvasSize: () -> (Int, Int)
    /// A finished frame (premultiplied RGBA8, top row first) for the canvas.
    var onPresent: ((CGImage) -> Void)?
    var contextLost = false

    // MARK: Errors

    private(set) var lastError = GL.NO_ERROR
    func error(_ e: Int) { if lastError == GL.NO_ERROR { lastError = e } }
    func takeError() -> Int { let e = lastError; lastError = GL.NO_ERROR; return e }

    // MARK: Objects

    private var nextName = 1
    func newName() -> Int { defer { nextName += 1 }; return nextName }
    var buffers: [Int: WebGLBufferObject] = [:]
    var textures: [Int: WebGLTextureObject] = [:]
    var renderbuffers: [Int: WebGLRenderbufferObject] = [:]
    var framebuffers: [Int: WebGLFramebufferObject] = [:]
    var shaders: [Int: WebGLShaderObject] = [:]
    var programs: [Int: WebGLProgramObject] = [:]
    var vertexArrays: [Int: WebGLVertexArrayObject] = [:]
    var samplers: [Int: WebGLSamplerObject] = [:]
    var queries: [Int: WebGLQueryObject] = [:]
    var syncs: [Int: WebGLSyncObject] = [:]
    var transformFeedbacks: [Int: WebGLTransformFeedbackObject] = [:]

    // MARK: Limits

    let limits: WebGLShaderLimits
    let maxTextureSize = WebGLSurfaceInfo.int("MAX_TEXTURE_SIZE", 16384)
    var maxCubeMapSize: Int { maxTextureSize }
    let max3DTextureSize = 2048
    let maxArrayLayers = 2048
    var maxRenderbufferSize: Int { maxTextureSize }
    let maxSamples = 4
    var maxVertexAttribs: Int { limits.maxVertexAttribs }

    // MARK: Bindings

    struct TextureUnit {
        var tex2D: WebGLTextureObject?
        var cube: WebGLTextureObject?
        var tex3D: WebGLTextureObject?
        var tex2DArray: WebGLTextureObject?
        var sampler: WebGLSamplerObject?
    }
    var units: [TextureUnit]
    var activeUnit = 0
    var arrayBuffer: WebGLBufferObject?
    var copyReadBuffer: WebGLBufferObject?
    var copyWriteBuffer: WebGLBufferObject?
    var pixelPackBuffer: WebGLBufferObject?
    var pixelUnpackBuffer: WebGLBufferObject?
    var uniformBuffer: WebGLBufferObject?
    var transformFeedbackBuffer: WebGLBufferObject?
    var uniformBindings: [(buffer: WebGLBufferObject?, offset: Int, size: Int)]
    let defaultVAO: WebGLVertexArrayObject
    var vao: WebGLVertexArrayObject
    var currentAttrib: [SIMD4<Float>]
    var currentAttribKind: [GLSLScalar]      // vertexAttrib4f / 4i / 4ui
    var program: WebGLProgramObject?
    var drawFramebuffer: WebGLFramebufferObject?
    var readFramebuffer: WebGLFramebufferObject?
    var renderbuffer: WebGLRenderbufferObject?
    var transformFeedback: WebGLTransformFeedbackObject?
    var defaultDrawBuffer = GL.BACK
    var defaultReadBuffer = GL.BACK
    var activeQueries: [Int: WebGLQueryObject] = [:]

    // MARK: Fixed-function state

    var blend = false, cullFace = false, depthTest = false, stencilTest = false, scissorTest = false
    var polygonOffsetFill = false, sampleAlphaToCoverage = false, sampleCoverage = false, dither = true
    var rasterizerDiscard = false
    var depthClamp = false
    var blendSrcRGB = GL.ONE, blendDstRGB = GL.ZERO, blendSrcAlpha = GL.ONE, blendDstAlpha = GL.ZERO
    var blendEqRGB = GL.FUNC_ADD, blendEqAlpha = GL.FUNC_ADD
    var blendColor: [Float] = [0, 0, 0, 0]
    var colorMask = [true, true, true, true]
    var depthMask = true
    var depthFunc = GL.LESS
    var depthRange: (Float, Float) = (0, 1)
    var clearColor: [Float] = [0, 0, 0, 0]
    var clearDepth: Float = 1
    var clearStencil = 0
    struct StencilFace {
        var function = GL.ALWAYS, ref = 0, valueMask = 0xFFFF_FFFF, writeMask = 0xFFFF_FFFF
        var fail = GL.KEEP, zfail = GL.KEEP, zpass = GL.KEEP
    }
    var stencilFront = StencilFace()
    var stencilBack = StencilFace()
    var cullFaceMode = GL.BACK
    var frontFace = GL.CCW
    var polygonOffsetFactor: Float = 0
    var polygonOffsetUnits: Float = 0
    var lineWidth: Float = 1
    var viewport: (Int, Int, Int, Int) = (0, 0, 0, 0)
    var scissor: (Int, Int, Int, Int) = (0, 0, 0, 0)
    var sampleCoverageValue: Float = 1
    var sampleCoverageInvert = false
    var generateMipmapHint = GL.DONT_CARE
    var derivativeHint = GL.DONT_CARE

    // Pixel store.
    var unpackAlignment = 4, packAlignment = 4
    var unpackFlipY = false, unpackPremultiply = false
    var unpackColorspaceConversion = GL.BROWSER_DEFAULT_WEBGL
    var unpackRowLength = 0, unpackImageHeight = 0, unpackSkipPixels = 0, unpackSkipRows = 0, unpackSkipImages = 0
    var packRowLength = 0, packSkipPixels = 0, packSkipRows = 0

    // MARK: Extensions

    var enabledExtensions: Set<String> = []
    var supportedExtensions: [String] {
        var e: [String]
        if webgl2 {
            e = ["EXT_color_buffer_float", "EXT_color_buffer_half_float", "EXT_float_blend", "EXT_texture_filter_anisotropic",
                 "OES_texture_float_linear", "WEBGL_compressed_texture_astc", "WEBGL_compressed_texture_etc",
                 "WEBGL_compressed_texture_etc1", "WEBGL_compressed_texture_pvrtc", "WEBKIT_WEBGL_compressed_texture_pvrtc",
                 "WEBGL_debug_renderer_info", "WEBGL_debug_shaders", "WEBGL_lose_context", "WEBGL_multi_draw",
                 "KHR_parallel_shader_compile", "EXT_clip_control", "EXT_depth_clamp", "EXT_polygon_offset_clamp",
                 "EXT_texture_mirror_clamp_to_edge", "WEBGL_polygon_mode", "OES_draw_buffers_indexed",
                 "WEBGL_provoking_vertex", "EXT_render_snorm", "OES_sample_variables", "OES_shader_multisample_interpolation",
                 "WEBGL_stencil_texturing", "WEBGL_clip_cull_distance", "EXT_conservative_depth", "WEBGL_blend_func_extended",
                 "EXT_texture_norm16", "WEBGL_render_shared_exponent"]
        } else {
            e = ["ANGLE_instanced_arrays", "EXT_blend_minmax", "EXT_color_buffer_half_float", "EXT_float_blend",
                 "EXT_frag_depth", "EXT_shader_texture_lod", "EXT_sRGB", "EXT_texture_filter_anisotropic",
                 "OES_element_index_uint", "OES_fbo_render_mipmap", "OES_standard_derivatives", "OES_texture_float",
                 "OES_texture_float_linear", "OES_texture_half_float", "OES_texture_half_float_linear", "OES_vertex_array_object",
                 "WEBGL_color_buffer_float", "WEBGL_compressed_texture_astc", "WEBGL_compressed_texture_etc",
                 "WEBGL_compressed_texture_etc1", "WEBGL_compressed_texture_pvrtc", "WEBKIT_WEBGL_compressed_texture_pvrtc",
                 "WEBGL_debug_renderer_info", "WEBGL_debug_shaders", "WEBGL_depth_texture", "WEBGL_draw_buffers",
                 "WEBGL_lose_context", "WEBGL_multi_draw", "KHR_parallel_shader_compile", "EXT_texture_mirror_clamp_to_edge",
                 "WEBGL_polygon_mode", "EXT_polygon_offset_clamp", "EXT_depth_clamp", "EXT_clip_control",
                 "WEBGL_blend_func_extended"]
        }
        return WebGLSurfaceInfo.extensions(webgl2: webgl2) ?? e
    }
    var shaderExtensions: Set<String> {
        webgl2 ? [] : ["OES_standard_derivatives", "EXT_shader_texture_lod", "EXT_frag_depth", "EXT_draw_buffers"]
    }

    // MARK: Default framebuffer

    var dbWidth = 0, dbHeight = 0
    var dbColor: MTLTexture?
    var dbResolve: MTLTexture?
    var dbDepthStencil: MTLTexture?
    /// `antialias` is a hint: a drawing buffer over 4 M pixels (a desktop page at 3x) is not multisampled — 4x MSAA
    /// of a 3840 × 4000 buffer alone is 250 MB.
    var dbSamples: Int { attributes.antialias && dbWidth * dbHeight <= 4_194_304 ? maxSamples : 1 }

    // MARK: Encoding state (WebGLContextDraw.swift)

    /// The Metal side (WebGLRenderThread.swift); this side only records into it.
    let gpu: WebGLGPUWorker
    var recordedSinceCommit = false
    let queuedCommits = DispatchSemaphore(value: WebGLRenderThread.maxQueuedCommits)
    /// Key of the render pass the recorded commands have open (nil = none).
    var encoderTargetKey: String?
    var encoderDraws = 0
    var encoderIsOffscreenDefault = false
    /// Clears waiting for the next pass on a target (key → values).
    var pendingClears: [String: PendingClear] = [:]
    struct PendingClear {
        var color: [Float]?
        var depth: Float?
        var stencil: Int?
    }
    /// Serial of the command buffer being recorded; completed serials are written by completion handlers.
    var commandSerial: UInt64 = 1
    let completed: WebGLCompletion
    let createdAt = CFAbsoluteTimeGetCurrent()
    var presentCount = 0
    var dirtySincePresent = false
    var uniformRing: WebGLRingBuffer
    var depthStencilStates: [[Int]: MTLDepthStencilState] = [:]
    var lastDepthStencilKey: [Int] = []
    var lastDepthStencilState: MTLDepthStencilState?
    /// Recorded commands not yet handed to the WebGL thread (`sendRecordBatch`).
    var recordBatch: [(WebGLGPUWorker) -> Void] = []
    var samplerStates: [WebGLSamplerParams: MTLSamplerState] = [:]
    var clearPipelines: [String: MTLRenderPipelineState] = [:]

    // MARK: Init

    init?(id: Int, webgl2: Bool, attributes: Attributes, canvasSize: @escaping () -> (Int, Int)) {
        guard let device = Self.device, let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        let done = WebGLCompletion()
        completed = done
        gpu = WebGLGPUWorker(queue: queue, completed: done)
        self.id = id
        self.webgl2 = webgl2
        self.attributes = attributes
        self.canvasSize = canvasSize
        limits = WebGLSurfaceInfo.limits
        units = Array(repeating: TextureUnit(), count: limits.maxCombinedTextureImageUnits)
        uniformBindings = Array(repeating: (nil, 0, 0), count: 24)
        defaultVAO = WebGLVertexArrayObject(name: 0, count: limits.maxVertexAttribs)
        vao = defaultVAO
        currentAttrib = Array(repeating: SIMD4<Float>(0, 0, 0, 1), count: limits.maxVertexAttribs)
        currentAttribKind = Array(repeating: .float, count: limits.maxVertexAttribs)
        uniformRing = WebGLRingBuffer(device: device)
        queue.label = "rn.webgl.\(id)"
        let (w, h) = canvasSize()
        resizeDrawingBuffer(w, h)
        viewport = (0, 0, dbWidth, dbHeight)
        scissor = (0, 0, dbWidth, dbHeight)
    }

    // MARK: Object lookup helpers

    func buffer(_ n: Int) -> WebGLBufferObject? { n == 0 ? nil : buffers[n] }
    func texture(_ n: Int) -> WebGLTextureObject? { n == 0 ? nil : textures[n] }

    /// The buffer bound to `target`, or nil (INVALID_ENUM for an unknown target).
    func boundBuffer(_ target: Int) -> WebGLBufferObject?? {
        switch target {
        case GL.ARRAY_BUFFER: return .some(arrayBuffer)
        case GL.ELEMENT_ARRAY_BUFFER: return .some(vao.elementBuffer)
        case GL.COPY_READ_BUFFER where webgl2: return .some(copyReadBuffer)
        case GL.COPY_WRITE_BUFFER where webgl2: return .some(copyWriteBuffer)
        case GL.PIXEL_PACK_BUFFER where webgl2: return .some(pixelPackBuffer)
        case GL.PIXEL_UNPACK_BUFFER where webgl2: return .some(pixelUnpackBuffer)
        case GL.UNIFORM_BUFFER where webgl2: return .some(uniformBuffer)
        case GL.TRANSFORM_FEEDBACK_BUFFER where webgl2: return .some(transformFeedbackBuffer)
        default: return nil
        }
    }

    // MARK: Buffers

    func createBuffer() -> Int {
        let b = WebGLBufferObject(name: newName())
        buffers[b.name] = b
        return b.name
    }

    func bindBuffer(_ target: Int, _ name: Int) {
        guard boundBuffer(target) != nil else { return error(GL.INVALID_ENUM) }
        var b: WebGLBufferObject?
        if name != 0 {
            guard let x = buffers[name], !x.deleted else { return error(GL.INVALID_OPERATION) }
            // WebGL §5.1 / WebGL 2 §5.1: an element array buffer can't be bound to other targets and vice versa.
            if x.boundTarget != 0 {
                let isElement = x.boundTarget == GL.ELEMENT_ARRAY_BUFFER
                if isElement != (target == GL.ELEMENT_ARRAY_BUFFER) { return error(GL.INVALID_OPERATION) }
            } else {
                x.boundTarget = target
            }
            b = x
        }
        switch target {
        case GL.ARRAY_BUFFER: arrayBuffer = b
        case GL.ELEMENT_ARRAY_BUFFER: vao.elementBuffer = b
        case GL.COPY_READ_BUFFER: copyReadBuffer = b
        case GL.COPY_WRITE_BUFFER: copyWriteBuffer = b
        case GL.PIXEL_PACK_BUFFER: pixelPackBuffer = b
        case GL.PIXEL_UNPACK_BUFFER: pixelUnpackBuffer = b
        case GL.UNIFORM_BUFFER: uniformBuffer = b
        case GL.TRANSFORM_FEEDBACK_BUFFER: transformFeedbackBuffer = b
        default: break
        }
    }

    func bindBufferBase(_ target: Int, _ index: Int, _ name: Int) {
        bindBufferRange(target, index, name, 0, -1)
    }

    func bindBufferRange(_ target: Int, _ index: Int, _ name: Int, _ offset: Int, _ size: Int) {
        guard target == GL.UNIFORM_BUFFER || target == GL.TRANSFORM_FEEDBACK_BUFFER else { return error(GL.INVALID_ENUM) }
        let b = name == 0 ? nil : buffers[name]
        if name != 0 && (b == nil || b!.deleted) { return error(GL.INVALID_OPERATION) }
        if target == GL.UNIFORM_BUFFER {
            guard index >= 0, index < uniformBindings.count else { return error(GL.INVALID_VALUE) }
            if size >= 0 && (size <= 0 || offset % 16 != 0) && b != nil { return error(GL.INVALID_VALUE) }
            uniformBindings[index] = (b, offset, size)
            uniformBuffer = b
        } else {
            transformFeedbackBuffer = b
        }
        b.map { if $0.boundTarget == 0 { $0.boundTarget = target } }
    }

    /// Replaces the storage of `b` when the GPU may still read the current one.
    private func ensureWritable(_ b: WebGLBufferObject, preserve: Bool) {
        guard let old = b.buffer else { return }
        let inUse = b.lastUse >= commandSerial || b.lastUse > completed.serial
        guard inUse else { return }
        guard let fresh = device.makeBuffer(length: max(old.length, 4), options: .storageModeShared) else { return }
        if preserve { memcpy(fresh.contents(), old.contents(), min(old.length, b.size)) }
        b.buffer = fresh
    }

    func bufferData(_ target: Int, size: Int, data: UnsafeRawBufferPointer?, usage: Int) {
        guard let bb = boundBuffer(target) else { return error(GL.INVALID_ENUM) }
        guard let b = bb else { return error(GL.INVALID_OPERATION) }
        guard size >= 0 else { return error(GL.INVALID_VALUE) }
        let usages = [GL.STREAM_DRAW, GL.STATIC_DRAW, GL.DYNAMIC_DRAW, GL.STREAM_READ, GL.STREAM_COPY, GL.STATIC_READ,
                      GL.STATIC_COPY, GL.DYNAMIC_READ, GL.DYNAMIC_COPY]
        guard usages.contains(usage), webgl2 || usage == GL.STREAM_DRAW || usage == GL.STATIC_DRAW || usage == GL.DYNAMIC_DRAW else {
            return error(GL.INVALID_ENUM)
        }
        guard size <= 1 << 30 else { return error(GL.OUT_OF_MEMORY) }
        let length = max(size, 4)
        if let old = b.buffer, old.length == length, !(b.lastUse >= commandSerial || b.lastUse > completed.serial) {
            // reuse
        } else {
            guard let nb = device.makeBuffer(length: length, options: .storageModeShared) else { return error(GL.OUT_OF_MEMORY) }
            b.buffer = nb
        }
        let p = b.buffer!.contents()
        if let data, data.count > 0 { memcpy(p, data.baseAddress!, min(size, data.count)) } else { memset(p, 0, length) }
        b.size = size
        b.usage = usage
        b.version += 1
        b.maxIndexCache.removeAll()
    }

    func bufferSubData(_ target: Int, offset: Int, data: UnsafeRawBufferPointer) {
        guard let bb = boundBuffer(target) else { return error(GL.INVALID_ENUM) }
        guard let b = bb else { return error(GL.INVALID_OPERATION) }
        guard offset >= 0 else { return error(GL.INVALID_VALUE) }
        guard offset + data.count <= b.size else { return error(GL.INVALID_VALUE) }
        guard data.count > 0 else { return }
        ensureWritable(b, preserve: true)
        memcpy(b.buffer!.contents() + offset, data.baseAddress!, data.count)
        b.version += 1
        b.maxIndexCache.removeAll()
    }

    func copyBufferSubData(_ readTarget: Int, _ writeTarget: Int, _ readOffset: Int, _ writeOffset: Int, _ size: Int) {
        guard let rb = boundBuffer(readTarget), let wb = boundBuffer(writeTarget) else { return error(GL.INVALID_ENUM) }
        guard let r = rb, let w = wb else { return error(GL.INVALID_OPERATION) }
        guard readOffset >= 0, writeOffset >= 0, size >= 0, readOffset + size <= r.size, writeOffset + size <= w.size else { return error(GL.INVALID_VALUE) }
        if r === w && abs(readOffset - writeOffset) < size { return error(GL.INVALID_VALUE) }
        guard size > 0 else { return }
        ensureWritable(w, preserve: true)
        memmove(w.buffer!.contents() + writeOffset, r.buffer!.contents() + readOffset, size)
        w.version += 1
        w.maxIndexCache.removeAll()
    }

    /// WebGL 2 getBufferSubData: waits for the GPU writes that are not done (none here: all writes are CPU).
    func getBufferSubData(_ target: Int, _ offset: Int, _ out: UnsafeMutableRawBufferPointer) {
        guard let bb = boundBuffer(target) else { return error(GL.INVALID_ENUM) }
        guard let b = bb else { return error(GL.INVALID_OPERATION) }
        guard offset >= 0, offset + out.count <= b.size else { return error(GL.INVALID_VALUE) }
        if out.count > 0 { memcpy(out.baseAddress!, b.buffer!.contents() + offset, out.count) }
    }

    func deleteBuffer(_ n: Int) {
        guard let b = buffers[n] else { return }
        b.deleted = true
        buffers[n] = nil
        if arrayBuffer === b { arrayBuffer = nil }
        if vao.elementBuffer === b { vao.elementBuffer = nil }
        for i in vao.attribs.indices where vao.attribs[i].buffer === b { vao.attribs[i].buffer = nil }
        if copyReadBuffer === b { copyReadBuffer = nil }
        if copyWriteBuffer === b { copyWriteBuffer = nil }
        if pixelPackBuffer === b { pixelPackBuffer = nil }
        if pixelUnpackBuffer === b { pixelUnpackBuffer = nil }
        if uniformBuffer === b { uniformBuffer = nil }
        for i in uniformBindings.indices where uniformBindings[i].buffer === b { uniformBindings[i] = (nil, 0, 0) }
    }

    // MARK: Vertex attributes

    func enableVertexAttribArray(_ i: Int, _ on: Bool) {
        guard i >= 0, i < maxVertexAttribs else { return error(GL.INVALID_VALUE) }
        vao.attribs[i].enabled = on
    }

    func vertexAttribPointer(_ i: Int, size: Int, type: Int, normalized: Bool, stride: Int, offset: Int, integer: Bool) {
        guard i >= 0, i < maxVertexAttribs else { return error(GL.INVALID_VALUE) }
        let validTypes = integer ? [GL.BYTE, GL.UNSIGNED_BYTE, GL.SHORT, GL.UNSIGNED_SHORT, GL.INT, GL.UNSIGNED_INT]
            : [GL.BYTE, GL.UNSIGNED_BYTE, GL.SHORT, GL.UNSIGNED_SHORT, GL.FLOAT] + (webgl2 ? [GL.INT, GL.UNSIGNED_INT, GL.HALF_FLOAT, GL.INT_2_10_10_10_REV, GL.UNSIGNED_INT_2_10_10_10_REV] : [])
        guard validTypes.contains(type) else { return error(GL.INVALID_ENUM) }
        guard size >= 1, size <= 4 else { return error(GL.INVALID_VALUE) }
        if (type == GL.INT_2_10_10_10_REV || type == GL.UNSIGNED_INT_2_10_10_10_REV) && size != 4 { return error(GL.INVALID_OPERATION) }
        guard stride >= 0, stride <= 255, offset >= 0 else { return error(GL.INVALID_VALUE) }
        let ts = WebGLVertexAttrib.typeSize(type, size: size)
        if offset % ts != 0 || stride % ts != 0 { return error(GL.INVALID_OPERATION) }
        if arrayBuffer == nil && offset != 0 { return error(GL.INVALID_OPERATION) }
        vao.attribs[i].buffer = arrayBuffer
        vao.attribs[i].size = size
        vao.attribs[i].type = type
        vao.attribs[i].normalized = normalized
        vao.attribs[i].integer = integer
        vao.attribs[i].stride = stride
        vao.attribs[i].offset = offset
    }

    func vertexAttribDivisor(_ i: Int, _ d: Int) {
        guard i >= 0, i < maxVertexAttribs else { return error(GL.INVALID_VALUE) }
        vao.attribs[i].divisor = d
    }

    func vertexAttrib(_ i: Int, _ v: SIMD4<Float>, kind: GLSLScalar) {
        guard i >= 0, i < maxVertexAttribs else { return error(GL.INVALID_VALUE) }
        currentAttrib[i] = v
        currentAttribKind[i] = kind
    }

    func createVertexArray() -> Int {
        let v = WebGLVertexArrayObject(name: newName(), count: maxVertexAttribs)
        vertexArrays[v.name] = v
        return v.name
    }

    func bindVertexArray(_ n: Int) {
        if n == 0 { vao = defaultVAO; return }
        guard let v = vertexArrays[n], !v.deleted else { return error(GL.INVALID_OPERATION) }
        v.everBound = true
        vao = v
    }

    func deleteVertexArray(_ n: Int) {
        guard let v = vertexArrays[n] else { return }
        v.deleted = true
        vertexArrays[n] = nil
        if vao === v { vao = defaultVAO }
    }

    // MARK: Capabilities

    func setCapability(_ cap: Int, _ on: Bool) {
        switch cap {
        case GL.BLEND: blend = on
        case GL.CULL_FACE: cullFace = on
        case GL.DEPTH_TEST: depthTest = on
        case GL.STENCIL_TEST: stencilTest = on
        case GL.SCISSOR_TEST: scissorTest = on
        case GL.POLYGON_OFFSET_FILL: polygonOffsetFill = on
        case GL.SAMPLE_ALPHA_TO_COVERAGE: sampleAlphaToCoverage = on
        case GL.SAMPLE_COVERAGE: sampleCoverage = on
        case GL.DITHER: dither = on
        case GL.RASTERIZER_DISCARD where webgl2: rasterizerDiscard = on
        case 0x864F where enabledExtensions.contains("EXT_depth_clamp"): depthClamp = on
        case 0x2A02 where enabledExtensions.contains("WEBGL_polygon_mode"): break
        default: error(GL.INVALID_ENUM)
        }
    }

    func isEnabled(_ cap: Int) -> Bool {
        switch cap {
        case GL.BLEND: return blend
        case GL.CULL_FACE: return cullFace
        case GL.DEPTH_TEST: return depthTest
        case GL.STENCIL_TEST: return stencilTest
        case GL.SCISSOR_TEST: return scissorTest
        case GL.POLYGON_OFFSET_FILL: return polygonOffsetFill
        case GL.SAMPLE_ALPHA_TO_COVERAGE: return sampleAlphaToCoverage
        case GL.SAMPLE_COVERAGE: return sampleCoverage
        case GL.DITHER: return dither
        case GL.RASTERIZER_DISCARD where webgl2: return rasterizerDiscard
        case 0x864F where enabledExtensions.contains("EXT_depth_clamp"): return depthClamp
        case 0x2A02 where enabledExtensions.contains("WEBGL_polygon_mode"): return false
        default: error(GL.INVALID_ENUM); return false
        }
    }

    static func validBlendFactor(_ f: Int) -> Bool {
        [GL.ZERO, GL.ONE, GL.SRC_COLOR, GL.ONE_MINUS_SRC_COLOR, GL.SRC_ALPHA, GL.ONE_MINUS_SRC_ALPHA, GL.DST_ALPHA,
         GL.ONE_MINUS_DST_ALPHA, GL.DST_COLOR, GL.ONE_MINUS_DST_COLOR, GL.SRC_ALPHA_SATURATE, GL.CONSTANT_COLOR,
         GL.ONE_MINUS_CONSTANT_COLOR, GL.CONSTANT_ALPHA, GL.ONE_MINUS_CONSTANT_ALPHA].contains(f)
    }

    func blendFuncSeparate(_ sr: Int, _ dr: Int, _ sa: Int, _ da: Int) {
        guard Self.validBlendFactor(sr), Self.validBlendFactor(dr), Self.validBlendFactor(sa), Self.validBlendFactor(da) else {
            return error(GL.INVALID_ENUM)
        }
        // WebGL §6.13: constant color and constant alpha can't be mixed.
        let cc = [GL.CONSTANT_COLOR, GL.ONE_MINUS_CONSTANT_COLOR], ca = [GL.CONSTANT_ALPHA, GL.ONE_MINUS_CONSTANT_ALPHA]
        if (cc.contains(sr) && ca.contains(dr)) || (ca.contains(sr) && cc.contains(dr)) { return error(GL.INVALID_OPERATION) }
        blendSrcRGB = sr; blendDstRGB = dr; blendSrcAlpha = sa; blendDstAlpha = da
    }

    func blendEquationSeparate(_ rgb: Int, _ alpha: Int) {
        let ok: (Int) -> Bool = { [GL.FUNC_ADD, GL.FUNC_SUBTRACT, GL.FUNC_REVERSE_SUBTRACT, GL.MIN, GL.MAX].contains($0) }
        guard ok(rgb), ok(alpha) else { return error(GL.INVALID_ENUM) }
        if !webgl2 && !enabledExtensions.contains("EXT_blend_minmax") && (rgb == GL.MIN || rgb == GL.MAX || alpha == GL.MIN || alpha == GL.MAX) {
            return error(GL.INVALID_ENUM)
        }
        blendEqRGB = rgb; blendEqAlpha = alpha
    }

    static let compareFuncs: Set<Int> = [GL.NEVER, GL.LESS, GL.EQUAL, GL.LEQUAL, GL.GREATER, GL.NOTEQUAL, GL.GEQUAL, GL.ALWAYS]
    static let stencilOps: Set<Int> = [GL.ZERO, GL.KEEP, GL.REPLACE, GL.INCR, GL.DECR, GL.INVERT, GL.INCR_WRAP, GL.DECR_WRAP]

    func stencilFuncSeparate(_ face: Int, _ fn: Int, _ ref: Int, _ mask: Int) {
        guard Self.compareFuncs.contains(fn) else { return error(GL.INVALID_ENUM) }
        guard [GL.FRONT, GL.BACK, GL.FRONT_AND_BACK].contains(face) else { return error(GL.INVALID_ENUM) }
        if face != GL.BACK { stencilFront.function = fn; stencilFront.ref = ref; stencilFront.valueMask = mask }
        if face != GL.FRONT { stencilBack.function = fn; stencilBack.ref = ref; stencilBack.valueMask = mask }
    }

    func stencilOpSeparate(_ face: Int, _ fail: Int, _ zfail: Int, _ zpass: Int) {
        guard Self.stencilOps.contains(fail), Self.stencilOps.contains(zfail), Self.stencilOps.contains(zpass) else { return error(GL.INVALID_ENUM) }
        guard [GL.FRONT, GL.BACK, GL.FRONT_AND_BACK].contains(face) else { return error(GL.INVALID_ENUM) }
        if face != GL.BACK { stencilFront.fail = fail; stencilFront.zfail = zfail; stencilFront.zpass = zpass }
        if face != GL.FRONT { stencilBack.fail = fail; stencilBack.zfail = zfail; stencilBack.zpass = zpass }
    }

    func stencilMaskSeparate(_ face: Int, _ mask: Int) {
        guard [GL.FRONT, GL.BACK, GL.FRONT_AND_BACK].contains(face) else { return error(GL.INVALID_ENUM) }
        if face != GL.BACK { stencilFront.writeMask = mask }
        if face != GL.FRONT { stencilBack.writeMask = mask }
    }

    // MARK: Pixel store

    func pixelStorei(_ p: Int, _ v: Int) {
        switch p {
        case GL.UNPACK_ALIGNMENT, GL.PACK_ALIGNMENT:
            guard [1, 2, 4, 8].contains(v) else { return error(GL.INVALID_VALUE) }
            if p == GL.UNPACK_ALIGNMENT { unpackAlignment = v } else { packAlignment = v }
        case GL.UNPACK_FLIP_Y_WEBGL: unpackFlipY = v != 0
        case GL.UNPACK_PREMULTIPLY_ALPHA_WEBGL: unpackPremultiply = v != 0
        case GL.UNPACK_COLORSPACE_CONVERSION_WEBGL:
            guard v == GL.BROWSER_DEFAULT_WEBGL || v == GL.NONE else { return error(GL.INVALID_ENUM) }
            unpackColorspaceConversion = v
        case GL.UNPACK_ROW_LENGTH where webgl2: guard v >= 0 else { return error(GL.INVALID_VALUE) }; unpackRowLength = v
        case GL.UNPACK_IMAGE_HEIGHT where webgl2: guard v >= 0 else { return error(GL.INVALID_VALUE) }; unpackImageHeight = v
        case GL.UNPACK_SKIP_PIXELS where webgl2: guard v >= 0 else { return error(GL.INVALID_VALUE) }; unpackSkipPixels = v
        case GL.UNPACK_SKIP_ROWS where webgl2: guard v >= 0 else { return error(GL.INVALID_VALUE) }; unpackSkipRows = v
        case GL.UNPACK_SKIP_IMAGES where webgl2: guard v >= 0 else { return error(GL.INVALID_VALUE) }; unpackSkipImages = v
        case GL.PACK_ROW_LENGTH where webgl2: guard v >= 0 else { return error(GL.INVALID_VALUE) }; packRowLength = v
        case GL.PACK_SKIP_PIXELS where webgl2: guard v >= 0 else { return error(GL.INVALID_VALUE) }; packSkipPixels = v
        case GL.PACK_SKIP_ROWS where webgl2: guard v >= 0 else { return error(GL.INVALID_VALUE) }; packSkipRows = v
        default: error(GL.INVALID_ENUM)
        }
    }

    // MARK: Shaders

    func createShader(_ type: Int) -> Int {
        guard type == GL.VERTEX_SHADER || type == GL.FRAGMENT_SHADER else { error(GL.INVALID_ENUM); return 0 }
        let s = WebGLShaderObject(name: newName(), type: type)
        shaders[s.name] = s
        return s.name
    }

    func shaderSource(_ n: Int, _ src: String) {
        guard let s = shaders[n] else { return error(GL.INVALID_VALUE) }
        s.source = src
    }

    func compileShader(_ n: Int) {
        guard let s = shaders[n] else { return error(GL.INVALID_VALUE) }
        let stage: GLSLShaderStage = s.type == GL.VERTEX_SHADER ? .vertex : .fragment
        // WebGL 1 enables extension built-ins only when the page has called getExtension.
        var exts = Set<String>()
        for e in shaderExtensions where enabledExtensions.contains(e == "EXT_draw_buffers" ? "WEBGL_draw_buffers" : e) { exts.insert(e) }
        let r = GLSLParser.compile(s.source, stage: stage, supportedExtensions: exts, limits: limits, webgl2: webgl2)
        s.ast = r.ast
        s.compiled = r.ast != nil
        s.log = r.log
        if WebGLDebug.enabled && !s.compiled {
            WebGLDebug.log("compile failed: \(r.log.prefix(400))")
            let path = NSTemporaryDirectory() + "webgl-shader-\(n).glsl"
            try? s.source.write(toFile: path, atomically: true, encoding: .utf8)
            WebGLDebug.log("source (\(s.source.utf8.count) bytes) → \(path)")
        }
    }

    func deleteShader(_ n: Int) {
        guard let s = shaders[n] else { return }
        s.deleted = true
        if s.attachedCount == 0 { shaders[n] = nil }
    }

    func attachShader(_ p: Int, _ s: Int) {
        guard let prog = programs[p], let sh = shaders[s] else { return error(GL.INVALID_VALUE) }
        if sh.type == GL.VERTEX_SHADER {
            guard prog.vertex == nil else { return error(GL.INVALID_OPERATION) }
            prog.vertex = sh
        } else {
            guard prog.fragment == nil else { return error(GL.INVALID_OPERATION) }
            prog.fragment = sh
        }
        sh.attachedCount += 1
    }

    func detachShader(_ p: Int, _ s: Int) {
        guard let prog = programs[p], let sh = shaders[s] else { return error(GL.INVALID_VALUE) }
        if prog.vertex === sh { prog.vertex = nil } else if prog.fragment === sh { prog.fragment = nil } else { return error(GL.INVALID_OPERATION) }
        sh.attachedCount -= 1
        if sh.deleted && sh.attachedCount == 0 { shaders[s] = nil }
    }

    // MARK: Programs

    func createProgram() -> Int {
        let p = WebGLProgramObject(name: newName())
        programs[p.name] = p
        return p.name
    }

    func deleteProgram(_ n: Int) {
        guard let p = programs[n] else { return }
        p.deleted = true
        if program !== p {
            programs[n] = nil
            for s in [p.vertex, p.fragment] { if let s { s.attachedCount -= 1; if s.deleted && s.attachedCount == 0 { shaders[s.name] = nil } } }
        }
    }

    func bindAttribLocation(_ p: Int, _ index: Int, _ name: String) {
        guard let prog = programs[p] else { return error(GL.INVALID_VALUE) }
        guard index >= 0, index < maxVertexAttribs else { return error(GL.INVALID_VALUE) }
        if name.hasPrefix("gl_") || name.hasPrefix("webgl_") || name.hasPrefix("_webgl_") { return error(GL.INVALID_OPERATION) }
        prog.attribBindings[name] = index
    }

    func linkProgram(_ n: Int) {
        guard let p = programs[n] else { return error(GL.INVALID_VALUE) }
        p.linkCount += 1
        p.linked = false
        p.linkLog = ""
        p.compiled = nil; p.compileGroup = nil
        guard let vs = p.vertex, let fs = p.fragment else {
            p.linkLog = "ERROR: Program must have a vertex and a fragment shader attached.\n"
            return
        }
        guard let va = vs.ast, let fa = fs.ast, vs.compiled, fs.compiled else {
            p.linkLog = "ERROR: One or more attached shaders not successfully compiled\n"
            return
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        let linked = GLSLMetalLinker.link(vs: va, fs: fa, attribBindings: p.attribBindings, maxAttribs: maxVertexAttribs)
        guard linked.ok else {
            p.linkLog = linked.log
            if WebGLDebug.enabled { WebGLDebug.log("link failed: \(linked.log)") }
            return
        }
        // Uniform storage + locations.
        p.linkedProgram = linked
        p.uniformData = [UInt8](repeating: 0, count: linked.uniformBufferSize)
        p.samplerUnits = Array(repeating: 0, count: linked.samplers.count)
        p.locationByName = [:]
        p.locations = []
        for (li, leaf) in linked.leaves.enumerated() {
            func add(_ name: String, _ el: Int) {
                p.locationByName[name] = p.locations.count
                p.locations.append((li, el))
            }
            if leaf.arraySize > 1 || leaf.name.hasSuffix("]") {
                add(leaf.baseName, 0)
                for i in 0..<leaf.arraySize { add("\(leaf.baseName)[\(i)]", i) }
            } else {
                add(leaf.name, 0)
            }
        }
        p.blockBindings = Array(repeating: 0, count: linked.blocks.count)
        p.generation += 1
        p.linked = true
        let translateMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        // Metal compile, off this thread; the first draw (on the WebGL thread) waits for it.
        let compiled = WebGLCompiledProgram()
        let group = compiled.group
        group.enter()
        p.compiled = compiled
        p.compileGroup = group
        let opts = MTLCompileOptions()
        opts.mathMode = .safe
        opts.languageVersion = .version3_1
        let source = linked.source
        let start = CFAbsoluteTimeGetCurrent()
        device.makeLibrary(source: source, options: opts) { lib, err in
            if let lib {
                compiled.library = lib
                compiled.vertexFunction = lib.makeFunction(name: "rn_vertex")
                compiled.fragmentFunction = lib.makeFunction(name: "rn_fragment")
            }
            if lib == nil || compiled.vertexFunction == nil || compiled.fragmentFunction == nil {
                compiled.error = err.map { "\($0)" } ?? "Metal library has no entry points"
            }
            if WebGLDebug.enabled {
                WebGLDebug.log(String(format: "program %d translated %.1fms, metal %.1fms%@", n, translateMs,
                                      (CFAbsoluteTimeGetCurrent() - start) * 1000, lib == nil ? " FAILED \(err.map { "\($0)" } ?? "")" : ""))
                if lib == nil { WebGLDebug.log(source) }
            }
            group.leave()
        }
    }

    /// Waits for the program's Metal compile; a failure turns the link into a failed one.
    /// With `block` false a compile still running is assumed to succeed (the WebGL thread waits for it
    /// and skips the program's draws if it fails).
    @discardableResult
    func waitForCompile(_ p: WebGLProgramObject, block: Bool = true) -> Bool {
        if let g = p.compileGroup {
            if block { g.wait() } else if g.wait(timeout: .now()) != .success { return p.linked }
            p.compileGroup = nil
            if let e = p.compiled?.error {
                p.linked = false
                p.linkLog = "ERROR: internal shader translation error\n" + e + "\n"
                return false
            }
        }
        return p.linked
    }

    func useProgram(_ n: Int) {
        if n == 0 { setProgram(nil); return }
        guard let p = programs[n], !p.deleted else { return error(GL.INVALID_OPERATION) }
        guard p.linked else { return error(GL.INVALID_OPERATION) }
        setProgram(p)
    }

    private func setProgram(_ p: WebGLProgramObject?) {
        if let old = program, old !== p, old.deleted {
            programs[old.name] = nil
        }
        program = p
    }

    func uniformLocation(_ p: Int, _ name: String) -> Int {
        guard let prog = programs[p] else { error(GL.INVALID_VALUE); return -1 }
        guard prog.linked else { error(GL.INVALID_OPERATION); return -1 }
        if name.hasPrefix("gl_") || name.hasPrefix("webgl_") || name.hasPrefix("_webgl_") { return -1 }
        return prog.locationByName[name] ?? -1
    }

    func attribLocation(_ p: Int, _ name: String) -> Int {
        guard let prog = programs[p] else { error(GL.INVALID_VALUE); return -1 }
        guard prog.linked, let lp = prog.linkedProgram else { error(GL.INVALID_OPERATION); return -1 }
        return lp.attributes.first { $0.name == name && $0.active }?.location ?? -1
    }

    // MARK: Uniform writes

    enum UniformValue {
        case floats(UnsafeBufferPointer<Float>)
        case ints(UnsafeBufferPointer<Int32>)
        case uints(UnsafeBufferPointer<UInt32>)
    }

    /// `uniform{1,2,3,4}{f,i,ui}[v]` / `uniformMatrix*fv`: `components` per element (matrices: cols × rows).
    func setUniform(location: Int, generation: Int, value: UniformValue, components: Int, matrix: (cols: Int, rows: Int)?, transpose: Bool) {
        guard let p = program else { return error(GL.INVALID_OPERATION) }
        guard location >= 0 else { return }   // null location: silently ignored
        guard generation == p.generation, location < p.locations.count, let lp = p.linkedProgram else { return error(GL.INVALID_OPERATION) }
        let (li, el) = p.locations[location]
        let leaf = lp.leaves[li]
        let t = leaf.type
        // Type check (GL ES 2.0 §2.10.4 / ES 3.0 §2.12.6).
        let count: Int
        switch value {
        case .floats(let b): count = b.count
        case .ints(let b): count = b.count
        case .uints(let b): count = b.count
        }
        guard count > 0, count % components == 0 else { return error(GL.INVALID_VALUE) }
        var elements = count / components
        if let m = matrix {
            guard let (c, r) = t.matrixDims, c == m.cols, r == m.rows else { return error(GL.INVALID_OPERATION) }
            if transpose && !webgl2 { return error(GL.INVALID_VALUE) }
        } else {
            if t.isMatrix { return error(GL.INVALID_OPERATION) }
            if let k = t.samplerKind {
                guard components == 1, case .ints = value else { return error(GL.INVALID_OPERATION) }
                _ = k
            } else {
                guard (t.vectorSize ?? 0) == components else { return error(GL.INVALID_OPERATION) }
                switch (t.scalar, value) {
                case (.float?, .floats), (.int?, .ints), (.uint?, .uints), (.bool?, _): break
                default: return error(GL.INVALID_OPERATION)
                }
            }
        }
        if elements > 1 && leaf.arraySize == 1 && !leaf.name.hasSuffix("]") { return error(GL.INVALID_OPERATION) }
        elements = min(elements, leaf.arraySize - el)
        guard elements > 0 else { return }
        if t.isSampler {
            guard case .ints(let b) = value else { return }
            for i in 0..<elements {
                let unit = Int(b[i])
                guard unit >= 0, unit < limits.maxCombinedTextureImageUnits else { return error(GL.INVALID_VALUE) }
                p.samplerUnits[leaf.samplerIndex + el + i] = unit
            }
            return
        }
        p.uniformData.withUnsafeMutableBytes { raw in
            let base = raw.baseAddress!
            for i in 0..<elements {
                let off = leaf.offset + (el + i) * leaf.stride
                if let (c, r) = t.matrixDims {
                    guard case .floats(let b) = value else { return }
                    let cs = MSLLayout.columnStride(rows: r)
                    for ci in 0..<c {
                        for ri in 0..<r {
                            let srcIndex = i * c * r + (transpose ? ri * c + ci : ci * r + ri)
                            base.storeBytes(of: b[srcIndex], toByteOffset: off + ci * cs + ri * 4, as: Float.self)
                        }
                    }
                    continue
                }
                let n = components
                switch t.scalar {
                case .bool?:
                    for k in 0..<n {
                        var nz = false
                        switch value {
                        case .floats(let b): nz = b[i * n + k] != 0
                        case .ints(let b): nz = b[i * n + k] != 0
                        case .uints(let b): nz = b[i * n + k] != 0
                        }
                        base.storeBytes(of: UInt8(nz ? 1 : 0), toByteOffset: off + k, as: UInt8.self)
                    }
                default:
                    switch value {
                    case .floats(let b): for k in 0..<n { base.storeBytes(of: b[i * n + k], toByteOffset: off + k * 4, as: Float.self) }
                    case .ints(let b): for k in 0..<n { base.storeBytes(of: b[i * n + k], toByteOffset: off + k * 4, as: Int32.self) }
                    case .uints(let b): for k in 0..<n { base.storeBytes(of: b[i * n + k], toByteOffset: off + k * 4, as: UInt32.self) }
                    }
                }
            }
        }
    }

    /// getUniform: the value at a location, as floats / ints / bools (JS converts by type).
    func getUniform(program pn: Int, location: Int, generation: Int) -> (type: GLSLType, values: [Double])? {
        guard let p = programs[pn], p.linked, let lp = p.linkedProgram else { error(GL.INVALID_OPERATION); return nil }
        guard generation == p.generation, location >= 0, location < p.locations.count else { error(GL.INVALID_OPERATION); return nil }
        let (li, el) = p.locations[location]
        let leaf = lp.leaves[li]
        let t = leaf.type
        if t.isSampler { return (t, [Double(p.samplerUnits[leaf.samplerIndex + el])]) }
        var out: [Double] = []
        p.uniformData.withUnsafeBytes { raw in
            let off = leaf.offset + el * leaf.stride
            if let (c, r) = t.matrixDims {
                let cs = MSLLayout.columnStride(rows: r)
                for ci in 0..<c { for ri in 0..<r { out.append(Double(raw.load(fromByteOffset: off + ci * cs + ri * 4, as: Float.self))) } }
                return
            }
            let n = t.vectorSize ?? 1
            for k in 0..<n {
                switch t.scalar {
                case .bool?: out.append(raw.load(fromByteOffset: off + k, as: UInt8.self) != 0 ? 1 : 0)
                case .int?: out.append(Double(raw.load(fromByteOffset: off + k * 4, as: Int32.self)))
                case .uint?: out.append(Double(raw.load(fromByteOffset: off + k * 4, as: UInt32.self)))
                default: out.append(Double(raw.load(fromByteOffset: off + k * 4, as: Float.self)))
                }
            }
        }
        return (t, out)
    }

    // MARK: Framebuffers / renderbuffers

    func createFramebuffer() -> Int {
        let f = WebGLFramebufferObject(name: newName())
        framebuffers[f.name] = f
        return f.name
    }

    func bindFramebuffer(_ target: Int, _ n: Int) {
        var f: WebGLFramebufferObject?
        if n != 0 {
            guard let x = framebuffers[n], !x.deleted else { return error(GL.INVALID_OPERATION) }
            x.everBound = true
            f = x
        }
        switch target {
        case GL.FRAMEBUFFER: drawFramebuffer = f; readFramebuffer = f
        case GL.DRAW_FRAMEBUFFER where webgl2: drawFramebuffer = f
        case GL.READ_FRAMEBUFFER where webgl2: readFramebuffer = f
        default: error(GL.INVALID_ENUM)
        }
    }

    func deleteFramebuffer(_ n: Int) {
        guard let f = framebuffers[n] else { return }
        f.deleted = true
        framebuffers[n] = nil
        if drawFramebuffer === f { drawFramebuffer = nil }
        if readFramebuffer === f { readFramebuffer = nil }
    }

    func createRenderbuffer() -> Int {
        let r = WebGLRenderbufferObject(name: newName())
        renderbuffers[r.name] = r
        return r.name
    }

    func bindRenderbuffer(_ target: Int, _ n: Int) {
        guard target == GL.RENDERBUFFER else { return error(GL.INVALID_ENUM) }
        if n == 0 { renderbuffer = nil; return }
        guard let r = renderbuffers[n], !r.deleted else { return error(GL.INVALID_OPERATION) }
        r.everBound = true
        renderbuffer = r
    }

    func deleteRenderbuffer(_ n: Int) {
        guard let r = renderbuffers[n] else { return }
        r.deleted = true
        renderbuffers[n] = nil
        if renderbuffer === r { renderbuffer = nil }
        // Detach from the bound framebuffers (GL ES 2.0 §4.4.3).
        for f in [drawFramebuffer, readFramebuffer].compactMap({ $0 }) { detach(r, from: f) }
    }

    private func detach(_ r: WebGLRenderbufferObject, from f: WebGLFramebufferObject) {
        for i in f.colors.indices where f.colors[i].renderbuffer === r { f.colors[i] = WebGLAttachment() }
        if f.depth.renderbuffer === r { f.depth = WebGLAttachment() }
        if f.stencil.renderbuffer === r { f.stencil = WebGLAttachment() }
    }

    private func floatColorRenderable(_ internalFormat: Int) -> Bool {
        switch internalFormat {
        case GL.R16F, GL.RG16F, GL.RGBA16F:
            return enabledExtensions.contains("EXT_color_buffer_float") || enabledExtensions.contains("EXT_color_buffer_half_float")
        case GL.R32F, GL.RG32F, GL.RGBA32F, GL.R11F_G11F_B10F:
            return enabledExtensions.contains("EXT_color_buffer_float")
        default:
            return false
        }
    }

    func renderbufferFormat(_ internalFormat: Int) -> WebGLFormat? {
        let colorFloat = webgl2 ? floatColorRenderable(internalFormat)
            : enabledExtensions.contains("WEBGL_color_buffer_float") || enabledExtensions.contains("EXT_color_buffer_half_float")
        return WebGLFormats.renderbufferFormat(internalFormat, webgl2: webgl2, colorBufferFloat: colorFloat)
    }

    func renderbufferSampleCounts(_ format: WebGLFormat) -> [Int] {
        if format.isInteger { return [] }
        if !format.isFloat { return [maxSamples] }
        switch format.pixelFormat {
        case .r32Float, .rg32Float, .rgba32Float:
            if !device.supports32BitMSAA { return [] }
        default:
            break
        }
        return [maxSamples, 2].filter { device.supportsTextureSampleCount($0) }
    }

    func renderbufferStorage(_ target: Int, samples: Int, internalFormat: Int, width: Int, height: Int) {
        guard target == GL.RENDERBUFFER else { return error(GL.INVALID_ENUM) }
        guard let r = renderbuffer else { return error(GL.INVALID_OPERATION) }
        guard let f = renderbufferFormat(internalFormat) else {
            return error(GL.INVALID_ENUM)
        }
        guard width >= 0, height >= 0, width <= maxRenderbufferSize, height <= maxRenderbufferSize else { return error(GL.INVALID_VALUE) }
        guard samples >= 0, samples <= maxSamples else { return error(GL.INVALID_OPERATION) }
        var allocatedSamples = samples == 0 ? 0 : (samples <= 2 ? 2 : 4)
        if samples > 0 && f.isFloat {
            guard let supported = renderbufferSampleCounts(f).last(where: { $0 >= samples }) else {
                return error(GL.INVALID_OPERATION)
            }
            allocatedSamples = supported
        }
        if f.isInteger && samples > 0 { return error(GL.INVALID_OPERATION) }
        r.internalFormat = internalFormat
        r.format = f
        r.width = width
        r.height = height
        r.samples = allocatedSamples
        r.generation += 1
        r.texture = nil
        guard width > 0, height > 0 else { return }
        let d = MTLTextureDescriptor()
        d.pixelFormat = f.pixelFormat
        d.width = width
        d.height = height
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        if r.samples > 1 {
            d.textureType = .type2DMultisample
            d.sampleCount = r.samples
        }
        guard let t = device.makeTexture(descriptor: d) else { return error(GL.OUT_OF_MEMORY) }
        t.label = "rn.webgl.rb\(r.name)"
        r.texture = t
        // A new renderbuffer image is uninitialized; WebGL requires it to read as 0: clear it.
        clearNewImage(t, format: f)
    }

    func framebufferRenderbuffer(_ target: Int, _ attachment: Int, _ rbTarget: Int, _ rbName: Int) {
        guard let f = framebufferFor(target) else { return }
        guard rbTarget == GL.RENDERBUFFER else { return error(GL.INVALID_ENUM) }
        var r: WebGLRenderbufferObject?
        if rbName != 0 {
            guard let x = renderbuffers[rbName], !x.deleted, x.everBound else { return error(GL.INVALID_OPERATION) }
            r = x
        }
        let a = WebGLAttachment(texture: nil, renderbuffer: r)
        setAttachment(f, attachment, a)
    }

    func framebufferTexture(_ target: Int, _ attachment: Int, texTarget: Int, _ texName: Int, level: Int, layer: Int) {
        guard let f = framebufferFor(target) else { return }
        var t: WebGLTextureObject?
        var face = 0
        if texName != 0 {
            guard let x = textures[texName], !x.deleted else { return error(GL.INVALID_OPERATION) }
            t = x
            if texTarget == -1 {
                // framebufferTextureLayer
                guard x.target == GL.TEXTURE_3D || x.target == GL.TEXTURE_2D_ARRAY else { return error(GL.INVALID_OPERATION) }
            } else if texTarget == GL.TEXTURE_2D {
                guard x.target == GL.TEXTURE_2D else { return error(GL.INVALID_OPERATION) }
            } else if texTarget >= GL.TEXTURE_CUBE_MAP_POSITIVE_X && texTarget < GL.TEXTURE_CUBE_MAP_POSITIVE_X + 6 {
                guard x.target == GL.TEXTURE_CUBE_MAP else { return error(GL.INVALID_OPERATION) }
                face = texTarget - GL.TEXTURE_CUBE_MAP_POSITIVE_X
            } else {
                return error(GL.INVALID_ENUM)
            }
            guard level >= 0, level < 16 else { return error(GL.INVALID_VALUE) }
            if !webgl2 && level != 0 && !enabledExtensions.contains("OES_fbo_render_mipmap") { return error(GL.INVALID_VALUE) }
        }
        let a = WebGLAttachment(texture: t, renderbuffer: nil, level: level, face: face, layer: max(layer, 0))
        setAttachment(f, attachment, a)
    }

    private func framebufferFor(_ target: Int) -> WebGLFramebufferObject? {
        let f: WebGLFramebufferObject?
        switch target {
        case GL.FRAMEBUFFER, GL.DRAW_FRAMEBUFFER where webgl2: f = drawFramebuffer
        case GL.READ_FRAMEBUFFER where webgl2: f = readFramebuffer
        default: error(GL.INVALID_ENUM); return nil
        }
        guard let f else { error(GL.INVALID_OPERATION); return nil }
        return f
    }

    private func setAttachment(_ f: WebGLFramebufferObject, _ attachment: Int, _ a: WebGLAttachment) {
        endEncoderIfTargets(f)
        switch attachment {
        case GL.DEPTH_ATTACHMENT: f.depth = a; f.depthStencil = false
        case GL.STENCIL_ATTACHMENT: f.stencil = a; f.depthStencil = false
        case GL.DEPTH_STENCIL_ATTACHMENT: f.depth = a; f.stencil = a; f.depthStencil = true
        default:
            let i = attachment - GL.COLOR_ATTACHMENT0
            let maxColor = webgl2 || enabledExtensions.contains("WEBGL_draw_buffers") ? limits.maxDrawBuffers : 1
            guard i >= 0, i < maxColor else { return error(GL.INVALID_ENUM) }
            f.colors[i] = a
        }
    }

    /// GL ES 3.0 §4.4.4.2 framebuffer completeness.
    func framebufferStatus(_ f: WebGLFramebufferObject?) -> Int {
        guard let f else { return GL.FRAMEBUFFER_COMPLETE }
        var size: (Int, Int)?
        var samples: Int?
        var any = false
        for (i, a) in f.colors.enumerated() where !a.isEmpty {
            guard let fmt = a.format, a.metalTexture != nil else { return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT }
            if fmt.isDepth || fmt.isStencil || !fmt.renderable { return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT }
            if fmt.isFloat && !webgl2 && !(enabledExtensions.contains("WEBGL_color_buffer_float") || enabledExtensions.contains("EXT_color_buffer_half_float") || enabledExtensions.contains("OES_texture_float") || enabledExtensions.contains("OES_texture_half_float")) {
                return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT
            }
            if fmt.isFloat && webgl2 && !floatColorRenderable(fmt.sized) {
                return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT
            }
            if let t = a.texture, t.levels.isEmpty || t.levels[min(a.face, t.levels.count - 1)].count <= a.level || t.levels[min(a.face, t.levels.count - 1)][a.level] == nil {
                return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT
            }
            let s = a.size
            if s.0 == 0 || s.1 == 0 { return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT }
            if let size, size != s, !webgl2 { return GL.FRAMEBUFFER_INCOMPLETE_DIMENSIONS }
            size = size ?? s
            if let samples, samples != a.samples { return GL.FRAMEBUFFER_INCOMPLETE_MULTISAMPLE }
            samples = a.samples
            any = true
            _ = i
        }
        for a in [f.depth, f.stencil] where !a.isEmpty {
            guard let fmt = a.format, a.metalTexture != nil else { return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT }
            let s = a.size
            if s.0 == 0 || s.1 == 0 { return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT }
            if let size, size != s, !webgl2 { return GL.FRAMEBUFFER_INCOMPLETE_DIMENSIONS }
            size = size ?? s
            if let samples, samples != a.samples { return GL.FRAMEBUFFER_INCOMPLETE_MULTISAMPLE }
            samples = a.samples
            _ = fmt
            any = true
        }
        if !f.depth.isEmpty, let fmt = f.depth.format, !fmt.isDepth { return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT }
        if !f.stencil.isEmpty, let fmt = f.stencil.format, !fmt.isStencil { return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT }
        // Depth and stencil must be the same image when both are set (WebGL §6.6 / ES 3.0 FRAMEBUFFER_UNSUPPORTED).
        if !f.depth.isEmpty, !f.stencil.isEmpty, f.depth.objectName != f.stencil.objectName { return GL.FRAMEBUFFER_UNSUPPORTED }
        if !f.depth.isEmpty, f.stencil.isEmpty, let fmt = f.depth.format, fmt.isStencil, !webgl2, f.depth.renderbuffer != nil, !f.depthStencil {
            return GL.FRAMEBUFFER_INCOMPLETE_ATTACHMENT
        }
        if !any { return GL.FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT }
        return GL.FRAMEBUFFER_COMPLETE
    }

    func drawBuffers(_ list: [Int]) {
        if let f = drawFramebuffer {
            guard list.count <= limits.maxDrawBuffers else { return error(GL.INVALID_VALUE) }
            for (i, b) in list.enumerated() where b != GL.NONE && b != GL.COLOR_ATTACHMENT0 + i { return error(GL.INVALID_OPERATION) }
            endEncoderIfTargets(f)
            var d = Array(repeating: GL.NONE, count: 8)
            for (i, b) in list.enumerated() { d[i] = b }
            f.drawBuffers = d
        } else {
            guard list.count == 1, list[0] == GL.BACK || list[0] == GL.NONE else { return error(GL.INVALID_OPERATION) }
            endEncoder()
            defaultDrawBuffer = list[0]
        }
    }

    func readBuffer(_ b: Int) {
        if let f = readFramebuffer {
            guard b == GL.NONE || (b >= GL.COLOR_ATTACHMENT0 && b < GL.COLOR_ATTACHMENT0 + limits.maxDrawBuffers) else {
                return error(b == GL.BACK ? GL.INVALID_OPERATION : GL.INVALID_ENUM)
            }
            f.readBuffer = b
        } else {
            guard b == GL.BACK || b == GL.NONE else { return error(GL.INVALID_OPERATION) }
            defaultReadBuffer = b
        }
    }

    // MARK: Samplers (WebGL 2)

    func createSampler() -> Int {
        let s = WebGLSamplerObject(name: newName())
        samplers[s.name] = s
        return s.name
    }

    func bindSampler(_ unit: Int, _ n: Int) {
        guard unit >= 0, unit < units.count else { return error(GL.INVALID_VALUE) }
        if n == 0 { units[unit].sampler = nil; return }
        guard let s = samplers[n], !s.deleted else { return error(GL.INVALID_OPERATION) }
        units[unit].sampler = s
    }

    func deleteSampler(_ n: Int) {
        guard let s = samplers[n] else { return }
        s.deleted = true
        samplers[n] = nil
        for i in units.indices where units[i].sampler === s { units[i].sampler = nil }
    }

    // MARK: Queries / syncs (WebGL 2)

    func createQuery() -> Int {
        let q = WebGLQueryObject(name: newName())
        queries[q.name] = q
        return q.name
    }

    func beginQuery(_ target: Int, _ n: Int) {
        guard [GL.ANY_SAMPLES_PASSED, GL.ANY_SAMPLES_PASSED_CONSERVATIVE, GL.TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN, GL.TIME_ELAPSED_EXT].contains(target) else {
            return error(GL.INVALID_ENUM)
        }
        guard let q = queries[n], !q.deleted, activeQueries[target] == nil else { return error(GL.INVALID_OPERATION) }
        if q.target != 0 && q.target != target { return error(GL.INVALID_OPERATION) }
        q.target = target
        q.available = false
        activeQueries[target] = q
    }

    func endQuery(_ target: Int) {
        guard let q = activeQueries[target] else { return error(GL.INVALID_OPERATION) }
        activeQueries[target] = nil
        // Occlusion is not measured: report "samples passed" (what a visible draw gives).
        q.result = target == GL.TIME_ELAPSED_EXT ? 0 : 1
        q.serial = commandSerial
    }

    func queryAvailable(_ q: WebGLQueryObject) -> Bool {
        // WebGL 2 §5.13: results become available only after control returns to the event loop.
        return q.serial != 0 && q.serial <= completed.serial
    }

    func fenceSync() -> Int {
        let s = WebGLSyncObject(name: newName())
        s.serial = commandSerial
        syncs[s.name] = s
        return s.name
    }

    // MARK: Extensions

    func getExtension(_ name: String) -> Bool {
        guard let real = supportedExtensions.first(where: { $0.lowercased() == name.lowercased() }) else { return false }
        enabledExtensions.insert(real)
        if real == "OES_texture_float" { enabledExtensions.insert("WEBGL_color_buffer_float") }
        if real == "OES_texture_half_float" { enabledExtensions.insert("EXT_color_buffer_half_float") }
        return true
    }
}

extension GL {
    static let TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN = 0x8C88
}

/// The highest command buffer serial the GPU completed (written by completion handlers).
nonisolated final class WebGLCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    var serial: UInt64 { lock.lock(); defer { lock.unlock() }; return value }
    func complete(_ s: UInt64) { lock.lock(); if s > value { value = s }; lock.unlock() }
}

/// Suballocates per-draw uniform data larger than setVertexBytes' 4 KB limit.
nonisolated final class WebGLRingBuffer {
    private let device: MTLDevice
    private var buffer: MTLBuffer?
    private var offset = 0
    private var capacity = 0
    init(device: MTLDevice) { self.device = device }

    /// A buffer + offset holding `bytes`; a new buffer once full (the old one stays alive in the command buffers).
    func push(_ bytes: UnsafeRawBufferPointer) -> (MTLBuffer, Int)? {
        let n = MSLLayout.roundUp(max(bytes.count, 16), 256)
        if buffer == nil || offset + n > capacity {
            capacity = max(1 << 20, n)
            buffer = device.makeBuffer(length: capacity, options: .storageModeShared)
            offset = 0
        }
        guard let b = buffer else { return nil }
        memcpy(b.contents() + offset, bytes.baseAddress!, bytes.count)
        defer { offset += n }
        return (b, offset)
    }
}

nonisolated enum WebGLDebug {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_WEBGL_DEBUG"] == "1"
    static func log(_ s: String) { print("[WebGL] " + s) }
}
