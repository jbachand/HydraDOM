// WebGLBridge.swift
//
// WebGL: the native half of `__rnGL(op, ctxId, …)`, engine-neutral. The JS glue (`WebGLPolyfill.swift`) owns the IDL
// surface (argument conversion, WebGLObject wrappers, extension objects, typed-array results) and calls one op per GL
// entry point; this decodes the arguments (`WebGLArgs`, implemented per engine in ScriptEngine) and runs them on the
// context. Every op runs on the calling (JS) thread; only image sources (`texImage2D(img)`) hop to main.

import Foundation
import CoreGraphics
import ImageIO
import Metal

/// Arguments of one `__rnGL` call. Index 0 is the op, 1 the context id.
nonisolated protocol WebGLArgs {
    var count: Int { get }
    func num(_ i: Int) -> Double
    func string(_ i: Int) -> String?
    func isNullish(_ i: Int) -> Bool
    /// The bytes of an ArrayBuffer / view argument and its kind (0 ArrayBuffer/DataView, 1 Uint8, 2 Int8,
    /// 3 Uint16, 4 Int16, 5 Uint32, 6 Int32, 7 Float32, 8 Uint8Clamped, 9 Float64); nil if not one.
    func withBytes<R>(_ i: Int, _ body: (UnsafeRawBufferPointer, Int) -> R) -> R?
    /// Mutable bytes of a view (readPixels / getBufferSubData destinations).
    func withMutableBytes<R>(_ i: Int, _ body: (UnsafeMutableRawBufferPointer, Int) -> R) -> R?
    /// A DOM element argument (canvas / img / video).
    func node(_ i: Int) -> HNode?
}

extension WebGLArgs {
    func int(_ i: Int) -> Int {
        let d = num(i)
        guard d.isFinite else { return 0 }
        return Int(clamping: Int64(max(min(d, 9.2e18), -9.2e18)))
    }
    /// GLint semantics (WebIDL `long`: ToInt32).
    func i32(_ i: Int) -> Int {
        Int(Int32(bitPattern: UInt32(u32(i))))
    }
    func u32(_ i: Int) -> Int {
        let d = num(i)
        guard d.isFinite else { return 0 }
        let base = 4_294_967_296.0
        let remainder = d.rounded(.towardZero).truncatingRemainder(dividingBy: base)
        return Int(remainder < 0 ? remainder + base : remainder)
    }

    /// Bounds-check element ranges before converting them into byte offsets.
    func byteRange(offset: Int, length: Int? = nil, total: Int, elementSize: Int) -> Range<Int>? {
        let start = int(offset)
        guard start >= 0, start <= total / elementSize else { return nil }
        let remaining = (total - start * elementSize) / elementSize
        let requested = length.map(int) ?? 0
        guard requested >= 0, requested <= remaining else { return nil }
        let end = requested == 0 ? total : (start + requested) * elementSize
        return start * elementSize..<end
    }
    func f(_ i: Int) -> Float { Float(num(i)) }
    func bool(_ i: Int) -> Bool { num(i) != 0 }
}

nonisolated indirect enum WebGLResult {
    case undefined
    case null
    case number(Double)
    case bool(Bool)
    case string(String)
    case numbers([Double])
    case strings([String])
    case list([WebGLResult])
}

/// What the bridge needs from the page (engine + main-thread services).
nonisolated protocol WebGLHost: AnyObject {
    /// RGBA8 non-premultiplied pixels of an <img> / <canvas> / <video> (top row first).
    func imagePixels(_ node: HNode, premultiplied: Bool) -> (rgba: [UInt8], width: Int, height: Int)?
    /// Evaluates the WebGL glue in the page (`WebGLPolyfill.source`).
    func evaluateGlue(_ source: String)
    /// Hands a presented frame to the canvas (main thread).
    func present(_ image: CGImage, canvas: HNode)
    /// The canvas bitmap size (`width` / `height` attributes).
    func canvasSize(_ node: HNode) -> (Int, Int)
}

nonisolated enum WebGLOp: Int, CaseIterable {
    case installGlue = 0, create, destroy, present, getError, setError, isContextLost, loseContext, restoreContext
    case supportedExtensions, getExtension, getParameter, drawingBufferSize, dataURL
    case activeTexture, attachShader, bindAttribLocation, bindBuffer, bindFramebuffer, bindRenderbuffer, bindTexture
    case blendColor, blendEquationSeparate, blendFuncSeparate, bufferData, bufferDataSize, bufferSubData, checkFramebufferStatus
    case clear, clearColor, clearDepth, clearStencil, colorMask, compileShader, compressedTexImage2D, compressedTexSubImage2D
    case copyTexImage2D, copyTexSubImage2D, createBuffer, createFramebuffer, createProgram, createRenderbuffer, createShader
    case createTexture, cullFace, deleteBuffer, deleteFramebuffer, deleteProgram, deleteRenderbuffer, deleteShader, deleteTexture
    case depthFunc, depthMask, depthRange, detachShader, enable, disable, enableVertexAttribArray, disableVertexAttribArray
    case drawArrays, drawElements, finish, flush, framebufferRenderbuffer, framebufferTexture2D, frontFace, generateMipmap
    case getActiveAttrib, getActiveUniform, getAttachedShaders, getAttribLocation, getBufferParameter
    case getFramebufferAttachmentParameter, getProgramParameter, getProgramInfoLog, getRenderbufferParameter
    case getShaderParameter, getShaderPrecisionFormat, getShaderInfoLog, getShaderSource, getTexParameter, getUniform
    case getUniformLocation, getVertexAttrib, getVertexAttribOffset, hint, isBuffer, isEnabled, isFramebuffer, isProgram
    case isRenderbuffer, isShader, isTexture, lineWidth, linkProgram, pixelStorei, polygonOffset, readPixels, renderbufferStorage
    case sampleCoverage, scissor, shaderSource, stencilFuncSeparate, stencilMaskSeparate, stencilOpSeparate
    case texImage2D, texImage2DSource, texParameterf, texParameteri, texSubImage2D, texSubImage2DSource
    case uniformf, uniformi, uniformui, uniformMatrix, useProgram, validateProgram, vertexAttrib, vertexAttribPointer, viewport
    // WebGL 2
    case copyBufferSubData, getBufferSubData, blitFramebuffer, framebufferTextureLayer, invalidateFramebuffer, readBuffer
    case getInternalformatParameter, renderbufferStorageMultisample, texStorage2D, texStorage3D, texImage3D, texImage3DSource
    case texSubImage3D, texSubImage3DSource, copyTexSubImage3D, compressedTexImage3D, compressedTexSubImage3D, getFragDataLocation
    case vertexAttribI, vertexAttribIPointer, vertexAttribDivisor, drawArraysInstanced, drawElementsInstanced, drawRangeElements
    case drawBuffers, clearBuffer, createQuery, deleteQuery, isQuery, beginQuery, endQuery, getQuery, getQueryParameter
    case createSampler, deleteSampler, isSampler, bindSampler, samplerParameteri, samplerParameterf, getSamplerParameter
    case fenceSync, isSync, deleteSync, clientWaitSync, waitSync, getSyncParameter
    case createTransformFeedback, deleteTransformFeedback, isTransformFeedback, bindTransformFeedback, beginTransformFeedback
    case endTransformFeedback, transformFeedbackVaryings, getTransformFeedbackVarying, pauseTransformFeedback, resumeTransformFeedback
    case bindBufferBase, bindBufferRange, getIndexedParameter, getUniformIndices, getActiveUniforms, getUniformBlockIndex
    case getActiveUniformBlockParameter, getActiveUniformBlockName, uniformBlockBinding
    case createVertexArray, deleteVertexArray, isVertexArray, bindVertexArray
    case texImage2DPBO, texSubImage2DPBO, readPixelsPBO, getTranslatedShaderSource
}

nonisolated final class WebGLBridge {

    private var contexts: [Int: WebGLContext] = [:]
    private var canvases: [Int: WeakNode] = [:]
    private var nextID = 1
    weak var host: WebGLHost?
    private let allowedExtensions: Set<String>?
    private final class WeakNode { @HWeakRef var node: HNode?; init(_ n: HNode?) { node = n } }

    static var enabled: Bool { ProcessInfo.processInfo.environment["HYDRADOM_WEBGL"] != "0" && WebGLContext.device != nil }

    init(host: WebGLHost, allowedExtensions: Set<String>? = nil) {
        self.host = host
        self.allowedExtensions = allowedExtensions
    }

    /// Ends every context (navigation / teardown).
    func teardown() {
        for c in contexts.values { c.flushCommands() }
        contexts.removeAll()
        canvases.removeAll()
    }

    func resize(_ canvas: HNode) {
        for (id, entry) in canvases where entry.node == canvas {
            guard let context = contexts[id], !context.contextLost else { continue }
            let (width, height) = context.canvasSize()
            context.resizeDrawingBuffer(width, height, force: true)
            context.present()
        }
    }

    private func pruneContexts() {
        for (id, canvas) in canvases where canvas.node == nil {
            contexts.removeValue(forKey: id)?.flushCommands()
            canvases.removeValue(forKey: id)
        }
    }

    /// Presents every context that drew (the end of a task; called from JS too).
    func presentAll() {
        for c in contexts.values { c.present() }
    }

    func call(_ a: WebGLArgs) -> WebGLResult {
        guard a.count > 0, let op = WebGLOp(rawValue: a.int(0)) else { return .undefined }
        switch op {
        case .installGlue:
            host?.evaluateGlue(WebGLPolyfill.source)
            return .bool(true)
        case .create:
            // create(canvas, version, alpha, depth, stencil, antialias, premultipliedAlpha, preserveDrawingBuffer)
            guard let node = a.node(1) else { return .number(0) }
            pruneContexts()
            var at = WebGLContext.Attributes()
            at.alpha = a.bool(3); at.depth = a.bool(4); at.stencil = a.bool(5); at.antialias = a.bool(6)
            at.premultipliedAlpha = a.bool(7); at.preserveDrawingBuffer = a.bool(8)
            let id = nextID
            nextID += 1
            weak var weakHost = host
            @HWeakRef var weakNode: HNode? = node
            guard let ctx = WebGLContext(id: id, webgl2: a.int(2) == 2, attributes: at, canvasSize: {
                guard let n = weakNode, let h = weakHost else { return (300, 150) }
                return h.canvasSize(n)
            }), ctx.dbColor != nil, ctx.dbSamples == 1 || ctx.dbResolve != nil,
                  !(at.depth || at.stencil) || ctx.dbDepthStencil != nil else { return .number(0) }
            ctx.onPresent = { image in
                guard let n = weakNode else { return }
                weakHost?.present(image, canvas: n)
            }
            contexts[id] = ctx
            canvases[id] = WeakNode(node)
            if WebGLDebug.enabled { WebGLDebug.log("context \(id) webgl\(ctx.webgl2 ? 2 : 1) \(ctx.dbWidth)x\(ctx.dbHeight) aa=\(at.antialias) alpha=\(at.alpha)") }
            return .number(Double(id))
        default: break
        }
        guard a.count > 1, let c = contexts[a.int(1)] else { return .undefined }
        if c.contextLost && op != .getError && op != .isContextLost && op != .restoreContext { return op == .getError ? .number(Double(GL.CONTEXT_LOST_WEBGL)) : .null }
        return dispatch(op, c, a)
    }

    // MARK: Dispatch

    private func dispatch(_ op: WebGLOp, _ c: WebGLContext, _ a: WebGLArgs) -> WebGLResult {
        switch op {
        case .installGlue, .create: return .undefined
        case .destroy:
            c.flushCommands()
            contexts[c.id] = nil
            canvases[c.id] = nil
            return .undefined
        case .present:
            c.present()
            return .undefined
        case .getError: return .number(Double(c.takeError()))
        case .setError: c.error(a.int(2)); return .undefined
        case .isContextLost: return .bool(c.contextLost)
        case .loseContext: c.flushCommands(); c.contextLost = true; return .undefined
        case .restoreContext: c.contextLost = false; return .undefined
        case .supportedExtensions:
            let supported = c.supportedExtensions
            return .strings(allowedExtensions.map { supported.filter($0.contains) } ?? supported)
        case .getExtension:
            guard let name = a.string(2) else { return .bool(false) }
            if let allowedExtensions, !allowedExtensions.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { return .bool(false) }
            return .bool(c.getExtension(name))
        case .getParameter: return parameter(c, a.int(2))
        case .drawingBufferSize: c.syncCanvasSize(); return .numbers([Double(c.dbWidth), Double(c.dbHeight)])
        case .dataURL: return .string(dataURL(c, type: a.string(2) ?? "image/png", quality: a.count > 3 ? a.num(3) : -1))
        case .activeTexture: c.activeTexture(a.u32(2))
        case .attachShader: c.attachShader(a.int(2), a.int(3))
        case .bindAttribLocation: c.bindAttribLocation(a.int(2), a.u32(3), a.string(4) ?? "")
        case .bindBuffer: c.bindBuffer(a.u32(2), a.int(3))
        case .bindFramebuffer: c.bindFramebuffer(a.u32(2), a.int(3))
        case .bindRenderbuffer: c.bindRenderbuffer(a.u32(2), a.int(3))
        case .bindTexture: c.bindTexture(a.u32(2), a.int(3))
        case .blendColor: c.blendColor = [a.f(2), a.f(3), a.f(4), a.f(5)].map { min(max($0, 0), 1) }
        case .blendEquationSeparate: c.blendEquationSeparate(a.u32(2), a.u32(3))
        case .blendFuncSeparate: c.blendFuncSeparate(a.u32(2), a.u32(3), a.u32(4), a.u32(5))
        case .bufferData:
            // bufferData(target, data, usage, srcOffset elements, length elements)
            let target = a.u32(2), usage = a.u32(4)
            let r: Void? = a.withBytes(3) { raw, kind in
                guard let range = a.byteRange(offset: 5, length: 6, total: raw.count, elementSize: Self.elementSize(kind))
                else { c.error(GL.INVALID_VALUE); return }
                c.bufferData(target, size: range.count, data: UnsafeRawBufferPointer(rebasing: raw[range]), usage: usage)
            }
            if r == nil { c.error(GL.INVALID_VALUE) }
        case .bufferDataSize:
            let n = a.num(3)
            guard n >= 0 else { c.error(GL.INVALID_VALUE); break }
            c.bufferData(a.u32(2), size: Int(n), data: nil, usage: a.u32(4))
        case .bufferSubData:
            let target = a.u32(2), dst = a.int(3)
            let r: Void? = a.withBytes(4) { raw, kind in
                guard let range = a.byteRange(offset: 5, length: 6, total: raw.count, elementSize: Self.elementSize(kind))
                else { c.error(GL.INVALID_VALUE); return }
                c.bufferSubData(target, offset: dst, data: UnsafeRawBufferPointer(rebasing: raw[range]))
            }
            if r == nil { c.error(GL.INVALID_VALUE) }
        case .checkFramebufferStatus:
            let t = a.u32(2)
            guard t == GL.FRAMEBUFFER || (c.webgl2 && (t == GL.DRAW_FRAMEBUFFER || t == GL.READ_FRAMEBUFFER)) else { c.error(GL.INVALID_ENUM); return .number(0) }
            return .number(Double(c.framebufferStatus(t == GL.READ_FRAMEBUFFER ? c.readFramebuffer : c.drawFramebuffer)))
        case .clear: c.clear(a.u32(2))
        case .clearColor: c.clearColor = [a.f(2), a.f(3), a.f(4), a.f(5)]
        case .clearDepth: c.clearDepth = min(max(a.f(2), 0), 1)
        case .clearStencil: c.clearStencil = a.i32(2)
        case .colorMask: c.colorMask = [a.bool(2), a.bool(3), a.bool(4), a.bool(5)]
        case .compileShader: c.compileShader(a.int(2))
        case .compressedTexImage2D:
            // (target, level, internalformat, w, h, border, data)
            guard a.int(7) == 0 else { c.error(GL.INVALID_VALUE); break }
            _ = a.withBytes(8) { raw, _ in
                c.compressedTexImage(target: a.u32(2), level: a.i32(3), internalFormat: a.u32(4), width: a.i32(5), height: a.i32(6), data: raw, sub: nil)
            }
        case .compressedTexSubImage2D:
            // (target, level, x, y, w, h, format, data)
            _ = a.withBytes(9) { raw, _ in
                c.compressedTexImage(target: a.u32(2), level: a.i32(3), internalFormat: a.u32(8), width: a.i32(6), height: a.i32(7), data: raw,
                                     sub: (a.i32(4), a.i32(5)))
            }
        case .copyTexImage2D:
            guard a.int(9) == 0 else { c.error(GL.INVALID_VALUE); break }
            c.copyTexImage(target: a.u32(2), level: a.i32(3), internalFormat: a.u32(4), dstX: 0, dstY: 0, dstZ: 0,
                           x: a.i32(5), y: a.i32(6), width: a.i32(7), height: a.i32(8), dims: 2)
        case .copyTexSubImage2D:
            c.copyTexImage(target: a.u32(2), level: a.i32(3), internalFormat: nil, dstX: a.i32(4), dstY: a.i32(5), dstZ: 0,
                           x: a.i32(6), y: a.i32(7), width: a.i32(8), height: a.i32(9), dims: 2)
        case .createBuffer: return .number(Double(c.createBuffer()))
        case .createFramebuffer: return .number(Double(c.createFramebuffer()))
        case .createProgram: return .number(Double(c.createProgram()))
        case .createRenderbuffer: return .number(Double(c.createRenderbuffer()))
        case .createShader: return .number(Double(c.createShader(a.u32(2))))
        case .createTexture: return .number(Double(c.createTexture()))
        case .cullFace:
            let m = a.u32(2)
            guard [GL.FRONT, GL.BACK, GL.FRONT_AND_BACK].contains(m) else { c.error(GL.INVALID_ENUM); break }
            c.cullFaceMode = m
        case .deleteBuffer: c.deleteBuffer(a.int(2))
        case .deleteFramebuffer: c.deleteFramebuffer(a.int(2))
        case .deleteProgram: c.deleteProgram(a.int(2))
        case .deleteRenderbuffer: c.deleteRenderbuffer(a.int(2))
        case .deleteShader: c.deleteShader(a.int(2))
        case .deleteTexture: c.deleteTexture(a.int(2))
        case .depthFunc:
            guard WebGLContext.compareFuncs.contains(a.u32(2)) else { c.error(GL.INVALID_ENUM); break }
            c.depthFunc = a.u32(2)
        case .depthMask: c.depthMask = a.bool(2)
        case .depthRange:
            let n = min(max(a.f(2), 0), 1), f = min(max(a.f(3), 0), 1)
            guard n <= f else { c.error(GL.INVALID_OPERATION); break }
            c.depthRange = (n, f)
        case .detachShader: c.detachShader(a.int(2), a.int(3))
        case .enable: c.setCapability(a.u32(2), true)
        case .disable: c.setCapability(a.u32(2), false)
        case .enableVertexAttribArray: c.enableVertexAttribArray(a.u32(2), true)
        case .disableVertexAttribArray: c.enableVertexAttribArray(a.u32(2), false)
        case .drawArrays: c.drawArrays(a.u32(2), first: a.i32(3), count: a.i32(4), instances: 1)
        case .drawElements: c.drawElements(a.u32(2), count: a.i32(3), type: a.u32(4), offset: a.int(5), instances: 1)
        case .finish: c.flushCommands(wait: true)
        case .flush: break
        case .framebufferRenderbuffer: c.framebufferRenderbuffer(a.u32(2), a.u32(3), a.u32(4), a.int(5))
        case .framebufferTexture2D: c.framebufferTexture(a.u32(2), a.u32(3), texTarget: a.u32(4), a.int(5), level: a.i32(6), layer: 0)
        case .frontFace:
            guard a.u32(2) == GL.CW || a.u32(2) == GL.CCW else { c.error(GL.INVALID_ENUM); break }
            c.frontFace = a.u32(2)
        case .generateMipmap: c.generateMipmap(a.u32(2))
        case .getActiveAttrib:
            guard let p = c.programs[a.int(2)] else { c.error(GL.INVALID_VALUE); return .null }
            guard p.linked, let lp = p.linkedProgram else { return .null }
            let act = lp.attributes.filter { $0.active }
            let i = a.int(3)
            guard i >= 0, i < act.count else { c.error(GL.INVALID_VALUE); return .null }
            return .list([.string(act[i].name), .number(Double(act[i].type.arraySize ?? 1)), .number(Double(act[i].type.element.glEnum))])
        case .getActiveUniform:
            guard let p = c.programs[a.int(2)] else { c.error(GL.INVALID_VALUE); return .null }
            guard p.linked, let lp = p.linkedProgram else { return .null }
            let i = a.int(3)
            let all = uniformList(lp)
            guard i >= 0, i < all.count else { c.error(GL.INVALID_VALUE); return .null }
            return .list([.string(all[i].name), .number(Double(all[i].size)), .number(Double(all[i].type))])
        case .getAttachedShaders:
            guard let p = c.programs[a.int(2)] else { c.error(GL.INVALID_VALUE); return .null }
            return .numbers([p.vertex, p.fragment].compactMap { $0 }.map { Double($0.name) })
        case .getAttribLocation: return .number(Double(c.attribLocation(a.int(2), a.string(3) ?? "")))
        case .getBufferParameter:
            guard let bb = c.boundBuffer(a.u32(2)) else { c.error(GL.INVALID_ENUM); return .null }
            guard let b = bb else { c.error(GL.INVALID_OPERATION); return .null }
            switch a.u32(3) {
            case GL.BUFFER_SIZE: return .number(Double(b.size))
            case GL.BUFFER_USAGE: return .number(Double(b.usage))
            default: c.error(GL.INVALID_ENUM); return .null
            }
        case .getFramebufferAttachmentParameter: return attachmentParameter(c, a.u32(2), a.u32(3), a.u32(4))
        case .getProgramParameter:
            guard let p = c.programs[a.int(2)] else { c.error(GL.INVALID_VALUE); return .null }
            switch a.u32(3) {
            case GL.DELETE_STATUS: return .bool(p.deleted)
            // The GLSL front end decided the link; the Metal compile runs on (a draw waits for it), so a page
            // that links many programs before drawing compiles them in parallel.
            case GL.LINK_STATUS:
                return .bool(c.waitForCompile(p))
            case GL.VALIDATE_STATUS: return .bool(p.validated)
            case GL.ATTACHED_SHADERS: return .number(Double([p.vertex, p.fragment].compactMap { $0 }.count))
            case GL.ACTIVE_ATTRIBUTES: return .number(Double(p.linked ? (p.linkedProgram?.attributes.filter { $0.active }.count ?? 0) : 0))
            case GL.ACTIVE_UNIFORMS: return .number(Double(p.linked ? p.linkedProgram.map { uniformList($0).count } ?? 0 : 0))
            case GL.ACTIVE_UNIFORM_BLOCKS where c.webgl2: return .number(Double(p.linked ? (p.linkedProgram?.blocks.count ?? 0) : 0))
            case GL.TRANSFORM_FEEDBACK_BUFFER_MODE where c.webgl2: return .number(Double(p.tfMode))
            case GL.TRANSFORM_FEEDBACK_VARYINGS where c.webgl2: return .number(Double(p.linked ? p.tfVaryings.count : 0))
            case GL.COMPLETION_STATUS_KHR where c.enabledExtensions.contains("KHR_parallel_shader_compile"):
                if let g = p.compileGroup { return .bool(g.wait(timeout: .now()) == .success) }
                return .bool(true)
            default: c.error(GL.INVALID_ENUM); return .null
            }
        case .getProgramInfoLog:
            guard let p = c.programs[a.int(2)] else { c.error(GL.INVALID_VALUE); return .null }
            return .string(p.linkLog)
        case .getRenderbufferParameter:
            guard a.u32(2) == GL.RENDERBUFFER else { c.error(GL.INVALID_ENUM); return .null }
            guard let r = c.renderbuffer else { c.error(GL.INVALID_OPERATION); return .null }
            switch a.u32(3) {
            case GL.RENDERBUFFER_WIDTH: return .number(Double(r.width))
            case GL.RENDERBUFFER_HEIGHT: return .number(Double(r.height))
            case GL.RENDERBUFFER_INTERNAL_FORMAT: return .number(Double(r.internalFormat))
            case GL.RENDERBUFFER_SAMPLES where c.webgl2: return .number(Double(r.samples))
            case 0x8D50...0x8D55:   // RED…STENCIL_SIZE
                return .number(Double(Self.componentBits(r.format, a.u32(3))))
            default: c.error(GL.INVALID_ENUM); return .null
            }
        case .getShaderParameter:
            guard let s = c.shaders[a.int(2)] else { c.error(GL.INVALID_VALUE); return .null }
            switch a.u32(3) {
            case GL.SHADER_TYPE: return .number(Double(s.type))
            case GL.DELETE_STATUS: return .bool(s.deleted)
            case GL.COMPILE_STATUS: return .bool(s.compiled)
            case GL.COMPLETION_STATUS_KHR where c.enabledExtensions.contains("KHR_parallel_shader_compile"): return .bool(true)
            default: c.error(GL.INVALID_ENUM); return .null
            }
        case .getShaderPrecisionFormat:
            let st = a.u32(2), pt = a.u32(3)
            guard st == GL.VERTEX_SHADER || st == GL.FRAGMENT_SHADER else { c.error(GL.INVALID_ENUM); return .null }
            switch pt {
            case GL.LOW_FLOAT, GL.MEDIUM_FLOAT, GL.HIGH_FLOAT: return .numbers(WebGLSurfaceInfo.floatPrecision(pt))
            case GL.LOW_INT, GL.MEDIUM_INT, GL.HIGH_INT: return .numbers(WebGLSurfaceInfo.intPrecision(pt))
            default: c.error(GL.INVALID_ENUM); return .null
            }
        case .getShaderInfoLog:
            guard let s = c.shaders[a.int(2)] else { c.error(GL.INVALID_VALUE); return .null }
            return .string(s.log)
        case .getShaderSource:
            guard let s = c.shaders[a.int(2)] else { c.error(GL.INVALID_VALUE); return .null }
            return .string(s.source)
        case .getTranslatedShaderSource:
            guard let s = c.shaders[a.int(2)] else { c.error(GL.INVALID_VALUE); return .null }
            return .string(s.compiled ? s.source : "")
        case .getTexParameter:
            guard let v = c.getTexParameter(a.u32(2), a.u32(3)) else { return .null }
            let pn = a.u32(3)
            if pn == GL.TEXTURE_IMMUTABLE_FORMAT { return .bool(v != 0) }
            return .number(v)
        case .getUniform:
            guard let (t, vs) = c.getUniform(program: a.int(2), location: a.int(3), generation: a.int(4)) else { return .null }
            return .numbers([Double(t.glEnum)] + vs)
        case .getUniformLocation:
            let r = c.uniformLocation(a.int(2), a.string(3) ?? "")
            guard r >= 0, let p = c.programs[a.int(2)] else { return .null }
            return .numbers([Double(r), Double(p.generation)])
        case .getVertexAttrib: return vertexAttrib(c, a.u32(2), a.u32(3))
        case .getVertexAttribOffset:
            let i = a.u32(2)
            guard i < c.maxVertexAttribs else { c.error(GL.INVALID_VALUE); return .null }
            guard a.u32(3) == GL.VERTEX_ATTRIB_ARRAY_POINTER else { c.error(GL.INVALID_ENUM); return .null }
            return .number(Double(c.vao.attribs[i].offset))
        case .hint:
            switch a.u32(2) {
            case GL.GENERATE_MIPMAP_HINT: c.generateMipmapHint = a.u32(3)
            case GL.FRAGMENT_SHADER_DERIVATIVE_HINT where c.webgl2 || c.enabledExtensions.contains("OES_standard_derivatives"): c.derivativeHint = a.u32(3)
            default: c.error(GL.INVALID_ENUM)
            }
        case .isBuffer: return .bool(c.buffers[a.int(2)].map { !$0.deleted && $0.boundTarget != 0 } ?? false)
        case .isEnabled: return .bool(c.isEnabled(a.u32(2)))
        case .isFramebuffer: return .bool(c.framebuffers[a.int(2)].map { !$0.deleted && $0.everBound } ?? false)
        case .isProgram: return .bool(c.programs[a.int(2)].map { !$0.deleted } ?? false)
        case .isRenderbuffer: return .bool(c.renderbuffers[a.int(2)].map { !$0.deleted && $0.everBound } ?? false)
        case .isShader: return .bool(c.shaders[a.int(2)].map { !$0.deleted } ?? false)
        case .isTexture: return .bool(c.textures[a.int(2)].map { !$0.deleted && $0.target != 0 } ?? false)
        case .lineWidth:
            let w = a.f(2)
            guard w > 0, !w.isNaN else { c.error(GL.INVALID_VALUE); break }
            c.lineWidth = w
        case .linkProgram: c.linkProgram(a.int(2))
        case .pixelStorei: c.pixelStorei(a.u32(2), a.i32(3))
        case .polygonOffset: c.polygonOffsetFactor = a.f(2); c.polygonOffsetUnits = a.f(3)
        case .readPixels:
            // (x, y, w, h, format, type, dst, dstOffset elements)
            if c.pixelPackBuffer != nil { c.error(GL.INVALID_OPERATION); break }
            let r: Void? = a.withMutableBytes(8) { raw, kind in
                let type = a.u32(7)
                let expected = WebGLFormats.expectedArrayKind(type)
                if kind != expected && !(kind == 8 && type == GL.UNSIGNED_BYTE) { c.error(GL.INVALID_OPERATION); return }
                guard let range = a.byteRange(offset: 9, total: raw.count, elementSize: Self.elementSize(kind))
                else { c.error(GL.INVALID_VALUE); return }
                c.readPixels(x: a.i32(2), y: a.i32(3), width: a.i32(4), height: a.i32(5), format: a.u32(6), type: type,
                             out: UnsafeMutableRawBufferPointer(rebasing: raw[range]))
            }
            if r == nil { c.error(GL.INVALID_VALUE) }
        case .readPixelsPBO:
            guard let pb = c.pixelPackBuffer, let mb = pb.buffer else { c.error(GL.INVALID_OPERATION); break }
            let off = a.int(8)
            guard off >= 0, off <= pb.size else { c.error(GL.INVALID_VALUE); break }
            c.readPixels(x: a.i32(2), y: a.i32(3), width: a.i32(4), height: a.i32(5), format: a.u32(6), type: a.u32(7),
                         out: UnsafeMutableRawBufferPointer(start: mb.contents() + off, count: pb.size - off))
        case .renderbufferStorage:
            c.renderbufferStorage(a.u32(2), samples: 0, internalFormat: a.u32(3), width: a.i32(4), height: a.i32(5))
        case .sampleCoverage: c.sampleCoverageValue = min(max(a.f(2), 0), 1); c.sampleCoverageInvert = a.bool(3)
        case .scissor:
            guard a.i32(4) >= 0, a.i32(5) >= 0 else { c.error(GL.INVALID_VALUE); break }
            c.scissor = (a.i32(2), a.i32(3), a.i32(4), a.i32(5))
        case .shaderSource: c.shaderSource(a.int(2), a.string(3) ?? "")
        case .stencilFuncSeparate: c.stencilFuncSeparate(a.u32(2), a.u32(3), a.i32(4), a.u32(5))
        case .stencilMaskSeparate: c.stencilMaskSeparate(a.u32(2), a.u32(3))
        case .stencilOpSeparate: c.stencilOpSeparate(a.u32(2), a.u32(3), a.u32(4), a.u32(5))
        case .texImage2D:
            // (target, level, internalformat, w, h, border, format, type, data|null, srcOffset elements)
            texImage(c, a, dims: 2, dataIndex: 10)
        case .texImage2DPBO:
            c.texImage(target: a.u32(2), level: a.i32(3), internalFormat: a.i32(4), width: a.i32(5), height: a.i32(6), depth: 1,
                       border: a.i32(7), format: a.u32(8), type: a.u32(9), source: .pbo(offset: a.int(10)), dims: 2)
        case .texImage2DSource:
            // (target, level, internalformat, format, type, element, [w, h for sized])
            guard let src = imageSource(c, a, 7) else { break }
            guard case .image(_, let w, let h, _) = src else { break }
            c.texImage(target: a.u32(2), level: a.i32(3), internalFormat: a.i32(4), width: w, height: h, depth: 1, border: 0,
                       format: a.u32(5), type: a.u32(6), source: src, dims: 2)
        case .texParameterf: c.texParameter(a.u32(2), a.u32(3), int: a.i32(4), float: a.f(4))
        case .texParameteri: c.texParameter(a.u32(2), a.u32(3), int: a.i32(4), float: Float(a.i32(4)))
        case .texSubImage2D:
            // (target, level, x, y, w, h, format, type, data, srcOffset)
            guard !a.isNullish(10) else { c.error(GL.INVALID_VALUE); break }
            let r: Void? = a.withBytes(10) { raw, kind in
                guard let range = a.byteRange(offset: 11, total: raw.count, elementSize: Self.elementSize(kind))
                else { c.error(GL.INVALID_VALUE); return }
                c.texSubImage(target: a.u32(2), level: a.i32(3), x: a.i32(4), y: a.i32(5), z: 0, width: a.i32(6), height: a.i32(7), depth: 1,
                              format: a.u32(8), type: a.u32(9), source: .client(UnsafeRawBufferPointer(rebasing: raw[range]), arrayKind: kind), dims: 2)
            }
            if r == nil { c.error(GL.INVALID_VALUE) }
        case .texSubImage2DPBO:
            c.texSubImage(target: a.u32(2), level: a.i32(3), x: a.i32(4), y: a.i32(5), z: 0, width: a.i32(6), height: a.i32(7), depth: 1,
                          format: a.u32(8), type: a.u32(9), source: .pbo(offset: a.int(10)), dims: 2)
        case .texSubImage2DSource:
            // (target, level, x, y, format, type, element)
            guard let src = imageSource(c, a, 8) else { break }
            guard case .image(_, let w, let h, _) = src else { break }
            c.texSubImage(target: a.u32(2), level: a.i32(3), x: a.i32(4), y: a.i32(5), z: 0, width: w, height: h, depth: 1,
                          format: a.u32(6), type: a.u32(7), source: src, dims: 2)
        case .uniformf, .uniformi, .uniformui:
            // (location, generation, components, data(typed array))
            let loc = a.int(2), gen = a.int(3), comps = a.int(4)
            if a.isNullish(2) { break }
            let r: Void? = a.withBytes(5) { raw, kind in
                switch op {
                case .uniformf:
                    guard kind == 7 else { c.error(GL.INVALID_VALUE); return }
                    c.setUniform(location: loc, generation: gen, value: .floats(raw.bindMemory(to: Float.self)), components: comps, matrix: nil, transpose: false)
                case .uniformi:
                    guard kind == 6 else { c.error(GL.INVALID_VALUE); return }
                    c.setUniform(location: loc, generation: gen, value: .ints(raw.bindMemory(to: Int32.self)), components: comps, matrix: nil, transpose: false)
                default:
                    guard kind == 5 else { c.error(GL.INVALID_VALUE); return }
                    c.setUniform(location: loc, generation: gen, value: .uints(raw.bindMemory(to: UInt32.self)), components: comps, matrix: nil, transpose: false)
                }
            }
            if r == nil { c.error(GL.INVALID_VALUE) }
        case .uniformMatrix:
            // (location, generation, cols, rows, transpose, Float32Array)
            if a.isNullish(2) { break }
            let loc = a.int(2), gen = a.int(3), cols = a.int(4), rows = a.int(5), tr = a.bool(6)
            let r: Void? = a.withBytes(7) { raw, kind in
                guard kind == 7 else { c.error(GL.INVALID_VALUE); return }
                c.setUniform(location: loc, generation: gen, value: .floats(raw.bindMemory(to: Float.self)), components: cols * rows,
                             matrix: (cols, rows), transpose: tr)
            }
            if r == nil { c.error(GL.INVALID_VALUE) }
        case .useProgram: c.useProgram(a.int(2))
        case .validateProgram:
            guard let p = c.programs[a.int(2)] else { c.error(GL.INVALID_VALUE); break }
            c.waitForCompile(p)
            p.validated = p.linked
        case .vertexAttrib:
            // (index, x, y, z, w)
            c.vertexAttrib(a.u32(2), SIMD4(a.f(3), a.f(4), a.f(5), a.f(6)), kind: .float)
        case .vertexAttribI:
            let i = a.u32(2), unsigned = a.bool(7)
            let raw: [UInt32] = unsigned ? [3, 4, 5, 6].map { UInt32(truncatingIfNeeded: a.u32($0)) }
                : [3, 4, 5, 6].map { UInt32(bitPattern: Int32(truncatingIfNeeded: a.i32($0))) }
            c.vertexAttrib(i, WebGLBits.float4(raw), kind: unsigned ? .uint : .int)
        case .vertexAttribPointer:
            c.vertexAttribPointer(a.u32(2), size: a.i32(3), type: a.u32(4), normalized: a.bool(5), stride: a.i32(6), offset: a.int(7), integer: false)
        case .vertexAttribIPointer:
            c.vertexAttribPointer(a.u32(2), size: a.i32(3), type: a.u32(4), normalized: false, stride: a.i32(5), offset: a.int(6), integer: true)
        case .viewport:
            guard a.i32(4) >= 0, a.i32(5) >= 0 else { c.error(GL.INVALID_VALUE); break }
            c.viewport = (a.i32(2), a.i32(3), min(a.i32(4), 16384), min(a.i32(5), 16384))
        // WebGL 2
        case .copyBufferSubData: c.copyBufferSubData(a.u32(2), a.u32(3), a.int(4), a.int(5), a.int(6))
        case .getBufferSubData:
            // (target, srcByteOffset, dst view, dstOffset, length)
            let r: Void? = a.withMutableBytes(4) { raw, kind in
                guard let range = a.byteRange(offset: 5, length: 6, total: raw.count, elementSize: Self.elementSize(kind))
                else { c.error(GL.INVALID_VALUE); return }
                c.getBufferSubData(a.u32(2), a.int(3), UnsafeMutableRawBufferPointer(rebasing: raw[range]))
            }
            if r == nil { c.error(GL.INVALID_VALUE) }
        case .blitFramebuffer:
            c.blitFramebuffer((a.i32(2), a.i32(3), a.i32(4), a.i32(5)), (a.i32(6), a.i32(7), a.i32(8), a.i32(9)), mask: a.u32(10), filter: a.u32(11))
        case .framebufferTextureLayer:
            c.framebufferTexture(a.u32(2), a.u32(3), texTarget: -1, a.int(4), level: a.i32(5), layer: a.i32(6))
        case .invalidateFramebuffer: break
        case .readBuffer: c.readBuffer(a.u32(2))
        case .getInternalformatParameter:
            // (target, internalformat, pname) → samples
            guard a.u32(2) == GL.RENDERBUFFER else { c.error(GL.INVALID_ENUM); return .null }
            guard a.u32(4) == GL.SAMPLES else { c.error(GL.INVALID_ENUM); return .null }
            guard let f = c.renderbufferFormat(a.u32(3)) else { c.error(GL.INVALID_ENUM); return .null }
            return .numbers(c.renderbufferSampleCounts(f).map(Double.init))
        case .renderbufferStorageMultisample:
            c.renderbufferStorage(a.u32(2), samples: a.i32(3), internalFormat: a.u32(4), width: a.i32(5), height: a.i32(6))
        case .texStorage2D:
            c.texStorage(target: a.u32(2), levels: a.i32(3), internalFormat: a.u32(4), width: a.i32(5), height: a.i32(6), depth: 1, dims: 2)
        case .texStorage3D:
            c.texStorage(target: a.u32(2), levels: a.i32(3), internalFormat: a.u32(4), width: a.i32(5), height: a.i32(6), depth: a.i32(7), dims: 3)
        case .texImage3D:
            // (target, level, internalformat, w, h, d, border, format, type, data|null, srcOffset)
            texImage(c, a, dims: 3, dataIndex: 11)
        case .texImage3DSource:
            // (target, level, internalformat, w, h, d, border, format, type, element)
            guard let src = imageSource(c, a, 11) else { break }
            c.texImage(target: a.u32(2), level: a.i32(3), internalFormat: a.i32(4), width: a.i32(5), height: a.i32(6), depth: a.i32(7),
                       border: a.i32(8), format: a.u32(9), type: a.u32(10), source: src, dims: 3)
        case .texSubImage3D:
            // (target, level, x, y, z, w, h, d, format, type, data, srcOffset)
            let r: Void? = a.withBytes(12) { raw, kind in
                guard let range = a.byteRange(offset: 13, total: raw.count, elementSize: Self.elementSize(kind))
                else { c.error(GL.INVALID_VALUE); return }
                c.texSubImage(target: a.u32(2), level: a.i32(3), x: a.i32(4), y: a.i32(5), z: a.i32(6), width: a.i32(7), height: a.i32(8),
                              depth: a.i32(9), format: a.u32(10), type: a.u32(11),
                              source: .client(UnsafeRawBufferPointer(rebasing: raw[range]), arrayKind: kind), dims: 3)
            }
            if r == nil { c.error(GL.INVALID_VALUE) }
        case .texSubImage3DSource:
            guard let src = imageSource(c, a, 12) else { break }
            c.texSubImage(target: a.u32(2), level: a.i32(3), x: a.i32(4), y: a.i32(5), z: a.i32(6), width: a.i32(7), height: a.i32(8),
                          depth: a.i32(9), format: a.u32(10), type: a.u32(11), source: src, dims: 3)
        case .copyTexSubImage3D:
            c.copyTexImage(target: a.u32(2), level: a.i32(3), internalFormat: nil, dstX: a.i32(4), dstY: a.i32(5), dstZ: a.i32(6),
                           x: a.i32(7), y: a.i32(8), width: a.i32(9), height: a.i32(10), dims: 3)
        case .compressedTexImage3D, .compressedTexSubImage3D:
            c.error(GL.INVALID_ENUM)
        case .getFragDataLocation:
            guard let p = c.programs[a.int(2)] else { c.error(GL.INVALID_VALUE); return .number(-1) }
            guard p.linked, let fs = p.fragment?.ast else { c.error(GL.INVALID_OPERATION); return .number(-1) }
            let name = a.string(3) ?? ""
            if let v = fs.globals.first(where: { $0.storage == .fragOut && !$0.isBuiltin && $0.name == name }) { return .number(Double(v.location ?? 0)) }
            return .number(-1)
        case .vertexAttribDivisor: c.vertexAttribDivisor(a.u32(2), a.u32(3))
        case .drawArraysInstanced: c.drawArrays(a.u32(2), first: a.i32(3), count: a.i32(4), instances: a.i32(5))
        case .drawElementsInstanced: c.drawElements(a.u32(2), count: a.i32(3), type: a.u32(4), offset: a.int(5), instances: a.i32(6))
        case .drawRangeElements:
            // (mode, start, end, count, type, offset)
            guard a.i32(4) >= a.i32(3) else { c.error(GL.INVALID_VALUE); break }
            c.drawElements(a.u32(2), count: a.i32(5), type: a.u32(6), offset: a.int(7), instances: 1)
        case .drawBuffers:
            var list: [Int] = []
            for i in 2..<a.count { list.append(a.u32(i)) }
            c.drawBuffers(list)
        case .clearBuffer:
            // (buffer, drawbuffer, kind 0 f / 1 i / 2 ui / 3 fi, v0, v1, v2, v3)
            clearBuffer(c, a)
        case .createQuery: return .number(Double(c.createQuery()))
        case .deleteQuery: c.queries[a.int(2)]?.deleted = true; c.queries[a.int(2)] = nil
        case .isQuery: return .bool(c.queries[a.int(2)].map { !$0.deleted && $0.target != 0 } ?? false)
        case .beginQuery: c.beginQuery(a.u32(2), a.int(3))
        case .endQuery: c.endQuery(a.u32(2))
        case .getQuery:
            guard a.u32(3) == GL.CURRENT_QUERY else { c.error(GL.INVALID_ENUM); return .null }
            return .number(Double(c.activeQueries[a.u32(2)]?.name ?? 0))
        case .getQueryParameter:
            guard let q = c.queries[a.int(2)] else { c.error(GL.INVALID_OPERATION); return .null }
            switch a.u32(3) {
            case GL.QUERY_RESULT_AVAILABLE: return .bool(c.queryAvailable(q))
            case GL.QUERY_RESULT: return q.target == GL.ANY_SAMPLES_PASSED || q.target == GL.ANY_SAMPLES_PASSED_CONSERVATIVE ? .bool(q.result != 0) : .number(Double(q.result))
            default: c.error(GL.INVALID_ENUM); return .null
            }
        case .createSampler: return .number(Double(c.createSampler()))
        case .deleteSampler: c.deleteSampler(a.int(2))
        case .isSampler: return .bool(c.samplers[a.int(2)].map { !$0.deleted } ?? false)
        case .bindSampler: c.bindSampler(a.u32(2), a.int(3))
        case .samplerParameteri, .samplerParameterf:
            guard let s = c.samplers[a.int(2)] else { c.error(GL.INVALID_OPERATION); break }
            let v = a.i32(4)
            c.applyParam(&s.params, a.u32(3), int: v, float: op == .samplerParameterf ? a.f(4) : Float(v), texture: nil)
        case .getSamplerParameter:
            guard let s = c.samplers[a.int(2)] else { c.error(GL.INVALID_OPERATION); return .null }
            let p = s.params
            switch a.u32(3) {
            case GL.TEXTURE_MIN_FILTER: return .number(Double(p.minFilter))
            case GL.TEXTURE_MAG_FILTER: return .number(Double(p.magFilter))
            case GL.TEXTURE_WRAP_S: return .number(Double(p.wrapS))
            case GL.TEXTURE_WRAP_T: return .number(Double(p.wrapT))
            case GL.TEXTURE_WRAP_R: return .number(Double(p.wrapR))
            case GL.TEXTURE_MIN_LOD: return .number(Double(p.minLod))
            case GL.TEXTURE_MAX_LOD: return .number(Double(p.maxLod))
            case GL.TEXTURE_COMPARE_MODE: return .number(Double(p.compareMode))
            case GL.TEXTURE_COMPARE_FUNC: return .number(Double(p.compareFunc))
            case GL.TEXTURE_MAX_ANISOTROPY_EXT where c.enabledExtensions.contains("EXT_texture_filter_anisotropic"):
                return .number(Double(p.maxAnisotropy))
            default: c.error(GL.INVALID_ENUM); return .null
            }
        case .fenceSync:
            guard a.u32(2) == GL.SYNC_GPU_COMMANDS_COMPLETE else { c.error(GL.INVALID_ENUM); return .null }
            guard a.u32(3) == 0 else { c.error(GL.INVALID_VALUE); return .null }
            return .number(Double(c.fenceSync()))
        case .isSync: return .bool(c.syncs[a.int(2)].map { !$0.deleted } ?? false)
        case .deleteSync: c.syncs[a.int(2)]?.deleted = true; c.syncs[a.int(2)] = nil
        case .clientWaitSync:
            guard let s = c.syncs[a.int(2)] else { c.error(GL.INVALID_VALUE); return .number(Double(GL.WAIT_FAILED)) }
            if s.serial <= c.completed.serial { s.signaled = true; return .number(Double(GL.ALREADY_SIGNALED)) }
            if a.u32(3) & GL.SYNC_FLUSH_COMMANDS_BIT != 0 { c.flushCommands() }
            return .number(Double(GL.TIMEOUT_EXPIRED))
        case .waitSync: break
        case .getSyncParameter:
            guard let s = c.syncs[a.int(2)] else { c.error(GL.INVALID_VALUE); return .null }
            switch a.u32(3) {
            case GL.OBJECT_TYPE: return .number(Double(GL.SYNC_FENCE))
            case GL.SYNC_STATUS: return .number(Double(s.serial <= c.completed.serial ? GL.SIGNALED : GL.UNSIGNALED))
            case GL.SYNC_CONDITION: return .number(Double(GL.SYNC_GPU_COMMANDS_COMPLETE))
            case GL.SYNC_FLAGS: return .number(0)
            default: c.error(GL.INVALID_ENUM); return .null
            }
        case .createTransformFeedback:
            let t = WebGLTransformFeedbackObject(name: c.newName())
            c.transformFeedbacks[t.name] = t
            return .number(Double(t.name))
        case .deleteTransformFeedback: c.transformFeedbacks[a.int(2)]?.deleted = true; c.transformFeedbacks[a.int(2)] = nil
        case .isTransformFeedback: return .bool(c.transformFeedbacks[a.int(2)].map { !$0.deleted && $0.everBound } ?? false)
        case .bindTransformFeedback:
            guard a.u32(2) == GL.TRANSFORM_FEEDBACK else { c.error(GL.INVALID_ENUM); break }
            let t = c.transformFeedbacks[a.int(3)]
            t?.everBound = true
            c.transformFeedback = t
        case .beginTransformFeedback, .endTransformFeedback, .pauseTransformFeedback, .resumeTransformFeedback:
            c.error(GL.INVALID_OPERATION)
        case .transformFeedbackVaryings:
            guard let p = c.programs[a.int(2)] else { c.error(GL.INVALID_VALUE); break }
            var names: [String] = []
            var i = 4
            while i < a.count { if let s = a.string(i) { names.append(s) }; i += 1 }
            p.tfVaryings = names
            p.tfMode = a.u32(3)
        case .getTransformFeedbackVarying: return .null
        case .bindBufferBase: c.bindBufferBase(a.u32(2), a.u32(3), a.int(4))
        case .bindBufferRange: c.bindBufferRange(a.u32(2), a.u32(3), a.int(4), a.int(5), a.int(6))
        case .getIndexedParameter:
            let pn = a.u32(2), i = a.u32(3)
            switch pn {
            case GL.UNIFORM_BUFFER_BINDING: return .number(Double(i < c.uniformBindings.count ? c.uniformBindings[i].buffer?.name ?? 0 : 0))
            case GL.UNIFORM_BUFFER_START: return .number(Double(i < c.uniformBindings.count ? c.uniformBindings[i].offset : 0))
            case GL.UNIFORM_BUFFER_SIZE: return .number(Double(i < c.uniformBindings.count ? max(c.uniformBindings[i].size, 0) : 0))
            case GL.TRANSFORM_FEEDBACK_BUFFER_BINDING: return .number(0)
            default: c.error(GL.INVALID_ENUM); return .null
            }
        case .getUniformIndices:
            guard let p = c.programs[a.int(2)], p.linked, let lp = p.linkedProgram else { c.error(GL.INVALID_OPERATION); return .null }
            let all = uniformList(lp)
            var out: [Double] = []
            var i = 3
            while i < a.count {
                let n = a.string(i) ?? ""
                out.append(Double(all.firstIndex { $0.name == n || $0.name == n + "[0]" } ?? GL.INVALID_INDEX))
                i += 1
            }
            return .numbers(out)
        case .getActiveUniforms:
            // (program, pname, indices…)
            guard let p = c.programs[a.int(2)], p.linked, let lp = p.linkedProgram else { c.error(GL.INVALID_OPERATION); return .null }
            let all = uniformList(lp)
            var out: [Double] = []
            var i = 4
            while i < a.count {
                let k = a.int(i)
                guard k >= 0, k < all.count else { c.error(GL.INVALID_VALUE); return .null }
                let u = all[k]
                switch a.u32(3) {
                case GL.UNIFORM_TYPE: out.append(Double(u.type))
                case GL.UNIFORM_SIZE: out.append(Double(u.size))
                case GL.UNIFORM_BLOCK_INDEX: out.append(Double(u.block))
                case GL.UNIFORM_OFFSET: out.append(Double(u.block < 0 ? -1 : u.offset))
                case GL.UNIFORM_ARRAY_STRIDE: out.append(Double(u.block < 0 ? -1 : u.arrayStride))
                case GL.UNIFORM_MATRIX_STRIDE: out.append(Double(u.block < 0 ? -1 : u.matrixStride))
                case GL.UNIFORM_IS_ROW_MAJOR: out.append(u.rowMajor ? 1 : 0)
                default: c.error(GL.INVALID_ENUM); return .null
                }
                i += 1
            }
            return .numbers(out)
        case .getUniformBlockIndex:
            guard let p = c.programs[a.int(2)], p.linked, let lp = p.linkedProgram else { c.error(GL.INVALID_OPERATION); return .number(Double(GL.INVALID_INDEX)) }
            let n = a.string(3) ?? ""
            return .number(Double(lp.blocks.firstIndex { $0.name == n } ?? GL.INVALID_INDEX))
        case .getActiveUniformBlockParameter:
            guard let p = c.programs[a.int(2)], p.linked, let lp = p.linkedProgram else { c.error(GL.INVALID_OPERATION); return .null }
            let bi = a.int(3)
            guard bi >= 0, bi < lp.blocks.count else { c.error(GL.INVALID_VALUE); return .null }
            let b = lp.blocks[bi]
            let all = uniformList(lp)
            switch a.u32(4) {
            case GL.UNIFORM_BLOCK_BINDING: return .number(Double(p.blockBindings[bi]))
            case GL.UNIFORM_BLOCK_DATA_SIZE: return .number(Double(b.size))
            case GL.UNIFORM_BLOCK_ACTIVE_UNIFORMS: return .number(Double(all.filter { $0.block == bi }.count))
            case GL.UNIFORM_BLOCK_ACTIVE_UNIFORM_INDICES:
                return .list([.string("u32")] + all.enumerated().filter { $0.element.block == bi }.map { .number(Double($0.offset)) })
            case GL.UNIFORM_BLOCK_REFERENCED_BY_VERTEX_SHADER: return .bool(b.vertexSlot != nil)
            case GL.UNIFORM_BLOCK_REFERENCED_BY_FRAGMENT_SHADER: return .bool(b.fragmentSlot != nil)
            default: c.error(GL.INVALID_ENUM); return .null
            }
        case .getActiveUniformBlockName:
            guard let p = c.programs[a.int(2)], p.linked, let lp = p.linkedProgram else { c.error(GL.INVALID_OPERATION); return .null }
            let bi = a.int(3)
            guard bi >= 0, bi < lp.blocks.count else { c.error(GL.INVALID_VALUE); return .null }
            return .string(lp.blocks[bi].name)
        case .uniformBlockBinding:
            guard let p = c.programs[a.int(2)], p.linked else { c.error(GL.INVALID_OPERATION); break }
            let bi = a.int(3), binding = a.int(4)
            guard bi >= 0, bi < p.blockBindings.count, binding >= 0, binding < c.uniformBindings.count else { c.error(GL.INVALID_VALUE); break }
            p.blockBindings[bi] = binding
        case .createVertexArray: return .number(Double(c.createVertexArray()))
        case .deleteVertexArray: c.deleteVertexArray(a.int(2))
        case .isVertexArray: return .bool(c.vertexArrays[a.int(2)].map { !$0.deleted && $0.everBound } ?? false)
        case .bindVertexArray: c.bindVertexArray(a.int(2))
        }
        return .undefined
    }

    // MARK: Helpers

    static func elementSize(_ kind: Int) -> Int {
        switch kind {
        case 3, 4: return 2
        case 5, 6, 7: return 4
        case 9: return 8
        default: return 1
        }
    }

    private func texImage(_ c: WebGLContext, _ a: WebGLArgs, dims: Int, dataIndex: Int) {
        let target = a.u32(2), level = a.i32(3), ifmt = a.i32(4)
        let w = a.i32(5), h = a.i32(6)
        let d = dims == 3 ? a.i32(7) : 1
        let b = dims == 3 ? 8 : 7
        let border = a.i32(b), format = a.u32(b + 1), type = a.u32(b + 2)
        if a.isNullish(dataIndex) {
            c.texImage(target: target, level: level, internalFormat: ifmt, width: w, height: h, depth: d, border: border,
                       format: format, type: type, source: .none, dims: dims)
            return
        }
        let r: Void? = a.withBytes(dataIndex) { raw, kind in
            guard let range = a.byteRange(offset: dataIndex + 1, total: raw.count, elementSize: Self.elementSize(kind))
            else { c.error(GL.INVALID_VALUE); return }
            c.texImage(target: target, level: level, internalFormat: ifmt, width: w, height: h, depth: d, border: border,
                       format: format, type: type, source: .client(UnsafeRawBufferPointer(rebasing: raw[range]), arrayKind: kind), dims: dims)
        }
        if r == nil { c.error(GL.INVALID_VALUE) }
    }

    /// An element / ImageData / ImageBitmap source at `i`: element, or (bytes, w, h) for ImageData.
    private func imageSource(_ c: WebGLContext, _ a: WebGLArgs, _ i: Int) -> WebGLContext.PixelSource? {
        if let node = a.node(i) {
            guard let px = host?.imagePixels(node, premultiplied: false) else {
                // A not-yet-loaded image uploads nothing (WebGL: a 0×0 / transparent image is skipped).
                if WebGLDebug.enabled { WebGLDebug.log("texImage source <\(node.tagName ?? "?")> has no pixels") }
                return nil
            }
            if WebGLDebug.enabled { WebGLDebug.log("texImage source <\(node.tagName ?? "?")> \(px.width)x\(px.height) first=\(Array(px.rgba.prefix(8)))") }
            return .image(rgba: px.rgba, width: px.width, height: px.height, premultiplied: false)
        }
        // ImageData: (bytes, width, height) at i, i + 1, i + 2.
        if let r: WebGLContext.PixelSource = a.withBytes(i, { raw, _ in
            let w = a.int(i + 1), h = a.int(i + 2)
            guard w > 0, h > 0, raw.count >= w * h * 4 else { return .none }
            return .image(rgba: Array(raw.prefix(w * h * 4)), width: w, height: h, premultiplied: false)
        }) {
            if case .none = r { return nil }
            return r
        }
        c.error(GL.INVALID_VALUE)
        return nil
    }

    private func clearBuffer(_ c: WebGLContext, _ a: WebGLArgs) {
        let buffer = a.u32(2), db = a.i32(3), kind = a.int(4)
        guard c.framebufferStatus(c.drawFramebuffer) == GL.FRAMEBUFFER_COMPLETE else { c.error(GL.INVALID_FRAMEBUFFER_OPERATION); return }
        // Express it as a masked clear with the given values (state restored after).
        let savedColor = c.clearColor, savedDepth = c.clearDepth, savedStencil = c.clearStencil
        defer { c.clearColor = savedColor; c.clearDepth = savedDepth; c.clearStencil = savedStencil }
        switch buffer {
        case GL.COLOR:
            guard kind <= 2 else { c.error(GL.INVALID_ENUM); return }
            guard db >= 0, db < c.limits.maxDrawBuffers else { c.error(GL.INVALID_VALUE); return }
            c.clearColor = [a.f(5), a.f(6), a.f(7), a.f(8)]
            if let f = c.drawFramebuffer {
                let saved = f.drawBuffers
                var only = Array(repeating: GL.NONE, count: 8)
                only[db] = saved[db]
                f.drawBuffers = only
                c.endEncoderIfTargets(f)
                clearIntegerAware(c, kind: kind, values: [a.num(5), a.num(6), a.num(7), a.num(8)])
                c.endEncoderIfTargets(f)
                f.drawBuffers = saved
            } else {
                guard db == 0 else { c.error(GL.INVALID_VALUE); return }
                c.clear(GL.COLOR_BUFFER_BIT)
            }
        case GL.DEPTH:
            guard kind == 0 else { c.error(GL.INVALID_ENUM); return }
            c.clearDepth = a.f(5)
            c.clear(GL.DEPTH_BUFFER_BIT)
        case GL.STENCIL:
            guard kind == 1 else { c.error(GL.INVALID_ENUM); return }
            c.clearStencil = a.i32(5)
            c.clear(GL.STENCIL_BUFFER_BIT)
        case GL.DEPTH_STENCIL:
            guard kind == 3 else { c.error(GL.INVALID_ENUM); return }
            c.clearDepth = a.f(5)
            c.clearStencil = a.i32(6)
            c.clear(GL.DEPTH_BUFFER_BIT | GL.STENCIL_BUFFER_BIT)
        default:
            c.error(GL.INVALID_ENUM)
        }
    }

    private func clearIntegerAware(_ c: WebGLContext, kind: Int, values: [Double]) {
        guard kind != 0 else { c.clear(GL.COLOR_BUFFER_BIT); return }
        // Integer attachments: a load-action clear with the raw integer values.
        guard let rt = c.drawTarget() else { return }
        c.endEncoder()
        var pc = c.pendingClears[rt.key] ?? WebGLContext.PendingClear()
        pc.color = values.map { Float($0) }
        c.pendingClears[rt.key] = pc
        c.applyPendingClear(rt.key)
    }

    struct UniformInfo { var name: String; var size: Int; var type: Int; var block: Int; var offset: Int; var arrayStride: Int; var matrixStride: Int; var rowMajor: Bool }

    /// Active uniforms in getActiveUniform order: the default block's leaves, then the block members.
    func uniformList(_ lp: GLSLLinkedProgram) -> [UniformInfo] {
        var out = lp.leaves.map { UniformInfo(name: $0.name, size: $0.arraySize, type: $0.type.glEnum, block: -1, offset: -1, arrayStride: -1, matrixStride: -1, rowMajor: false) }
        for (bi, b) in lp.blocks.enumerated() {
            for m in b.members {
                out.append(UniformInfo(name: m.name, size: m.arraySize, type: m.type.glEnum, block: bi, offset: m.offset, arrayStride: m.arrayStride,
                                       matrixStride: m.matrixStride, rowMajor: m.rowMajor))
            }
        }
        return out
    }

    static func componentBits(_ f: WebGLFormat?, _ pname: Int) -> Int {
        guard let f else { return 0 }
        let idx = pname - 0x8D50   // R G B A DEPTH STENCIL
        switch f.sized {
        case GL.RGBA4: return idx < 4 ? 4 : 0
        case GL.RGB565: return [5, 6, 5, 0, 0, 0][idx]
        case GL.R11F_G11F_B10F: return [11, 11, 10, 0, 0, 0][idx]
        case GL.RGB5_A1: return [5, 5, 5, 1, 0, 0][idx]
        case GL.DEPTH_COMPONENT16: return idx == 4 ? 16 : 0
        case GL.STENCIL_INDEX8: return idx == 5 ? 8 : 0
        case GL.DEPTH24_STENCIL8: return idx == 4 ? 24 : idx == 5 ? 8 : 0
        case GL.DEPTH_COMPONENT24: return idx == 4 ? 24 : 0
        case GL.DEPTH_COMPONENT32F: return idx == 4 ? 32 : 0
        case GL.DEPTH32F_STENCIL8: return idx == 4 ? 32 : idx == 5 ? 8 : 0
        default:
            let bits = f.isFloat ? (f.metalBytes / max(f.channels == 3 ? 4 : f.channels, 1)) * 8 : 8
            return idx < f.channels || (idx == 3 && f.channels == 4) ? bits : 0
        }
    }

    private func attachmentParameter(_ c: WebGLContext, _ target: Int, _ attachment: Int, _ pname: Int) -> WebGLResult {
        let fb: WebGLFramebufferObject?
        switch target {
        case GL.FRAMEBUFFER, GL.DRAW_FRAMEBUFFER where c.webgl2: fb = c.drawFramebuffer
        case GL.READ_FRAMEBUFFER where c.webgl2: fb = c.readFramebuffer
        default: c.error(GL.INVALID_ENUM); return .null
        }
        guard let f = fb else {
            // Default framebuffer (WebGL 2).
            guard c.webgl2 else { c.error(GL.INVALID_OPERATION); return .null }
            switch pname {
            case GL.FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE: return .number(Double(GL.FRAMEBUFFER_DEFAULT))
            case 0x8212...0x8217:   // FRAMEBUFFER_ATTACHMENT_{RED…STENCIL}_SIZE
                switch attachment {
                case GL.BACK: return .number(pname <= 0x8215 ? (pname == 0x8215 && !c.attributes.alpha ? 0 : 8) : 0)
                case GL.DEPTH: return .number(pname == 0x8216 && c.attributes.depth ? 24 : 0)
                case GL.STENCIL: return .number(pname == 0x8217 && c.attributes.stencil ? 8 : 0)
                default: c.error(GL.INVALID_ENUM); return .null
                }
            default: c.error(GL.INVALID_ENUM); return .null
            }
        }
        let a: WebGLAttachment
        switch attachment {
        case GL.DEPTH_ATTACHMENT: a = f.depth
        case GL.STENCIL_ATTACHMENT: a = f.stencil
        case GL.DEPTH_STENCIL_ATTACHMENT:
            guard f.depth.objectName == f.stencil.objectName else { c.error(GL.INVALID_OPERATION); return .null }
            a = f.depth
        default:
            let i = attachment - GL.COLOR_ATTACHMENT0
            guard i >= 0, i < 8 else { c.error(GL.INVALID_ENUM); return .null }
            a = f.colors[i]
        }
        switch pname {
        case GL.FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE:
            return .number(Double(a.texture != nil ? GL.TEXTURE_2D == 0 ? 0 : 0x1702 : a.renderbuffer != nil ? GL.RENDERBUFFER : GL.NONE))
        case GL.FRAMEBUFFER_ATTACHMENT_OBJECT_NAME:
            if a.isEmpty { return .null }
            return .list([.string(a.texture != nil ? "texture" : "renderbuffer"), .number(Double(a.objectName))])
        case GL.FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL:
            guard a.texture != nil else { c.error(GL.INVALID_ENUM); return .null }
            return .number(Double(a.level))
        case GL.FRAMEBUFFER_ATTACHMENT_TEXTURE_CUBE_MAP_FACE:
            guard let t = a.texture else { c.error(GL.INVALID_ENUM); return .null }
            return .number(Double(t.target == GL.TEXTURE_CUBE_MAP ? GL.TEXTURE_CUBE_MAP_POSITIVE_X + a.face : 0))
        case GL.FRAMEBUFFER_ATTACHMENT_TEXTURE_LAYER where c.webgl2:
            guard a.texture != nil else { c.error(GL.INVALID_ENUM); return .null }
            return .number(Double(a.layer))
        case 0x8210 where c.webgl2:   // FRAMEBUFFER_ATTACHMENT_COLOR_ENCODING
            return .number(Double(a.format?.isSRGB == true ? 0x8C40 : 0x2601))
        case 0x8211 where c.webgl2:   // FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE
            guard let fm = a.format else { return .null }
            return .number(Double(fm.isInteger ? (fm.isSigned ? GL.INT : GL.UNSIGNED_INT) : fm.isFloat ? GL.FLOAT : 0x8C17))
        case 0x8212...0x8217 where c.webgl2:
            return .number(Double(Self.componentBits(a.format, 0x8D50 + (pname - 0x8212))))
        default:
            c.error(GL.INVALID_ENUM); return .null
        }
    }

    private func vertexAttrib(_ c: WebGLContext, _ i: Int, _ pname: Int) -> WebGLResult {
        guard i < c.maxVertexAttribs else { c.error(GL.INVALID_VALUE); return .null }
        let at = c.vao.attribs[i]
        switch pname {
        case GL.VERTEX_ATTRIB_ARRAY_BUFFER_BINDING: return .number(Double(at.buffer?.name ?? 0))
        case GL.VERTEX_ATTRIB_ARRAY_ENABLED: return .bool(at.enabled)
        case GL.VERTEX_ATTRIB_ARRAY_SIZE: return .number(Double(at.size))
        case GL.VERTEX_ATTRIB_ARRAY_STRIDE: return .number(Double(at.stride))
        case GL.VERTEX_ATTRIB_ARRAY_TYPE: return .number(Double(at.type))
        case GL.VERTEX_ATTRIB_ARRAY_NORMALIZED: return .bool(at.normalized)
        case GL.VERTEX_ATTRIB_ARRAY_INTEGER where c.webgl2: return .bool(at.integer)
        case GL.VERTEX_ATTRIB_ARRAY_DIVISOR where c.webgl2 || c.enabledExtensions.contains("ANGLE_instanced_arrays"): return .number(Double(at.divisor))
        case GL.CURRENT_VERTEX_ATTRIB:
            let v = c.currentAttrib[i]
            switch c.currentAttribKind[i] {
            case .int:
                let b = WebGLBits.uint4(v).map { Double(Int32(bitPattern: $0)) }
                return .list([.string("i32")] + b.map { WebGLResult.number($0) })
            case .uint:
                let b = WebGLBits.uint4(v).map { Double($0) }
                return .list([.string("u32")] + b.map { WebGLResult.number($0) })
            default:
                return .list([.string("f32"), .number(Double(v.x)), .number(Double(v.y)), .number(Double(v.z)), .number(Double(v.w))])
            }
        default: c.error(GL.INVALID_ENUM); return .null
        }
    }

    private func dataURL(_ c: WebGLContext, type: String, quality: Double) -> String {
        c.syncCanvasSize()
        let w = c.dbWidth, h = c.dbHeight
        guard w > 0, h > 0 else { return "data:," }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let saved = c.readFramebuffer
        c.readFramebuffer = nil
        let savedAlign = c.packAlignment, savedRow = c.packRowLength, savedSkipP = c.packSkipPixels, savedSkipR = c.packSkipRows
        c.packAlignment = 4; c.packRowLength = 0; c.packSkipPixels = 0; c.packSkipRows = 0
        px.withUnsafeMutableBytes { c.readPixels(x: 0, y: 0, width: w, height: h, format: GL.RGBA, type: GL.UNSIGNED_BYTE, out: $0) }
        c.readFramebuffer = saved
        c.packAlignment = savedAlign; c.packRowLength = savedRow; c.packSkipPixels = savedSkipP; c.packSkipRows = savedSkipR
        _ = c.takeError()
        // GL rows are bottom-up.
        px = WebGLContext.flipRows(px, width: w, height: h, bpp: 4)
        if !c.attributes.premultipliedAlpha || !c.attributes.alpha {
            if !c.attributes.alpha { var i = 3; while i < px.count { px[i] = 255; i += 4 } }
        } else {
            WebGLContext.unpremultiply(&px)
        }
        return WebGLImageEncoder.dataURL(rgba: px, width: w, height: h, type: type, quality: quality)
    }

    // MARK: getParameter

    private func parameter(_ c: WebGLContext, _ p: Int) -> WebGLResult {
        func n(_ v: Int) -> WebGLResult { .number(Double(v)) }
        func fl(_ v: Float) -> WebGLResult { .number(Double(v)) }
        let L = c.limits
        switch p {
        case GL.ACTIVE_TEXTURE: return n(GL.TEXTURE0 + c.activeUnit)
        case GL.ALIASED_LINE_WIDTH_RANGE: return .numbers([1, 1])
        case GL.ALIASED_POINT_SIZE_RANGE: return .numbers([1, 511])
        case GL.ALPHA_BITS: return n(c.drawFramebuffer == nil ? (c.attributes.alpha ? 8 : 0) : Self.componentBits(c.drawFramebuffer?.colors[0].format, 0x8D53))
        case GL.RED_BITS, GL.GREEN_BITS, GL.BLUE_BITS:
            return n(c.drawFramebuffer == nil ? 8 : Self.componentBits(c.drawFramebuffer?.colors[0].format, 0x8D50 + (p - GL.RED_BITS)))
        case GL.DEPTH_BITS: return n(c.drawFramebuffer == nil ? (c.attributes.depth ? 24 : 0) : Self.componentBits(c.drawFramebuffer?.depth.format, 0x8D54))
        case GL.STENCIL_BITS: return n(c.drawFramebuffer == nil ? (c.attributes.stencil ? 8 : 0) : Self.componentBits(c.drawFramebuffer?.stencil.format, 0x8D55))
        case GL.ARRAY_BUFFER_BINDING: return n(c.arrayBuffer?.name ?? 0)
        case GL.ELEMENT_ARRAY_BUFFER_BINDING: return n(c.vao.elementBuffer?.name ?? 0)
        case GL.BLEND: return .bool(c.blend)
        case GL.BLEND_COLOR: return .numbers(c.blendColor.map { Double($0) })
        case GL.BLEND_DST_ALPHA: return n(c.blendDstAlpha)
        case GL.BLEND_DST_RGB: return n(c.blendDstRGB)
        case GL.BLEND_EQUATION_ALPHA: return n(c.blendEqAlpha)
        case GL.BLEND_EQUATION_RGB: return n(c.blendEqRGB)
        case GL.BLEND_SRC_ALPHA: return n(c.blendSrcAlpha)
        case GL.BLEND_SRC_RGB: return n(c.blendSrcRGB)
        case GL.COLOR_CLEAR_VALUE: return .numbers(c.clearColor.map { Double($0) })
        case GL.COLOR_WRITEMASK: return .list(c.colorMask.map { .bool($0) })
        case GL.COMPRESSED_TEXTURE_FORMATS: return .list([.string("u32")] + compressedFormats(c).map { .number(Double($0)) })
        case GL.CULL_FACE: return .bool(c.cullFace)
        case GL.CULL_FACE_MODE: return n(c.cullFaceMode)
        case GL.CURRENT_PROGRAM: return n(c.program?.name ?? 0)
        case GL.DEPTH_CLEAR_VALUE: return fl(c.clearDepth)
        case GL.DEPTH_FUNC: return n(c.depthFunc)
        case GL.DEPTH_RANGE: return .numbers([Double(c.depthRange.0), Double(c.depthRange.1)])
        case GL.DEPTH_TEST: return .bool(c.depthTest)
        case GL.DEPTH_WRITEMASK: return .bool(c.depthMask)
        case GL.DITHER: return .bool(c.dither)
        case GL.FRAMEBUFFER_BINDING: return n(c.drawFramebuffer?.name ?? 0)
        case GL.FRONT_FACE: return n(c.frontFace)
        case GL.GENERATE_MIPMAP_HINT: return n(c.generateMipmapHint)
        case GL.LINE_WIDTH: return fl(c.lineWidth)
        case GL.MAX_COMBINED_TEXTURE_IMAGE_UNITS: return n(L.maxCombinedTextureImageUnits)
        case GL.MAX_CUBE_MAP_TEXTURE_SIZE: return n(c.maxCubeMapSize)
        case GL.MAX_FRAGMENT_UNIFORM_VECTORS: return n(L.maxFragmentUniformVectors)
        case GL.MAX_RENDERBUFFER_SIZE: return n(c.maxRenderbufferSize)
        case GL.MAX_TEXTURE_IMAGE_UNITS: return n(L.maxTextureImageUnits)
        case GL.MAX_TEXTURE_SIZE: return n(c.maxTextureSize)
        case GL.MAX_VARYING_VECTORS: return n(L.maxVaryingVectors)
        case GL.MAX_VERTEX_ATTRIBS: return n(L.maxVertexAttribs)
        case GL.MAX_VERTEX_TEXTURE_IMAGE_UNITS: return n(L.maxVertexTextureImageUnits)
        case GL.MAX_VERTEX_UNIFORM_VECTORS: return n(L.maxVertexUniformVectors)
        case GL.MAX_VIEWPORT_DIMS: return .numbers([Double(c.maxTextureSize), Double(c.maxTextureSize)])
        case GL.PACK_ALIGNMENT: return n(c.packAlignment)
        case GL.POLYGON_OFFSET_FACTOR: return fl(c.polygonOffsetFactor)
        case GL.POLYGON_OFFSET_FILL: return .bool(c.polygonOffsetFill)
        case GL.POLYGON_OFFSET_UNITS: return fl(c.polygonOffsetUnits)
        case GL.RENDERBUFFER_BINDING: return n(c.renderbuffer?.name ?? 0)
        case GL.RENDERER: return .string(WebGLSurfaceInfo.renderer)
        case GL.SAMPLE_BUFFERS: return n(c.drawFramebuffer == nil ? (c.attributes.antialias ? 1 : 0) : 0)
        case GL.SAMPLE_COVERAGE_INVERT: return .bool(c.sampleCoverageInvert)
        case GL.SAMPLE_COVERAGE_VALUE: return fl(c.sampleCoverageValue)
        case GL.SAMPLES: return n(c.drawFramebuffer == nil ? (c.attributes.antialias ? c.maxSamples : 0) : 0)
        case GL.SAMPLE_ALPHA_TO_COVERAGE: return .bool(c.sampleAlphaToCoverage)
        case GL.SAMPLE_COVERAGE: return .bool(c.sampleCoverage)
        case GL.SCISSOR_BOX: return .numbers([Double(c.scissor.0), Double(c.scissor.1), Double(c.scissor.2), Double(c.scissor.3)])
        case GL.SCISSOR_TEST: return .bool(c.scissorTest)
        case GL.SHADING_LANGUAGE_VERSION: return .string(c.webgl2 ? "WebGL GLSL ES 3.00" : "WebGL GLSL ES 1.0 (1.0)")
        case GL.STENCIL_BACK_FAIL: return n(c.stencilBack.fail)
        case GL.STENCIL_BACK_FUNC: return n(c.stencilBack.function)
        case GL.STENCIL_BACK_PASS_DEPTH_FAIL: return n(c.stencilBack.zfail)
        case GL.STENCIL_BACK_PASS_DEPTH_PASS: return n(c.stencilBack.zpass)
        case GL.STENCIL_BACK_REF: return n(c.stencilBack.ref)
        case GL.STENCIL_BACK_VALUE_MASK: return n(Int(UInt32(truncatingIfNeeded: c.stencilBack.valueMask)))
        case GL.STENCIL_BACK_WRITEMASK: return n(Int(UInt32(truncatingIfNeeded: c.stencilBack.writeMask)))
        case GL.STENCIL_CLEAR_VALUE: return n(c.clearStencil)
        case GL.STENCIL_FAIL: return n(c.stencilFront.fail)
        case GL.STENCIL_FUNC: return n(c.stencilFront.function)
        case GL.STENCIL_PASS_DEPTH_FAIL: return n(c.stencilFront.zfail)
        case GL.STENCIL_PASS_DEPTH_PASS: return n(c.stencilFront.zpass)
        case GL.STENCIL_REF: return n(c.stencilFront.ref)
        case GL.STENCIL_TEST: return .bool(c.stencilTest)
        case GL.STENCIL_VALUE_MASK: return n(Int(UInt32(truncatingIfNeeded: c.stencilFront.valueMask)))
        case GL.STENCIL_WRITEMASK: return n(Int(UInt32(truncatingIfNeeded: c.stencilFront.writeMask)))
        case GL.SUBPIXEL_BITS: return n(4)
        case GL.TEXTURE_BINDING_2D: return n(c.units[c.activeUnit].tex2D?.name ?? 0)
        case GL.TEXTURE_BINDING_CUBE_MAP: return n(c.units[c.activeUnit].cube?.name ?? 0)
        case GL.UNPACK_ALIGNMENT: return n(c.unpackAlignment)
        case GL.UNPACK_COLORSPACE_CONVERSION_WEBGL: return n(c.unpackColorspaceConversion)
        case GL.UNPACK_FLIP_Y_WEBGL: return .bool(c.unpackFlipY)
        case GL.UNPACK_PREMULTIPLY_ALPHA_WEBGL: return .bool(c.unpackPremultiply)
        case GL.VENDOR: return .string(WebGLSurfaceInfo.vendor)
        case GL.VERSION: return .string(c.webgl2 ? "WebGL 2.0" : "WebGL 1.0")
        case GL.VIEWPORT: return .numbers([Double(c.viewport.0), Double(c.viewport.1), Double(c.viewport.2), Double(c.viewport.3)])
        case GL.IMPLEMENTATION_COLOR_READ_FORMAT, GL.IMPLEMENTATION_COLOR_READ_TYPE:
            let f: WebGLFormat
            if let rf = c.readFramebuffer {
                guard rf.readBuffer != GL.NONE, let fm = rf.colors[max(0, rf.readBuffer - GL.COLOR_ATTACHMENT0)].format else { c.error(GL.INVALID_OPERATION); return .null }
                f = fm
            } else { f = WebGLContext.rgba8Format }
            let (fmt, ty) = c.implementationReadFormat(f)
            return n(p == GL.IMPLEMENTATION_COLOR_READ_FORMAT ? fmt : ty)
        case GL.UNMASKED_VENDOR_WEBGL where c.enabledExtensions.contains("WEBGL_debug_renderer_info"): return .string(WebGLSurfaceInfo.unmaskedVendor)
        case GL.UNMASKED_RENDERER_WEBGL where c.enabledExtensions.contains("WEBGL_debug_renderer_info"): return .string(WebGLSurfaceInfo.unmaskedRenderer)
        case GL.MAX_TEXTURE_MAX_ANISOTROPY_EXT where c.enabledExtensions.contains("EXT_texture_filter_anisotropic"): return n(16)
        case GL.FRAGMENT_SHADER_DERIVATIVE_HINT where c.webgl2 || c.enabledExtensions.contains("OES_standard_derivatives"): return n(c.derivativeHint)
        case GL.VERTEX_ARRAY_BINDING where c.webgl2 || c.enabledExtensions.contains("OES_vertex_array_object"):
            return n(c.vao === c.defaultVAO ? 0 : c.vao.name)
        case GL.MAX_COLOR_ATTACHMENTS where c.webgl2 || c.enabledExtensions.contains("WEBGL_draw_buffers"): return n(L.maxDrawBuffers)
        case GL.MAX_DRAW_BUFFERS where c.webgl2 || c.enabledExtensions.contains("WEBGL_draw_buffers"): return n(L.maxDrawBuffers)
        case GL.DRAW_BUFFER0..<(GL.DRAW_BUFFER0 + 16) where c.webgl2 || c.enabledExtensions.contains("WEBGL_draw_buffers"):
            let i = p - GL.DRAW_BUFFER0
            guard i < L.maxDrawBuffers else { c.error(GL.INVALID_ENUM); return .null }
            if let f = c.drawFramebuffer { return n(f.drawBuffers[i]) }
            return n(i == 0 ? c.defaultDrawBuffer : GL.BACK)   // what Safari (ANGLE) reports for DRAW_BUFFER1…7
        default: break
        }
        guard c.webgl2 else { c.error(GL.INVALID_ENUM); return .null }
        switch p {
        case GL.COPY_READ_BUFFER_BINDING: return n(c.copyReadBuffer?.name ?? 0)
        case GL.COPY_WRITE_BUFFER_BINDING: return n(c.copyWriteBuffer?.name ?? 0)
        case GL.DRAW_FRAMEBUFFER_BINDING_: return n(c.drawFramebuffer?.name ?? 0)
        case GL.MAX_3D_TEXTURE_SIZE: return n(c.max3DTextureSize)
        case GL.MAX_ARRAY_TEXTURE_LAYERS: return n(c.maxArrayLayers)
        case GL.MAX_CLIENT_WAIT_TIMEOUT_WEBGL: return n(0)
        case GL.MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS: return n(WebGLSurfaceInfo.int("MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS", 233472))
        case GL.MAX_COMBINED_UNIFORM_BLOCKS: return n(24)
        case GL.MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS: return n(WebGLSurfaceInfo.int("MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS", 233472))
        case GL.MAX_ELEMENT_INDEX: return n(WebGLSurfaceInfo.int("MAX_ELEMENT_INDEX", 4294967294))
        case GL.MAX_ELEMENTS_INDICES: return n(WebGLSurfaceInfo.int("MAX_ELEMENTS_INDICES", 150000))
        case GL.MAX_ELEMENTS_VERTICES: return n(WebGLSurfaceInfo.int("MAX_ELEMENTS_VERTICES", 1048575))
        case GL.MAX_FRAGMENT_INPUT_COMPONENTS: return n(L.maxVaryingVectors * 4)
        case GL.MAX_FRAGMENT_UNIFORM_BLOCKS: return n(12)
        case GL.MAX_FRAGMENT_UNIFORM_COMPONENTS: return n(L.maxFragmentUniformVectors * 4)
        case GL.MAX_PROGRAM_TEXEL_OFFSET: return n(7)
        case GL.MIN_PROGRAM_TEXEL_OFFSET: return n(-8)
        case GL.MAX_SAMPLES: return n(c.maxSamples)
        case GL.MAX_SERVER_WAIT_TIMEOUT: return n(0)
        case GL.MAX_TEXTURE_LOD_BIAS: return n(WebGLSurfaceInfo.int("MAX_TEXTURE_LOD_BIAS", 16))
        case GL.MAX_TRANSFORM_FEEDBACK_INTERLEAVED_COMPONENTS: return n(WebGLSurfaceInfo.int("MAX_TRANSFORM_FEEDBACK_INTERLEAVED_COMPONENTS", 128))
        case GL.MAX_TRANSFORM_FEEDBACK_SEPARATE_ATTRIBS: return n(4)
        case GL.MAX_TRANSFORM_FEEDBACK_SEPARATE_COMPONENTS: return n(4)
        case GL.MAX_UNIFORM_BLOCK_SIZE: return n(16384)
        case GL.MAX_UNIFORM_BUFFER_BINDINGS: return n(24)
        case GL.MAX_VARYING_COMPONENTS: return n(L.maxVaryingVectors * 4)
        case GL.MAX_VERTEX_OUTPUT_COMPONENTS: return n(L.maxVaryingVectors * 4)
        case GL.MAX_VERTEX_UNIFORM_BLOCKS: return n(12)
        case GL.MAX_VERTEX_UNIFORM_COMPONENTS: return n(L.maxVertexUniformVectors * 4)
        case GL.PACK_ROW_LENGTH: return n(c.packRowLength)
        case GL.PACK_SKIP_PIXELS: return n(c.packSkipPixels)
        case GL.PACK_SKIP_ROWS: return n(c.packSkipRows)
        case GL.PIXEL_PACK_BUFFER_BINDING: return n(c.pixelPackBuffer?.name ?? 0)
        case GL.PIXEL_UNPACK_BUFFER_BINDING: return n(c.pixelUnpackBuffer?.name ?? 0)
        case GL.RASTERIZER_DISCARD: return .bool(c.rasterizerDiscard)
        case GL.READ_BUFFER: return n(c.readFramebuffer?.readBuffer ?? c.defaultReadBuffer)
        case GL.READ_FRAMEBUFFER_BINDING: return n(c.readFramebuffer?.name ?? 0)
        case GL.SAMPLER_BINDING: return n(c.units[c.activeUnit].sampler?.name ?? 0)
        case GL.TEXTURE_BINDING_2D_ARRAY: return n(c.units[c.activeUnit].tex2DArray?.name ?? 0)
        case GL.TEXTURE_BINDING_3D: return n(c.units[c.activeUnit].tex3D?.name ?? 0)
        case GL.TRANSFORM_FEEDBACK_ACTIVE, GL.TRANSFORM_FEEDBACK_PAUSED: return .bool(false)
        case GL.TRANSFORM_FEEDBACK_BINDING: return n(c.transformFeedback?.name ?? 0)
        case GL.TRANSFORM_FEEDBACK_BUFFER_BINDING: return n(c.transformFeedbackBuffer?.name ?? 0)
        case GL.UNIFORM_BUFFER_BINDING: return n(c.uniformBuffer?.name ?? 0)
        case GL.UNIFORM_BUFFER_OFFSET_ALIGNMENT: return n(WebGLSurfaceInfo.int("UNIFORM_BUFFER_OFFSET_ALIGNMENT", 16))
        case GL.UNPACK_IMAGE_HEIGHT: return n(c.unpackImageHeight)
        case GL.UNPACK_ROW_LENGTH: return n(c.unpackRowLength)
        case GL.UNPACK_SKIP_IMAGES: return n(c.unpackSkipImages)
        case GL.UNPACK_SKIP_PIXELS: return n(c.unpackSkipPixels)
        case GL.UNPACK_SKIP_ROWS: return n(c.unpackSkipRows)
        case 0x8B8B: return n(c.derivativeHint)
        default:
            c.error(GL.INVALID_ENUM)
            return .null
        }
    }

    private func compressedFormats(_ c: WebGLContext) -> [Int] {
        var out: [Int] = []
        if c.enabledExtensions.contains("WEBGL_compressed_texture_astc") { out += (0..<14).map { 0x93B0 + $0 } + (0..<14).map { 0x93D0 + $0 } }
        if c.enabledExtensions.contains("WEBGL_compressed_texture_etc") { out += Array(0x9270...0x9279) }
        if c.enabledExtensions.contains("WEBGL_compressed_texture_etc1") { out.append(0x8D64) }
        if c.enabledExtensions.contains("WEBGL_compressed_texture_pvrtc") || c.enabledExtensions.contains("WEBKIT_WEBGL_compressed_texture_pvrtc") {
            out += [0x8C00, 0x8C01, 0x8C02, 0x8C03]
        }
        return out
    }
}

extension GL {
    static let DRAW_FRAMEBUFFER_BINDING_ = 0x8CA6
    static let TRANSFORM_FEEDBACK_ACTIVE = 0x8E24, TRANSFORM_FEEDBACK_PAUSED = 0x8E23
}

/// PNG / JPEG data URLs for `toDataURL` on a WebGL canvas.
nonisolated enum WebGLImageEncoder {
    static func dataURL(rgba: [UInt8], width: Int, height: Int, type: String, quality: Double) -> String {
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return "data:," }
        let jpeg = type == "image/jpeg"
        let data = NSMutableData()
        let uti = (jpeg ? "public.jpeg" : "public.png") as CFString
        guard let dest = CGImageDestinationCreateWithData(data, uti, 1, nil) else { return "data:," }
        var props: [CFString: Any] = [:]
        if jpeg { props[kCGImageDestinationLossyCompressionQuality] = quality >= 0 && quality <= 1 ? quality : 0.92 }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return "data:," }
        return "data:\(jpeg ? "image/jpeg" : "image/png");base64," + (data as Data).base64EncodedString()
    }
}

nonisolated enum WebGLBits {
    static func float4(_ u: [UInt32]) -> SIMD4<Float> {
        SIMD4(Float(bitPattern: u[0]), Float(bitPattern: u[1]), Float(bitPattern: u[2]), Float(bitPattern: u[3]))
    }
    static func uint4(_ v: SIMD4<Float>) -> [UInt32] { [v.x.bitPattern, v.y.bitPattern, v.z.bitPattern, v.w.bitPattern] }
}
