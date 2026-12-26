// WebGLContextDraw.swift
//
// WebGL (2026-10-22): command encoding — the drawing buffer, render passes (one open
// MTLRenderCommandEncoder per bound target, clears folded into load actions when possible),
// render pipeline / depth-stencil / sampler state caches, draw calls (with WebGL's range
// validation, and TRIANGLE_FAN / LINE_LOOP / 8-bit indices rewritten for Metal), clears,
// readPixels, blitFramebuffer, copyTex*, and presentation (`present`, at the end of the task
// that drew: flips the image to top-first, applies alpha / premultipliedAlpha, commits, and
// hands the frame to the canvas).

import Foundation
import Metal
import CoreGraphics

extension WebGLContext {

    // MARK: Drawing buffer

    func resizeDrawingBuffer(_ w0: Int, _ h0: Int, force: Bool = false) {
        var w = max(1, min(w0, maxTextureSize)), h = max(1, min(h0, maxTextureSize))
        // WebKit caps a canvas at 4096 × 4096 worth of pixels; scale down keeping the aspect ratio.
        let maxArea = 16_777_216
        if w * h > maxArea {
            let s = (Double(maxArea) / Double(w * h)).squareRoot()
            w = max(1, Int(Double(w) * s)); h = max(1, Int(Double(h) * s))
        }
        if w0 == 0 || h0 == 0 { w = max(w0, 1); h = max(h0, 1) }
        guard force || w != dbWidth || h != dbHeight || dbColor == nil else { return }
        endEncoder()
        dbWidth = w
        dbHeight = h
        let samples = dbSamples
        let cd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        cd.usage = [.renderTarget, .shaderRead]
        cd.storageMode = .private
        if samples > 1 {
            cd.textureType = .type2DMultisample
            cd.sampleCount = samples
            dbColor = device.makeTexture(descriptor: cd)
            let rd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
            rd.usage = [.renderTarget, .shaderRead]
            rd.storageMode = .private
            dbResolve = device.makeTexture(descriptor: rd)
        } else {
            dbColor = device.makeTexture(descriptor: cd)
            dbResolve = nil
        }
        if attributes.depth || attributes.stencil {
            let pf: MTLPixelFormat = attributes.stencil ? .depth32Float_stencil8 : .depth32Float
            let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pf, width: w, height: h, mipmapped: false)
            dd.usage = [.renderTarget]
            dd.storageMode = .private
            if samples > 1 { dd.textureType = .type2DMultisample; dd.sampleCount = samples }
            dbDepthStencil = device.makeTexture(descriptor: dd)
        } else {
            dbDepthStencil = nil
        }
        dbColor?.label = "rn.webgl.drawingBuffer"
        // A resized drawing buffer is cleared (HTML canvas: setting width/height resets it).
        pendingClears[Self.defaultTargetKey] = PendingClear(color: [0, 0, 0, 0], depth: 1, stencil: 0)
        dirtySincePresent = true
    }

    /// Re-reads the canvas size (the page may have changed width / height).
    func syncCanvasSize() {
        let (w, h) = canvasSize()
        if w != dbWidth || h != dbHeight { resizeDrawingBuffer(w, h) }
    }

    static let defaultTargetKey = "default"

    // MARK: Recording (replayed on the WebGL thread: WebGLRenderThread.swift)

    /// Records Metal work for the command buffer `commandSerial`.
    func record(_ body: @escaping (WebGLGPUWorker) -> Void) {
        recordedSinceCommit = true
        guard WebGLRenderThread.enabled else { body(gpu); return }
        // Batched: one queue hop per `recordBatchSize` commands (a dispatch_async per draw was
        // the largest part of a draw's page-thread cost).
        recordBatch.append(body)
        if recordBatch.count >= WebGLRenderThread.recordBatchSize { sendRecordBatch() }
    }

    /// Hands the recorded batch to the WebGL thread (in order).
    func sendRecordBatch() {
        guard !recordBatch.isEmpty else { return }
        let batch = recordBatch, w = gpu
        recordBatch = []
        recordBatch.reserveCapacity(WebGLRenderThread.recordBatchSize)
        WebGLRenderThread.queue.async { for b in batch { b(w) } }
    }

    /// Records work in the render pass the recording has open.
    func recordInPass(_ body: @escaping (MTLRenderCommandEncoder) -> Void) {
        record { w in if let e = w.encoder { body(e) } }
    }

    /// Records work that needs the command buffer itself (blits, extra passes): the open pass ends first.
    func recordInBuffer(_ body: @escaping (MTLCommandBuffer) -> Void) {
        record { w in
            w.endPass()
            if let cb = w.commandBuffer() { body(cb) }
        }
    }

    /// Ends the open pass and submits what was recorded. `wait` = until the GPU finished everything
    /// submitted so far (the WebGL thread drained first).
    func flushCommands(wait: Bool = false) {
        endEncoder()
        var serial: UInt64?
        if recordedSinceCommit {
            recordedSinceCommit = false
            serial = commandSerial
            commandSerial += 1
        }
        sendRecordBatch()
        guard serial != nil || wait else { return }
        let w = gpu
        let work = {
            if let serial { w.commit(serial: serial) }
            if wait { w.waitIdle() }
        }
        if !WebGLRenderThread.enabled { work(); return }
        if wait { WebGLRenderThread.queue.sync(execute: work); return }
        // At most `maxQueuedCommits` command buffers waiting to be encoded.
        let sem = queuedCommits
        sem.wait()
        WebGLRenderThread.queue.async { work(); sem.signal() }
    }

    // MARK: Render targets

    struct RenderTarget {
        var key: String
        var colors: [(texture: MTLTexture, level: Int, slice: Int, plane: Int, resolve: MTLTexture?, format: WebGLFormat)?]
        var depth: MTLTexture?
        var depthLevel = 0, depthSlice = 0
        var stencil: MTLTexture?
        var width: Int
        var height: Int
        var samples: Int
        var isDefault: Bool
    }

    static let rgba8Format = WebGLFormat(sized: GL.RGBA8, pixelFormat: .rgba8Unorm, metalBytes: 4)

    func drawTarget() -> RenderTarget? {
        guard let f = drawFramebuffer else {
            syncCanvasSize()
            guard let color = dbColor else { return nil }
            var colors: [(MTLTexture, Int, Int, Int, MTLTexture?, WebGLFormat)?] = []
            colors.append(defaultDrawBuffer == GL.NONE ? nil : (color, 0, 0, 0, dbResolve, Self.rgba8Format))
            let ds = dbDepthStencil
            return RenderTarget(key: Self.defaultTargetKey, colors: colors.map { $0.map { (texture: $0.0, level: $0.1, slice: $0.2, plane: $0.3, resolve: $0.4, format: $0.5) } },
                                depth: ds, stencil: attributes.stencil ? ds : nil, width: dbWidth, height: dbHeight, samples: dbSamples, isDefault: true)
        }
        return target(of: f, draw: true)
    }

    func target(of f: WebGLFramebufferObject, draw: Bool) -> RenderTarget? {
        guard framebufferStatus(f) == GL.FRAMEBUFFER_COMPLETE else { return nil }
        // The key names the attachments (one hash: string building per draw was ~10 % of a draw).
        var kh = Hasher()
        var colors: [(texture: MTLTexture, level: Int, slice: Int, plane: Int, resolve: MTLTexture?, format: WebGLFormat)?] = []
        var w = Int.max, h = Int.max, samples = 1
        let slots = draw ? f.drawBuffers : [f.readBuffer]
        for (i, b) in slots.enumerated() {
            guard b != GL.NONE else { colors.append(nil); continue }
            let k = b - GL.COLOR_ATTACHMENT0
            guard k >= 0, k < f.colors.count else { colors.append(nil); continue }
            let a = f.colors[k]
            guard let tex = a.metalTexture, let fmt = a.format else { colors.append(nil); continue }
            let isLayered = a.texture?.target == GL.TEXTURE_2D_ARRAY || a.texture?.target == GL.TEXTURE_3D
            let slice = a.texture?.target == GL.TEXTURE_CUBE_MAP ? a.face : (a.texture?.target == GL.TEXTURE_2D_ARRAY ? a.layer : 0)
            let plane = a.texture?.target == GL.TEXTURE_3D ? a.layer : 0
            colors.append((tex, a.level, slice, plane, nil, fmt))
            let (aw, ah) = a.size
            w = min(w, aw); h = min(h, ah)
            samples = max(1, a.samples)
            kh.combine(i); kh.combine(ObjectIdentifier(tex)); kh.combine(a.level); kh.combine(slice); kh.combine(plane)
            _ = isLayered
        }
        while let last = colors.last, last == nil { colors.removeLast() }
        var depth: MTLTexture?, stencil: MTLTexture?
        var dl = 0, dsl = 0
        if let t = f.depth.metalTexture, f.depth.format?.isDepth == true {
            depth = t
            dl = f.depth.level
            dsl = f.depth.texture?.target == GL.TEXTURE_CUBE_MAP ? f.depth.face : f.depth.layer
            let (aw, ah) = f.depth.size
            w = min(w, aw); h = min(h, ah)
            samples = max(samples, f.depth.samples)
            kh.combine(-1); kh.combine(ObjectIdentifier(t)); kh.combine(dl)
        }
        if let t = f.stencil.metalTexture, f.stencil.format?.isStencil == true {
            stencil = t
            let (aw, ah) = f.stencil.size
            w = min(w, aw); h = min(h, ah)
            kh.combine(-2); kh.combine(ObjectIdentifier(t))
        }
        if w == Int.max { return nil }
        let key = "fb\(f.name):\(kh.finalize())"
        var rt = RenderTarget(key: key, colors: colors, depth: depth, stencil: stencil, width: w, height: h, samples: samples, isDefault: false)
        rt.depthLevel = dl
        rt.depthSlice = dsl
        return rt
    }

    func endEncoder() {
        if encoderTargetKey != nil { record { $0.endPass() } }
        encoderTargetKey = nil
        encoderDraws = 0
    }

    func endEncoderIfTargets(_ f: WebGLFramebufferObject) {
        if let k = encoderTargetKey, k.hasPrefix("fb\(f.name):") { endEncoder() }
    }

    func endEncoderIfSamples(_ t: WebGLTextureObject) {
        // A texture being respecified: draws already recorded keep the old Metal texture.
        _ = t
    }

    /// Opens (records) the render pass for `rt` unless it is the open one, with its pending clear as
    /// load actions. false = nothing to render into.
    func beginPass(for rt: RenderTarget) -> Bool {
        if encoderTargetKey == rt.key { return true }
        endEncoder()
        let pd = MTLRenderPassDescriptor()
        let clear = pendingClears.removeValue(forKey: rt.key)
        for (i, c) in rt.colors.enumerated() {
            guard let c else { continue }
            let a = pd.colorAttachments[i]!
            a.texture = c.texture
            a.level = c.level
            a.slice = c.slice
            a.depthPlane = c.plane
            if let cc = clear?.color {
                a.loadAction = .clear
                a.clearColor = MTLClearColor(red: Double(cc[0]), green: Double(cc[1]), blue: Double(cc[2]), alpha: Double(cc[3]))
            } else {
                a.loadAction = .load
            }
            if let r = c.resolve {
                a.resolveTexture = r
                a.storeAction = .storeAndMultisampleResolve
            } else {
                a.storeAction = .store
            }
        }
        if let d = rt.depth {
            pd.depthAttachment.texture = d
            pd.depthAttachment.level = rt.depthLevel
            pd.depthAttachment.slice = rt.depthSlice
            if let cd = clear?.depth { pd.depthAttachment.loadAction = .clear; pd.depthAttachment.clearDepth = Double(cd) }
            else { pd.depthAttachment.loadAction = .load }
            pd.depthAttachment.storeAction = .store
        }
        if let s = rt.stencil {
            pd.stencilAttachment.texture = s
            pd.stencilAttachment.level = rt.depthLevel
            pd.stencilAttachment.slice = rt.depthSlice
            if let cs = clear?.stencil { pd.stencilAttachment.loadAction = .clear; pd.stencilAttachment.clearStencil = UInt32(cs & 0xFF) }
            else { pd.stencilAttachment.loadAction = .load }
            pd.stencilAttachment.storeAction = .store
        }
        if rt.colors.allSatisfy({ $0 == nil }) && rt.depth == nil && rt.stencil == nil { return false }
        if rt.colors.allSatisfy({ $0 == nil }) {
            pd.renderTargetWidth = rt.width
            pd.renderTargetHeight = rt.height
            pd.defaultRasterSampleCount = rt.samples
        }
        let label = rt.isDefault ? "rn.webgl.default" : "rn.webgl.fbo"
        record { $0.beginPass(pd, label: label) }
        encoderTargetKey = rt.key
        encoderDraws = 0
        if rt.isDefault { dirtySincePresent = true }
        return true
    }

    /// Applies a clear pending for `rt` (a pass with only load actions).
    func applyPendingClear(_ key: String) {
        guard pendingClears[key] != nil else { return }
        if key == Self.defaultTargetKey {
            guard let rt = drawTargetDefault() else { return }
            _ = beginPass(for: rt)
            endEncoder()
        } else if let f = framebuffers.values.first(where: { "fb\($0.name)" == key.prefix(while: { $0 != ":" }) }), let rt = target(of: f, draw: true), rt.key == key {
            _ = beginPass(for: rt)
            endEncoder()
        }
    }

    func drawTargetDefault() -> RenderTarget? {
        let saved = drawFramebuffer
        drawFramebuffer = nil
        defer { drawFramebuffer = saved }
        return drawTarget()
    }

    // MARK: Clear

    func clear(_ mask: Int) {
        guard mask & ~(GL.COLOR_BUFFER_BIT | GL.DEPTH_BUFFER_BIT | GL.STENCIL_BUFFER_BIT) == 0 else { return error(GL.INVALID_VALUE) }
        guard framebufferStatus(drawFramebuffer) == GL.FRAMEBUFFER_COMPLETE else { return error(GL.INVALID_FRAMEBUFFER_OPERATION) }
        guard !rasterizerDiscard else { return }
        guard let rt = drawTarget() else { return }
        let wantColor = mask & GL.COLOR_BUFFER_BIT != 0 && rt.colors.contains { $0 != nil }
        let wantDepth = mask & GL.DEPTH_BUFFER_BIT != 0 && rt.depth != nil
        let wantStencil = mask & GL.STENCIL_BUFFER_BIT != 0 && rt.stencil != nil
        guard wantColor || wantDepth || wantStencil else { return }
        if rt.colors.contains(where: { $0?.format.isInteger == true }) && wantColor { return error(GL.INVALID_OPERATION) }
        let fullScissor = !scissorTest || (scissor.0 <= 0 && scissor.1 <= 0 && scissor.0 + scissor.2 >= rt.width && scissor.1 + scissor.3 >= rt.height)
        let fullColor = colorMask.allSatisfy { $0 }
        let fullStencil = (stencilFront.writeMask & 0xFF) == 0xFF
        let simple = fullScissor && (!wantColor || fullColor) && (!wantDepth || depthMask) && (!wantStencil || fullStencil)
        if rt.isDefault { dirtySincePresent = true }
        // Clamp the clear color for normalized targets.
        var color = clearColor
        if rt.colors.contains(where: { $0.map { !$0.format.isFloat } ?? false }) { color = color.map { min(max($0, 0), 1) } }
        if simple && (encoderTargetKey != rt.key || encoderDraws == 0) {
            if encoderTargetKey == rt.key { endEncoder() }
            var pc = pendingClears[rt.key] ?? PendingClear()
            if wantColor { pc.color = color }
            if wantDepth { pc.depth = min(max(clearDepth, 0), 1) }
            if wantStencil { pc.stencil = clearStencil }
            // A load action clears the whole attachment: what isn't cleared must be loaded, so a
            // partial clear (color only, with depth to keep) needs the other planes loaded — fine,
            // nil entries load.
            pendingClears[rt.key] = pc
            return
        }
        clearWithQuad(rt, color: wantColor ? color : nil, depth: wantDepth ? min(max(clearDepth, 0), 1) : nil, stencil: wantStencil ? clearStencil : nil)
    }

    private func clearWithQuad(_ rt: RenderTarget, color: [Float]?, depth: Float?, stencil: Int?) {
        guard beginPass(for: rt) else { return }
        let formats = rt.colors.map { $0?.texture.pixelFormat ?? .invalid }
        let kinds = rt.colors.map { c -> Int in guard let f = c?.format else { return 0 }; return f.isInteger ? (f.isSigned ? 1 : 2) : 0 }
        let mask: MTLColorWriteMask = color == nil ? [] : colorWriteMask()
        let key = "\(formats.map { $0.rawValue })|\(kinds)|\(rt.depth?.pixelFormat.rawValue ?? 0)|\(rt.stencil?.pixelFormat.rawValue ?? 0)|\(rt.samples)|\(mask.rawValue)"
        var pipe = clearPipelines[key]
        if pipe == nil {
            var src = "#include <metal_stdlib>\nusing namespace metal;\nstruct VOut { float4 p [[position]]; };\n"
            src += "vertex VOut cv(uint vid [[vertex_id]], constant float& z [[buffer(0)]]) { float2 q = float2((vid << 1) & 2, vid & 2); VOut o; o.p = float4(q * 2.0 - 1.0, z, 1.0); return o; }\n"
            if formats.contains(where: { $0 != .invalid }) {
                src += "struct FOut {"
                for (i, f) in formats.enumerated() where f != .invalid {
                    let t = kinds[i] == 1 ? "int4" : kinds[i] == 2 ? "uint4" : "float4"
                    src += " \(t) c\(i) [[color(\(i))]];"
                }
                src += " };\nfragment FOut cf(constant float4& c [[buffer(0)]]) { FOut o;"
                for (i, f) in formats.enumerated() where f != .invalid {
                    let t = kinds[i] == 1 ? "int4" : kinds[i] == 2 ? "uint4" : "float4"
                    src += " o.c\(i) = \(t)(c);"
                }
                src += " return o; }\n"
            } else {
                src += "fragment void cf(constant float4& c [[buffer(0)]]) { }\n"
            }
            guard let lib = try? device.makeLibrary(source: src, options: nil) else { return }
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "cv")
            d.fragmentFunction = lib.makeFunction(name: "cf")
            for (i, f) in formats.enumerated() where f != .invalid {
                d.colorAttachments[i].pixelFormat = f
                d.colorAttachments[i].writeMask = mask
            }
            d.depthAttachmentPixelFormat = rt.depth?.pixelFormat ?? .invalid
            d.stencilAttachmentPixelFormat = rt.stencil?.pixelFormat ?? .invalid
            d.rasterSampleCount = rt.samples
            pipe = try? device.makeRenderPipelineState(descriptor: d)
            clearPipelines[key] = pipe
        }
        guard let pipe else { return }
        let ds = MTLDepthStencilDescriptor()
        ds.depthCompareFunction = .always
        ds.isDepthWriteEnabled = depth != nil
        if stencil != nil {
            let s = MTLStencilDescriptor()
            s.stencilCompareFunction = .always
            s.depthStencilPassOperation = .replace
            s.writeMask = UInt32(stencilFront.writeMask & 0xFF)
            ds.frontFaceStencil = s
            ds.backFaceStencil = s
        }
        let dss = device.makeDepthStencilState(descriptor: ds)
        let ref = UInt32((stencil ?? 0) & 0xFF)
        let vp = MTLViewport(originX: 0, originY: 0, width: Double(rt.width), height: Double(rt.height), znear: 0, zfar: 1)
        let sc = scissorRect(rt)
        let z0 = depth ?? 0
        let c0 = SIMD4<Float>(color ?? [0, 0, 0, 0])
        recordInPass { e in
            e.setRenderPipelineState(pipe)
            e.setDepthStencilState(dss)
            e.setStencilReferenceValue(ref)
            e.setCullMode(.none)
            e.setViewport(vp)
            e.setScissorRect(sc)
            var z = z0, c = c0
            e.setVertexBytes(&z, length: 4, index: 0)
            e.setFragmentBytes(&c, length: 16, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        encoderDraws += 1
    }

    func colorWriteMask() -> MTLColorWriteMask {
        var m: MTLColorWriteMask = []
        if colorMask[0] { m.insert(.red) }
        if colorMask[1] { m.insert(.green) }
        if colorMask[2] { m.insert(.blue) }
        if colorMask[3] { m.insert(.alpha) }
        return m
    }

    func scissorRect(_ rt: RenderTarget) -> MTLScissorRect {
        guard scissorTest else { return MTLScissorRect(x: 0, y: 0, width: rt.width, height: rt.height) }
        let x0 = max(0, min(scissor.0, rt.width)), y0 = max(0, min(scissor.1, rt.height))
        let x1 = max(x0, min(scissor.0 + max(scissor.2, 0), rt.width)), y1 = max(y0, min(scissor.1 + max(scissor.3, 0), rt.height))
        return MTLScissorRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Fills a new texture / renderbuffer with zeros (WebGL: no uninitialized reads).
    func clearNewImage(_ t: MTLTexture, format: WebGLFormat) {
        if format.metalBytes == 0 && !format.isDepth && !format.isStencil { return }   // compressed: always uploaded whole
        if t.storageMode == .private {
            endEncoder()
            recordInBuffer { cb in Self.clearPrivateImage(cb, t, format: format) }
            return
        }
        guard t.storageMode == .shared, format.metalBytes > 0 else { return }
        for level in 0..<t.mipmapLevelCount {
            let w = max(1, t.width >> level), h = max(1, t.height >> level)
            let d = t.textureType == .type3D ? max(1, t.depth >> level) : 1
            let slices = t.textureType == .typeCube ? 6 : t.textureType == .type2DArray ? t.arrayLength : 1
            let zero = [UInt8](repeating: 0, count: w * h * d * format.metalBytes)
            zero.withUnsafeBytes { raw in
                for s in 0..<slices {
                    t.replace(region: MTLRegionMake3D(0, 0, 0, w, h, d), mipmapLevel: level, slice: s, withBytes: raw.baseAddress!,
                              bytesPerRow: w * format.metalBytes, bytesPerImage: w * h * format.metalBytes)
                }
            }
        }
    }

    private static func clearPrivateImage(_ cb: MTLCommandBuffer, _ t: MTLTexture, format: WebGLFormat) {
        let slices = t.textureType == .typeCube ? 6 : t.textureType == .type2DArray ? t.arrayLength : 1
        for level in 0..<t.mipmapLevelCount {
            for s in 0..<slices {
                let pd = MTLRenderPassDescriptor()
                if format.isDepth || format.isStencil {
                    if format.isDepth {
                        pd.depthAttachment.texture = t; pd.depthAttachment.level = level; pd.depthAttachment.slice = s
                        pd.depthAttachment.loadAction = .clear; pd.depthAttachment.clearDepth = 0; pd.depthAttachment.storeAction = .store
                    }
                    if format.isStencil {
                        pd.stencilAttachment.texture = t; pd.stencilAttachment.level = level; pd.stencilAttachment.slice = s
                        pd.stencilAttachment.loadAction = .clear; pd.stencilAttachment.clearStencil = 0; pd.stencilAttachment.storeAction = .store
                    }
                } else {
                    pd.colorAttachments[0].texture = t; pd.colorAttachments[0].level = level; pd.colorAttachments[0].slice = s
                    pd.colorAttachments[0].loadAction = .clear; pd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                    pd.colorAttachments[0].storeAction = .store
                }
                cb.makeRenderCommandEncoder(descriptor: pd)?.endEncoding()
            }
        }
    }

    // MARK: Draws

    func drawArrays(_ mode: Int, first: Int, count: Int, instances: Int) {
        guard first >= 0, count >= 0, instances >= 0 else { return error(GL.INVALID_VALUE) }
        guard let prim = primitive(mode) else { return error(GL.INVALID_ENUM) }
        guard count > 0, instances > 0 else { _ = validateDraw(); return }
        guard let state = prepareDraw(maxVertex: first + count - 1, instances: instances) else { return }
        defer { encoderDraws += 1 }
        if program?.linkedProgram?.usesFlat == true, mode != GL.POINTS {
            drawProvokingLast(state, mode: mode, indices: (0..<count).map { UInt32(first + $0) }, instances: instances)
            return
        }
        switch mode {
        case GL.TRIANGLE_FAN, GL.LINE_LOOP:
            guard count >= (mode == GL.LINE_LOOP ? 2 : 3) else { return }
            var idx: [UInt32] = []
            if mode == GL.TRIANGLE_FAN {
                idx.reserveCapacity((count - 2) * 3)
                for i in 1..<(count - 1) { idx.append(UInt32(first)); idx.append(UInt32(first + i)); idx.append(UInt32(first + i + 1)) }
            } else {
                for i in 0..<count { idx.append(UInt32(first + i)) }
                idx.append(UInt32(first))
            }
            guard let ib = idx.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) else { return }
            let n = idx.count
            recordDraw(state) { e in
                e.drawIndexedPrimitives(type: prim, indexCount: n, indexType: .uint32, indexBuffer: ib, indexBufferOffset: 0, instanceCount: instances)
            }
        default:
            recordDraw(state) { e in e.drawPrimitives(type: prim, vertexStart: first, vertexCount: count, instanceCount: instances) }
        }
    }

    func drawElements(_ mode: Int, count: Int, type: Int, offset: Int, instances: Int) {
        guard count >= 0, offset >= 0, instances >= 0 else { return error(GL.INVALID_VALUE) }
        guard let prim = primitive(mode) else { return error(GL.INVALID_ENUM) }
        let size: Int
        switch type {
        case GL.UNSIGNED_BYTE: size = 1
        case GL.UNSIGNED_SHORT: size = 2
        case GL.UNSIGNED_INT:
            guard webgl2 || enabledExtensions.contains("OES_element_index_uint") else { return error(GL.INVALID_ENUM) }
            size = 4
        default: return error(GL.INVALID_ENUM)
        }
        guard offset % size == 0 else { return error(GL.INVALID_OPERATION) }
        guard let eb = vao.elementBuffer else { return error(GL.INVALID_OPERATION) }
        guard offset + count * size <= eb.size else { return error(GL.INVALID_OPERATION) }
        guard count > 0, instances > 0 else { _ = validateDraw(); return }
        let maxIndex = self.maxIndex(eb, type: type, offset: offset, count: count)
        guard let state = prepareDraw(maxVertex: maxIndex, instances: instances) else { return }
        guard let mb = eb.buffer else { return }
        defer { encoderDraws += 1 }
        eb.lastUse = commandSerial
        let flat = program?.linkedProgram?.usesFlat == true && mode != GL.POINTS
        if flat || mode == GL.TRIANGLE_FAN || mode == GL.LINE_LOOP || type == GL.UNSIGNED_BYTE || offset % 4 != 0 {
            // Rewrite the indices as 32-bit (fans → triangles, loops → closed strips, bytes → 32-bit).
            let src = mb.contents() + offset
            func at(_ i: Int) -> UInt32 {
                switch size { case 1: return UInt32(src.load(fromByteOffset: i, as: UInt8.self))
                case 2: return UInt32(src.load(fromByteOffset: i * 2, as: UInt16.self))
                default: return src.load(fromByteOffset: i * 4, as: UInt32.self) }
            }
            var idx: [UInt32] = []
            if flat {
                drawProvokingLast(state, mode: mode, indices: (0..<count).map { at($0) }, instances: instances)
                return
            }
            if mode == GL.TRIANGLE_FAN {
                guard count >= 3 else { return }
                for i in 1..<(count - 1) { idx.append(at(0)); idx.append(at(i)); idx.append(at(i + 1)) }
            } else if mode == GL.LINE_LOOP {
                guard count >= 2 else { return }
                for i in 0..<count { idx.append(at(i)) }
                idx.append(at(0))
            } else {
                idx = (0..<count).map { at($0) }
            }
            guard let ib = idx.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 4), options: .storageModeShared) }) else { return }
            let n = idx.count
            recordDraw(state) { e in
                e.drawIndexedPrimitives(type: prim, indexCount: n, indexType: .uint32, indexBuffer: ib, indexBufferOffset: 0, instanceCount: instances)
            }
        } else {
            let it: MTLIndexType = size == 2 ? .uint16 : .uint32
            recordDraw(state) { e in
                e.drawIndexedPrimitives(type: prim, indexCount: count, indexType: it, indexBuffer: mb, indexBufferOffset: offset, instanceCount: instances)
            }
        }
    }

    /// GL's flat varyings come from the LAST vertex of a primitive, Metal's from the first: every
    /// primitive is drawn as a list with its indices rotated so GL's provoking vertex leads (a cyclic
    /// rotation keeps a triangle's winding).
    func drawProvokingLast(_ state: DrawState, mode: Int, indices v: [UInt32], instances: Int) {
        var idx: [UInt32] = []
        let n = v.count
        var type: MTLPrimitiveType = .triangle
        switch mode {
        case GL.TRIANGLES:
            var k = 0
            while k + 2 < n { idx += [v[k + 2], v[k], v[k + 1]]; k += 3 }
        case GL.TRIANGLE_STRIP:
            if n >= 3 { for k in 0..<(n - 2) { idx += k % 2 == 0 ? [v[k + 2], v[k], v[k + 1]] : [v[k + 2], v[k + 1], v[k]] } }
        case GL.TRIANGLE_FAN:
            if n >= 3 { for k in 0..<(n - 2) { idx += [v[k + 2], v[0], v[k + 1]] } }
        case GL.LINES:
            type = .line
            var k = 0
            while k + 1 < n { idx += [v[k + 1], v[k]]; k += 2 }
        case GL.LINE_STRIP, GL.LINE_LOOP:
            type = .line
            if n >= 2 { for k in 0..<(n - 1) { idx += [v[k + 1], v[k]] } }
            if mode == GL.LINE_LOOP && n >= 2 { idx += [v[0], v[n - 1]] }
        default:
            return
        }
        guard !idx.isEmpty, let ib = idx.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) else { return }
        let count = idx.count
        let t = type
        recordDraw(state) { e in
            e.drawIndexedPrimitives(type: t, indexCount: count, indexType: .uint32, indexBuffer: ib, indexBufferOffset: 0, instanceCount: instances)
        }
    }

    /// Records one draw: its state is applied on the WebGL thread (waiting there for the program's
    /// compile); a program that failed to compile or a pipeline that failed draws nothing.
    func recordDraw(_ state: DrawState, _ draw: @escaping (MTLRenderCommandEncoder) -> Void) {
        let device = self.device
        recordInPass { e in
            guard state.apply(e, device: device) else { return }
            draw(e)
        }
    }

    func primitive(_ mode: Int) -> MTLPrimitiveType? {
        switch mode {
        case GL.POINTS: return .point
        case GL.LINES: return .line
        case GL.LINE_STRIP: return .lineStrip
        case GL.LINE_LOOP: return .lineStrip
        case GL.TRIANGLES, GL.TRIANGLE_FAN: return .triangle
        case GL.TRIANGLE_STRIP: return .triangleStrip
        default: return nil
        }
    }

    func maxIndex(_ b: WebGLBufferObject, type: Int, offset: Int, count: Int) -> Int {
        var h = Hasher()
        h.combine(type); h.combine(offset); h.combine(count)
        let key = h.finalize()
        if let m = b.maxIndexCache[key] { return m }
        guard let mb = b.buffer else { return -1 }
        let p = mb.contents() + offset
        var m = -1
        switch type {
        case GL.UNSIGNED_BYTE:
            let q = p.assumingMemoryBound(to: UInt8.self)
            for i in 0..<count { m = max(m, Int(q[i])) }
        case GL.UNSIGNED_SHORT:
            let q = p.assumingMemoryBound(to: UInt16.self)
            for i in 0..<count { let v = Int(q[i]); if v != 0xFFFF || !webgl2 { m = max(m, v) } }
        default:
            let q = p.assumingMemoryBound(to: UInt32.self)
            for i in 0..<count { let v = q[i]; if v != 0xFFFF_FFFF || !webgl2 { m = max(m, Int(v)) } }
        }
        if b.maxIndexCache.count > 64 { b.maxIndexCache.removeAll() }
        b.maxIndexCache[key] = m
        return m
    }

    /// Errors a draw reports even when it draws nothing.
    func validateDraw() -> Bool {
        guard let p = program else { error(GL.INVALID_OPERATION); return false }
        guard waitForCompile(p, block: !WebGLRenderThread.enabled) else { error(GL.INVALID_OPERATION); return false }
        guard framebufferStatus(drawFramebuffer) == GL.FRAMEBUFFER_COMPLETE else { error(GL.INVALID_FRAMEBUFFER_OPERATION); return false }
        return true
    }

    /// Everything a recorded draw sets on the encoder, captured on the page thread.
    final class DrawState {
        let compiled: WebGLCompiledProgram
        let key: WebGLPipelineKey
        let outputs: Set<Int>
        let integerColors: [Bool]
        var viewport = MTLViewport()
        var scissor = MTLScissorRect()
        var cull: MTLCullMode = .none
        var winding: MTLWinding = .clockwise
        var depthBias: (Float, Float) = (0, 0)
        var depthStencil: MTLDepthStencilState?
        var depthClip: MTLDepthClipMode = .clip
        var stencilRef: (UInt32, UInt32) = (0, 0)
        var blendColor: [Float] = [0, 0, 0, 0]
        var bindings: [(index: Int, buffer: MTLBuffer, offset: Int)] = []
        var constants: [SIMD4<Float>]?
        var uniformBytes: [UInt8]?
        var uniformBuffer: (MTLBuffer, Int)?
        var blocks: [(vertex: Int?, fragment: Int?, buffer: MTLBuffer, offset: Int)] = []
        var textures: [(vertex: Int?, fragment: Int?, texture: MTLTexture?, sampler: MTLSamplerState?)] = []

        init(compiled: WebGLCompiledProgram, key: WebGLPipelineKey, outputs: Set<Int>, integerColors: [Bool]) {
            self.compiled = compiled; self.key = key; self.outputs = outputs; self.integerColors = integerColors
        }

        /// On the WebGL thread: the pipeline (after the compile) and every binding. false = skip the draw.
        func apply(_ e: MTLRenderCommandEncoder, device: MTLDevice) -> Bool {
            guard let pipe = WebGLContext.pipeline(compiled, key: key, outputs: outputs, integerColors: integerColors, device: device) else { return false }
            e.setRenderPipelineState(pipe)
            e.setViewport(viewport)
            e.setScissorRect(scissor)
            e.setCullMode(cull)
            e.setFrontFacing(winding)
            e.setDepthBias(depthBias.0, slopeScale: depthBias.1, clamp: 0)
            e.setDepthStencilState(depthStencil)
            e.setDepthClipMode(depthClip)
            e.setStencilReferenceValues(front: stencilRef.0, back: stencilRef.1)
            e.setBlendColor(red: blendColor[0], green: blendColor[1], blue: blendColor[2], alpha: blendColor[3])
            for b in bindings { e.setVertexBuffer(b.buffer, offset: b.offset, index: b.index) }
            constants?.withUnsafeBytes { e.setVertexBytes($0.baseAddress!, length: $0.count, index: WebGLMetalSlots.constantAttributes) }
            if let u = uniformBytes, !u.isEmpty {
                u.withUnsafeBytes { raw in
                    e.setVertexBytes(raw.baseAddress!, length: raw.count, index: WebGLMetalSlots.uniforms)
                    e.setFragmentBytes(raw.baseAddress!, length: raw.count, index: WebGLMetalSlots.uniforms)
                }
            } else if let (buf, off) = uniformBuffer {
                e.setVertexBuffer(buf, offset: off, index: WebGLMetalSlots.uniforms)
                e.setFragmentBuffer(buf, offset: off, index: WebGLMetalSlots.uniforms)
            }
            for b in blocks {
                if let s = b.vertex { e.setVertexBuffer(b.buffer, offset: b.offset, index: WebGLMetalSlots.firstBlock + s) }
                if let s = b.fragment { e.setFragmentBuffer(b.buffer, offset: b.offset, index: WebGLMetalSlots.firstBlock + s) }
            }
            for t in textures {
                if let vs = t.vertex { e.setVertexTexture(t.texture, index: vs); e.setVertexSamplerState(t.sampler, index: vs) }
                if let fs = t.fragment { e.setFragmentTexture(t.texture, index: fs); e.setFragmentSamplerState(t.sampler, index: fs) }
            }
            return true
        }
    }

    /// Validates a draw and captures its state; nil = the draw is skipped (errors already set).
    func prepareDraw(maxVertex: Int, instances: Int) -> DrawState? {
        guard validateDraw(), let p = program, let lp = p.linkedProgram else { return nil }
        guard !rasterizerDiscard else { return nil }
        guard let rt = drawTarget() else { error(GL.INVALID_FRAMEBUFFER_OPERATION); return nil }
        // Vertex layout + range checks.
        var layout: [WebGLVertexLayoutEntry] = []
        var bindings: [(index: Int, buffer: MTLBuffer, offset: Int)] = []
        var constants = [SIMD4<Float>](repeating: .zero, count: maxVertexAttribs)
        var usesConstants = false
        for a in lp.attributes where a.active {
            let cols = a.type.matrixDims?.cols ?? 1
            for k in 0..<cols {
                let loc = a.location + k
                let at = vao.attribs[loc]
                let shaderInt = a.type.scalar == .int || a.type.scalar == .uint
                if at.enabled {
                    guard let b = at.buffer, let mb = b.buffer else { error(GL.INVALID_OPERATION); return nil }
                    if at.integer != shaderInt && webgl2 { error(GL.INVALID_OPERATION); return nil }
                    let stride = at.effectiveStride
                    let attribBytes = at.size * WebGLVertexAttrib.typeSize(at.type, size: at.size) * (at.type == GL.INT_2_10_10_10_REV || at.type == GL.UNSIGNED_INT_2_10_10_10_REV ? 1 : 1)
                    let needVertices = at.divisor == 0 ? maxVertex + 1 : (instances + at.divisor - 1) / at.divisor
                    if needVertices > 0 {
                        let lastByte = at.offset + (needVertices - 1) * stride + attribBytes
                        if lastByte > b.size { error(GL.INVALID_OPERATION); return nil }
                    }
                    guard let fmt = Self.vertexFormat(at) else { error(GL.INVALID_OPERATION); return nil }
                    var bufferOffset = at.offset
                    var attrOffset = 0
                    var useStride = stride
                    var useBuffer = mb
                    if bufferOffset % 4 != 0 || stride % 4 != 0 {
                        // Metal wants 4-byte aligned vertex fetches: repack this attribute tightly.
                        let ts = MSLLayout.roundUp(attribBytes, 4)
                        let n = max(needVertices, 1)
                        guard let nb = device.makeBuffer(length: n * ts, options: .storageModeShared) else { return nil }
                        for v in 0..<n {
                            let s = at.offset + v * stride
                            if s + attribBytes <= b.size { memcpy(nb.contents() + v * ts, mb.contents() + s, attribBytes) }
                        }
                        useBuffer = nb; bufferOffset = 0; useStride = ts
                    }
                    if useStride == 0 { useStride = MSLLayout.roundUp(attribBytes, 4) }
                    _ = attrOffset
                    attrOffset = 0
                    let idx = WebGLMetalSlots.firstAttribute + loc
                    layout.append(WebGLVertexLayoutEntry(location: loc, format: fmt.rawValue, offset: 0, stride: useStride,
                                                         stepFunction: at.divisor == 0 ? MTLVertexStepFunction.perVertex.rawValue : MTLVertexStepFunction.perInstance.rawValue,
                                                         stepRate: max(at.divisor, 1), bufferIndex: idx))
                    bindings.append((idx, useBuffer, bufferOffset))
                    b.lastUse = commandSerial
                } else {
                    // Current vertex attribute value (a constant step function).
                    var v = currentAttrib[loc]
                    if shaderInt && currentAttribKind[loc] == .float { v = WebGLBits.float4([v.x, v.y, v.z, v.w].map { UInt32(bitPattern: Int32($0)) }) }
                    constants[loc] = v
                    usesConstants = true
                    let fmt: MTLVertexFormat = a.type.scalar == .int ? .int4 : a.type.scalar == .uint ? .uint4 : .float4
                    layout.append(WebGLVertexLayoutEntry(location: loc, format: fmt.rawValue, offset: loc * 16, stride: 16,
                                                         stepFunction: MTLVertexStepFunction.constant.rawValue, stepRate: 0,
                                                         bufferIndex: WebGLMetalSlots.constantAttributes))
                }
            }
        }
        // Pipeline (built on the WebGL thread once the program's compile is done).
        let colorFormats = rt.colors.map { $0?.texture.pixelFormat ?? .invalid }
        let key = WebGLPipelineKey(colorFormats: colorFormats, depthFormat: rt.depth?.pixelFormat ?? .invalid,
                                   stencilFormat: rt.stencil?.pixelFormat ?? .invalid, sampleCount: rt.samples, blend: blend,
                                   blendRGB: (blendSrcRGB, blendDstRGB, blendEqRGB), blendAlpha: (blendSrcAlpha, blendDstAlpha, blendEqAlpha),
                                   writeMask: UInt8(colorWriteMask().rawValue), alphaToCoverage: sampleAlphaToCoverage && rt.samples > 1,
                                   vertexLayout: layout, rasterDiscard: false)
        guard let compiled = p.compiled else { error(GL.INVALID_OPERATION); return nil }
        let st = DrawState(compiled: compiled, key: key, outputs: Set(lp.outputs.map { $0.location }),
                           integerColors: rt.colors.map { $0?.format.isInteger ?? false })
        // Fixed-function state.
        st.viewport = MTLViewport(originX: Double(viewport.0), originY: Double(viewport.1), width: Double(viewport.2), height: Double(viewport.3),
                                  znear: Double(depthRange.0), zfar: Double(depthRange.1))
        st.scissor = scissorRect(rt)
        st.cull = cullFace ? (cullFaceMode == GL.FRONT ? .front : cullFaceMode == GL.BACK ? .back : .none) : .none
        // The y flip mirrors the winding.
        st.winding = frontFace == GL.CCW ? .clockwise : .counterClockwise
        if polygonOffsetFill { st.depthBias = (polygonOffsetUnits * (rt.depth?.pixelFormat == .depth16Unorm ? 1 : 2), polygonOffsetFactor) }
        st.depthStencil = depthStencilState(hasDepth: rt.depth != nil, hasStencil: rt.stencil != nil)
        st.depthClip = depthClamp ? .clamp : .clip
        st.stencilRef = (UInt32(stencilFront.ref & 0xFF), UInt32(stencilBack.ref & 0xFF))
        st.blendColor = blendColor
        st.bindings = bindings
        if usesConstants { st.constants = constants }
        // Uniforms (a copy: later uniform* calls must not reach this draw).
        if p.uniformData.count <= 4096 {
            st.uniformBytes = p.uniformData
        } else {
            st.uniformBuffer = p.uniformData.withUnsafeBytes { uniformRing.push($0) }
        }
        // Uniform blocks.
        for (bi, blk) in lp.blocks.enumerated() {
            let binding = bi < p.blockBindings.count ? p.blockBindings[bi] : 0
            guard binding < uniformBindings.count, let ub = uniformBindings[binding].buffer, let mb = ub.buffer else {
                error(GL.INVALID_OPERATION); return nil
            }
            let off = uniformBindings[binding].offset
            let avail = (uniformBindings[binding].size > 0 ? uniformBindings[binding].size : ub.size - off)
            if avail < blk.size { error(GL.INVALID_OPERATION); return nil }
            ub.lastUse = commandSerial
            st.blocks.append((blk.vertexSlot, blk.fragmentSlot, mb, off))
        }
        // Textures.
        for (si, s) in lp.samplers.enumerated() {
            let unit = p.samplerUnits[si]
            guard unit < units.count else { continue }
            let u = units[unit]
            let t: WebGLTextureObject?
            switch s.kind.dim {
            case .d2: t = u.tex2D
            case .cube: t = u.cube
            case .d3: t = u.tex3D
            case .array2D: t = u.tex2DArray
            }
            let params = u.sampler?.params ?? t?.params ?? WebGLSamplerParams()
            var tex = completeTexture(t, params: params, kind: s.kind)
            // A texture that is also a render target of this pass would be a feedback loop (WebGL: INVALID_OPERATION).
            if let tx = tex, rt.colors.contains(where: { $0?.texture === tx }) || rt.depth === tx {
                error(GL.INVALID_OPERATION); return nil
            }
            if tex == nil { tex = WebGLStandIns.shared.texture(for: s.kind, device: device) }
            let smp = samplerState(params, usesMips: params.usesMips && (tex?.mipmapLevelCount ?? 1) > 1, shadow: s.kind.isShadow)
            st.textures.append((s.vertexSlot, s.fragmentSlot, tex, smp))
        }
        guard beginPass(for: rt) else { return nil }
        return st
    }

    static func vertexFormat(_ a: WebGLVertexAttrib) -> MTLVertexFormat? {
        let n = a.size
        func pick(_ f: [MTLVertexFormat]) -> MTLVertexFormat { f[n - 1] }
        switch (a.type, a.normalized, a.integer) {
        case (GL.FLOAT, _, _): return pick([.float, .float2, .float3, .float4])
        case (GL.HALF_FLOAT, _, _), (GL.HALF_FLOAT_OES, _, _): return pick([.half, .half2, .half3, .half4])
        case (GL.BYTE, true, false): return pick([.charNormalized, .char2Normalized, .char3Normalized, .char4Normalized])
        case (GL.UNSIGNED_BYTE, true, false): return pick([.ucharNormalized, .uchar2Normalized, .uchar3Normalized, .uchar4Normalized])
        case (GL.SHORT, true, false): return pick([.shortNormalized, .short2Normalized, .short3Normalized, .short4Normalized])
        case (GL.UNSIGNED_SHORT, true, false): return pick([.ushortNormalized, .ushort2Normalized, .ushort3Normalized, .ushort4Normalized])
        case (GL.BYTE, _, _): return pick([.char, .char2, .char3, .char4])
        case (GL.UNSIGNED_BYTE, _, _): return pick([.uchar, .uchar2, .uchar3, .uchar4])
        case (GL.SHORT, _, _): return pick([.short, .short2, .short3, .short4])
        case (GL.UNSIGNED_SHORT, _, _): return pick([.ushort, .ushort2, .ushort3, .ushort4])
        case (GL.INT, _, _): return pick([.int, .int2, .int3, .int4])
        case (GL.UNSIGNED_INT, _, _): return pick([.uint, .uint2, .uint3, .uint4])
        case (GL.INT_2_10_10_10_REV, _, _): return .int1010102Normalized
        case (GL.UNSIGNED_INT_2_10_10_10_REV, _, _): return .uint1010102Normalized
        default: return nil
        }
    }

    /// The program's pipeline for `key`, built on first use. On the WebGL thread this is where a draw
    /// waits for the program's Metal compile.
    static func pipeline(_ c: WebGLCompiledProgram, key: WebGLPipelineKey, outputs: Set<Int>, integerColors: [Bool],
                         device: MTLDevice) -> MTLRenderPipelineState? {
        if let s = c.pipelines[key] { return s }
        if c.failedPipelines.contains(key) { return nil }
        c.group.wait()
        guard let vf = c.vertexFunction, let ff = c.fragmentFunction else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vf
        d.fragmentFunction = ff
        let vd = MTLVertexDescriptor()
        for l in key.vertexLayout {
            vd.attributes[l.location].format = MTLVertexFormat(rawValue: l.format) ?? .float4
            vd.attributes[l.location].offset = l.offset
            vd.attributes[l.location].bufferIndex = l.bufferIndex
            vd.layouts[l.bufferIndex].stride = l.stride
            vd.layouts[l.bufferIndex].stepFunction = MTLVertexStepFunction(rawValue: l.stepFunction) ?? .perVertex
            vd.layouts[l.bufferIndex].stepRate = l.stepFunction == MTLVertexStepFunction.constant.rawValue ? 0 : l.stepRate
        }
        d.vertexDescriptor = vd
        for (i, f) in key.colorFormats.enumerated() where f != .invalid {
            let a = d.colorAttachments[i]!
            a.pixelFormat = f
            a.writeMask = outputs.contains(i) ? MTLColorWriteMask(rawValue: UInt(key.writeMask)) : []
            let isInt = i < integerColors.count && integerColors[i]
            if key.blend && !isInt {
                a.isBlendingEnabled = true
                a.sourceRGBBlendFactor = Self.blendFactor(key.blendRGB.src)
                a.destinationRGBBlendFactor = Self.blendFactor(key.blendRGB.dst)
                a.rgbBlendOperation = Self.blendOp(key.blendRGB.eq)
                a.sourceAlphaBlendFactor = Self.blendFactor(key.blendAlpha.src)
                a.destinationAlphaBlendFactor = Self.blendFactor(key.blendAlpha.dst)
                a.alphaBlendOperation = Self.blendOp(key.blendAlpha.eq)
            }
        }
        d.depthAttachmentPixelFormat = key.depthFormat
        d.stencilAttachmentPixelFormat = key.stencilFormat
        d.rasterSampleCount = key.sampleCount
        d.isAlphaToCoverageEnabled = key.alphaToCoverage
        do {
            let s = try device.makeRenderPipelineState(descriptor: d)
            c.pipelines[key] = s
            return s
        } catch {
            c.failedPipelines.insert(key)
            if WebGLDebug.enabled { WebGLDebug.log("pipeline failed: \(error)") }
            return nil
        }
    }

    static func blendFactor(_ f: Int) -> MTLBlendFactor {
        switch f {
        case GL.ZERO: return .zero
        case GL.ONE: return .one
        case GL.SRC_COLOR: return .sourceColor
        case GL.ONE_MINUS_SRC_COLOR: return .oneMinusSourceColor
        case GL.SRC_ALPHA: return .sourceAlpha
        case GL.ONE_MINUS_SRC_ALPHA: return .oneMinusSourceAlpha
        case GL.DST_ALPHA: return .destinationAlpha
        case GL.ONE_MINUS_DST_ALPHA: return .oneMinusDestinationAlpha
        case GL.DST_COLOR: return .destinationColor
        case GL.ONE_MINUS_DST_COLOR: return .oneMinusDestinationColor
        case GL.SRC_ALPHA_SATURATE: return .sourceAlphaSaturated
        case GL.CONSTANT_COLOR: return .blendColor
        case GL.ONE_MINUS_CONSTANT_COLOR: return .oneMinusBlendColor
        case GL.CONSTANT_ALPHA: return .blendAlpha
        case GL.ONE_MINUS_CONSTANT_ALPHA: return .oneMinusBlendAlpha
        default: return .one
        }
    }

    static func blendOp(_ e: Int) -> MTLBlendOperation {
        switch e {
        case GL.FUNC_SUBTRACT: return .subtract
        case GL.FUNC_REVERSE_SUBTRACT: return .reverseSubtract
        case GL.MIN: return .min
        case GL.MAX: return .max
        default: return .add
        }
    }

    static func compare(_ f: Int) -> MTLCompareFunction {
        switch f {
        case GL.NEVER: return .never
        case GL.LESS: return .less
        case GL.EQUAL: return .equal
        case GL.LEQUAL: return .lessEqual
        case GL.GREATER: return .greater
        case GL.NOTEQUAL: return .notEqual
        case GL.GEQUAL: return .greaterEqual
        default: return .always
        }
    }

    static func stencilOp(_ o: Int) -> MTLStencilOperation {
        switch o {
        case GL.ZERO: return .zero
        case GL.REPLACE: return .replace
        case GL.INCR: return .incrementClamp
        case GL.DECR: return .decrementClamp
        case GL.INVERT: return .invert
        case GL.INCR_WRAP: return .incrementWrap
        case GL.DECR_WRAP: return .decrementWrap
        default: return .keep
        }
    }

    func depthStencilState(hasDepth: Bool, hasStencil: Bool) -> MTLDepthStencilState? {
        let dt = depthTest && hasDepth, st = stencilTest && hasStencil
        var key = [dt ? depthFunc : 0, dt && depthMask ? 1 : 0, st ? 1 : 0]
        if st {
            for f in [stencilFront, stencilBack] { key += [f.function, f.valueMask & 0xFF, f.writeMask & 0xFF, f.fail, f.zfail, f.zpass] }
        }
        if key == lastDepthStencilKey, let s = lastDepthStencilState { return s }
        if let s = depthStencilStates[key] { lastDepthStencilKey = key; lastDepthStencilState = s; return s }
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = dt ? Self.compare(depthFunc) : .always
        d.isDepthWriteEnabled = dt && depthMask
        if st {
            func face(_ f: StencilFace) -> MTLStencilDescriptor {
                let s = MTLStencilDescriptor()
                s.stencilCompareFunction = Self.compare(f.function)
                s.readMask = UInt32(f.valueMask & 0xFF)
                s.writeMask = UInt32(f.writeMask & 0xFF)
                s.stencilFailureOperation = Self.stencilOp(f.fail)
                s.depthFailureOperation = Self.stencilOp(f.zfail)
                s.depthStencilPassOperation = Self.stencilOp(f.zpass)
                return s
            }
            // GL's front face is Metal's front face (setFrontFacing already mirrors the winding).
            d.frontFaceStencil = face(stencilFront)
            d.backFaceStencil = face(stencilBack)
        }
        let s = device.makeDepthStencilState(descriptor: d)
        depthStencilStates[key] = s
        lastDepthStencilKey = key; lastDepthStencilState = s
        return s
    }

    func samplerState(_ p: WebGLSamplerParams, usesMips: Bool, shadow: Bool) -> MTLSamplerState? {
        var key = p
        if !usesMips { key.minFilter = p.minFilter == GL.NEAREST || p.minFilter == GL.NEAREST_MIPMAP_NEAREST || p.minFilter == GL.NEAREST_MIPMAP_LINEAR ? GL.NEAREST : GL.LINEAR }
        if !shadow { key.compareMode = GL.NONE }
        if let s = samplerStates[key] { return s }
        let d = MTLSamplerDescriptor()
        func addr(_ w: Int) -> MTLSamplerAddressMode { w == GL.CLAMP_TO_EDGE ? .clampToEdge : w == GL.MIRRORED_REPEAT ? .mirrorRepeat : .repeat }
        d.sAddressMode = addr(key.wrapS)
        d.tAddressMode = addr(key.wrapT)
        d.rAddressMode = addr(key.wrapR)
        d.magFilter = key.magFilter == GL.NEAREST ? .nearest : .linear
        switch key.minFilter {
        case GL.NEAREST: d.minFilter = .nearest; d.mipFilter = .notMipmapped
        case GL.LINEAR: d.minFilter = .linear; d.mipFilter = .notMipmapped
        case GL.NEAREST_MIPMAP_NEAREST: d.minFilter = .nearest; d.mipFilter = .nearest
        case GL.LINEAR_MIPMAP_NEAREST: d.minFilter = .linear; d.mipFilter = .nearest
        case GL.NEAREST_MIPMAP_LINEAR: d.minFilter = .nearest; d.mipFilter = .linear
        default: d.minFilter = .linear; d.mipFilter = .linear
        }
        d.lodMinClamp = max(0, key.minLod)
        d.lodMaxClamp = max(d.lodMinClamp, min(key.maxLod, 1000))
        d.maxAnisotropy = max(1, min(16, Int(key.maxAnisotropy)))
        if key.compareMode == GL.COMPARE_REF_TO_TEXTURE { d.compareFunction = Self.compare(key.compareFunc) }
        let s = device.makeSamplerState(descriptor: d)
        samplerStates[key] = s
        return s
    }

    // MARK: readPixels

    /// Reads a rectangle of the read framebuffer. `format`/`type` as GL; returns tightly packed rows
    /// honouring PACK_ALIGNMENT etc. (written into `out`, bottom row first like GL).
    func readPixels(x: Int, y: Int, width: Int, height: Int, format: Int, type: Int, out: UnsafeMutableRawBufferPointer) {
        guard width >= 0, height >= 0 else { return error(GL.INVALID_VALUE) }
        guard framebufferStatus(readFramebuffer) == GL.FRAMEBUFFER_COMPLETE else { return error(GL.INVALID_FRAMEBUFFER_OPERATION) }
        // Source texture.
        var src: MTLTexture?
        var srcFormat = Self.rgba8Format
        var level = 0, slice = 0
        var fbW = 0, fbH = 0
        if let f = readFramebuffer {
            guard f.readBuffer != GL.NONE else { return error(GL.INVALID_OPERATION) }
            let a = f.colors[f.readBuffer - GL.COLOR_ATTACHMENT0]
            guard let t = a.metalTexture, let fmt = a.format else { return error(GL.INVALID_OPERATION) }
            if a.samples > 0 { return error(GL.INVALID_OPERATION) }
            src = t; srcFormat = fmt; level = a.level
            slice = a.texture?.target == GL.TEXTURE_CUBE_MAP ? a.face : a.layer
            (fbW, fbH) = a.size
            applyPendingClear(target(of: f, draw: true)?.key ?? "")
        } else {
            syncCanvasSize()
            applyPendingClear(Self.defaultTargetKey)
            src = dbResolve ?? dbColor
            fbW = dbWidth; fbH = dbHeight
        }
        // Allowed format/type pairs: RGBA/UNSIGNED_BYTE always; the implementation pair.
        let (implFormat, implType) = implementationReadFormat(srcFormat)
        let ok = (format == GL.RGBA && type == GL.UNSIGNED_BYTE && !srcFormat.isInteger && !srcFormat.isFloat)
            || (format == GL.RGBA && type == GL.FLOAT && srcFormat.isFloat)
            || (format == GL.RGBA_INTEGER && type == GL.INT && srcFormat.isInteger && srcFormat.isSigned)
            || (format == GL.RGBA_INTEGER && type == GL.UNSIGNED_INT && srcFormat.isInteger && !srcFormat.isSigned)
            || (format == implFormat && type == implType)
        guard ok else { return error(WebGLFormats.sourcePixelSize(format: format, type: type) == nil ? GL.INVALID_ENUM : GL.INVALID_OPERATION) }
        guard let bpp = WebGLFormats.sourcePixelSize(format: format, type: type) else { return error(GL.INVALID_ENUM) }
        let rowLength = packRowLength > 0 ? packRowLength : width
        let rowStride = MSLLayout.roundUp(rowLength * bpp, packAlignment)
        let skip = packSkipRows * rowStride + packSkipPixels * bpp
        let needed = height > 0 ? skip + (height - 1) * rowStride + width * bpp : 0
        guard out.count >= needed else { return error(GL.INVALID_OPERATION) }
        guard width > 0, height > 0, let src else { return }
        flushCommands(wait: true)
        // Intersect with the framebuffer; outside pixels are left untouched (WebGL: 0 already in the buffer).
        let x0 = max(x, 0), y0 = max(y, 0), x1 = min(x + width, fbW), y1 = min(y + height, fbH)
        guard x1 > x0, y1 > y0 else { return }
        let rw = x1 - x0, rh = y1 - y0
        let mb = srcFormat.metalBytes
        guard mb > 0 else { return }
        var raw = [UInt8](repeating: 0, count: rw * rh * mb)
        if src.storageMode == .private {
            // Copy into a shared buffer first.
            guard let buf = device.makeBuffer(length: max(raw.count, 4), options: .storageModeShared),
                  let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return }
            blit.copy(from: src, sourceSlice: slice, sourceLevel: level, sourceOrigin: MTLOriginMake(x0, y0, 0),
                      sourceSize: MTLSizeMake(rw, rh, 1), to: buf, destinationOffset: 0, destinationBytesPerRow: rw * mb,
                      destinationBytesPerImage: rw * rh * mb)
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            memcpy(&raw, buf.contents(), raw.count)
        } else {
            raw.withUnsafeMutableBytes { r in
                src.getBytes(r.baseAddress!, bytesPerRow: rw * mb, bytesPerImage: rw * rh * mb,
                             from: MTLRegionMake2D(x0, y0, rw, rh), mipmapLevel: level, slice: slice)
            }
        }
        // Convert each pixel.
        let base = out.baseAddress!
        for r in 0..<rh {
            for c in 0..<rw {
                let dst = base + skip + (r + y0 - y) * rowStride + (c + x0 - x) * bpp
                let s = (r * rw + c) * mb
                writePixel(raw, s, srcFormat, dst, format: format, type: type)
            }
        }
    }

    func implementationReadFormat(_ f: WebGLFormat) -> (Int, Int) {
        if f.isInteger { return (GL.RGBA_INTEGER, f.isSigned ? GL.INT : GL.UNSIGNED_INT) }
        if f.isFloat { return (GL.RGBA, GL.FLOAT) }
        return (GL.RGBA, GL.UNSIGNED_BYTE)
    }

    private func writePixel(_ raw: [UInt8], _ s: Int, _ f: WebGLFormat, _ dst: UnsafeMutableRawPointer, format: Int, type: Int) {
        // Decode to 4 floats / ints.
        var v = [Double](repeating: 0, count: 4)
        v[3] = 1
        switch f.pixelFormat {
        case .rgba8Unorm, .rgba8Unorm_srgb:
            for k in 0..<4 { v[k] = Double(raw[s + k]) / 255 }
            if f.channels == 3 { v[3] = 1 }
        case .r8Unorm: v[0] = Double(raw[s]) / 255
        case .rg8Unorm: v[0] = Double(raw[s]) / 255; v[1] = Double(raw[s + 1]) / 255
        case .rgba16Float, .rg16Float, .r16Float:
            let n = f.pixelFormat == .rgba16Float ? 4 : f.pixelFormat == .rg16Float ? 2 : 1
            for k in 0..<n { v[k] = Double(Float(Float16(bitPattern: UInt16(raw[s + k * 2]) | UInt16(raw[s + k * 2 + 1]) << 8))) }
        case .rgba32Float, .rg32Float, .r32Float:
            let n = f.pixelFormat == .rgba32Float ? 4 : f.pixelFormat == .rg32Float ? 2 : 1
            raw.withUnsafeBytes { b in for k in 0..<n { v[k] = Double(b.load(fromByteOffset: s + k * 4, as: Float.self)) } }
        case .rg11b10Float:
            let packed = raw.withUnsafeBytes { $0.load(fromByteOffset: s, as: UInt32.self) }
            // The packed channels use the same exponent and bias as Float16, with fewer fraction bits.
            v[0] = Double(Float16(bitPattern: UInt16(packed & 0x7FF) << 4))
            v[1] = Double(Float16(bitPattern: UInt16((packed >> 11) & 0x7FF) << 4))
            v[2] = Double(Float16(bitPattern: UInt16(packed >> 22) << 5))
        case .rgb10a2Unorm:
            let p = raw.withUnsafeBytes { $0.load(fromByteOffset: s, as: UInt32.self) }
            v = [Double(p & 1023) / 1023, Double((p >> 10) & 1023) / 1023, Double((p >> 20) & 1023) / 1023, Double(p >> 30) / 3]
        case .rgba8Uint, .rgba8Sint, .rgba16Uint, .rgba16Sint, .rgba32Uint, .rgba32Sint, .r8Uint, .r8Sint, .r16Uint, .r16Sint,
             .r32Uint, .r32Sint, .rg8Uint, .rg8Sint, .rg16Uint, .rg16Sint, .rg32Uint, .rg32Sint:
            let cs = f.metalBytes / max(f.channels == 3 ? 4 : f.channels, 1)
            let n = f.channels == 3 ? 4 : f.channels
            raw.withUnsafeBytes { b in
                for k in 0..<min(n, 4) {
                    let o = s + k * cs
                    switch (cs, f.isSigned) {
                    case (1, true): v[k] = Double(b.load(fromByteOffset: o, as: Int8.self))
                    case (1, false): v[k] = Double(b.load(fromByteOffset: o, as: UInt8.self))
                    case (2, true): v[k] = Double(b.load(fromByteOffset: o, as: Int16.self))
                    case (2, false): v[k] = Double(b.load(fromByteOffset: o, as: UInt16.self))
                    case (_, true): v[k] = Double(b.load(fromByteOffset: o, as: Int32.self))
                    default: v[k] = Double(b.load(fromByteOffset: o, as: UInt32.self))
                    }
                }
            }
        default:
            for k in 0..<min(4, f.metalBytes) { v[k] = Double(raw[s + k]) / 255 }
        }
        let n = WebGLFormats.components(format) ?? 4
        switch type {
        case GL.UNSIGNED_BYTE: for k in 0..<n { dst.storeBytes(of: UInt8(max(0, min(255, (v[k] * 255).rounded()))), toByteOffset: k, as: UInt8.self) }
        case GL.FLOAT: for k in 0..<n { dst.storeBytes(of: Float(v[k]), toByteOffset: k * 4, as: Float.self) }
        case GL.INT: for k in 0..<n { dst.storeBytes(of: Int32(clamping: Int64(v[k])), toByteOffset: k * 4, as: Int32.self) }
        case GL.UNSIGNED_INT: for k in 0..<n { dst.storeBytes(of: UInt32(clamping: Int64(v[k])), toByteOffset: k * 4, as: UInt32.self) }
        case GL.HALF_FLOAT, GL.HALF_FLOAT_OES: for k in 0..<n { dst.storeBytes(of: Float16(Float(v[k])).bitPattern, toByteOffset: k * 2, as: UInt16.self) }
        default: break
        }
    }

    // MARK: Present

    /// End of the task that drew: the drawing buffer becomes the canvas image.
    func present() {
        guard !contextLost else { return }
        let hasPending = pendingClears[Self.defaultTargetKey] != nil
        guard dirtySincePresent || hasPending else {
            flushCommands()
            return
        }
        applyPendingClear(Self.defaultTargetKey)
        endEncoder()
        guard let source = dbResolve ?? dbColor else { return }
        let w = dbWidth, h = dbHeight
        guard let presented = WebGLPresentPool.shared.texture(device: device, width: w, height: h) else { return }
        let onPresent = self.onPresent
        let opaque = !attributes.alpha
        let premultiply = !attributes.premultipliedAlpha && attributes.alpha
        let device = self.device
        let id = self.id, createdAt = self.createdAt, presentCount = self.presentCount
        self.presentCount += 1
        recordInBuffer { cb in
            WebGLPresenter.shared.encode(cb, device: device, from: source, to: presented.texture, forceOpaque: opaque, premultiply: premultiply)
            cb.addCompletedHandler { _ in
                let image = presented.makeImage(opaque: opaque)
                onPresent?(image)
            }
            if WebGLDebug.enabled, presentCount == 0 {
                cb.addCompletedHandler { _ in
                    WebGLDebug.log(String(format: "context %d first frame on the GPU +%.0fms after create (thread %@)", id,
                                          (CFAbsoluteTimeGetCurrent() - createdAt) * 1000, WebGLRenderThread.enabled ? "on" : "off"))
                }
            }
        }
        flushCommands()
        dirtySincePresent = false
        if !attributes.preserveDrawingBuffer {
            pendingClears[Self.defaultTargetKey] = PendingClear(color: [0, 0, 0, 0], depth: 1, stencil: 0)
        }
        // Resolve queries / syncs issued so far once the GPU is done with them (WebGL 2 §5.13).
    }

    // MARK: Blit / copy

    func blitFramebuffer(_ s0: (Int, Int, Int, Int), _ d0: (Int, Int, Int, Int), mask: Int, filter: Int) {
        guard filter == GL.NEAREST || filter == GL.LINEAR else { return error(GL.INVALID_ENUM) }
        guard mask & ~(GL.COLOR_BUFFER_BIT | GL.DEPTH_BUFFER_BIT | GL.STENCIL_BUFFER_BIT) == 0 else { return error(GL.INVALID_VALUE) }
        guard framebufferStatus(readFramebuffer) == GL.FRAMEBUFFER_COMPLETE, framebufferStatus(drawFramebuffer) == GL.FRAMEBUFFER_COMPLETE else {
            return error(GL.INVALID_FRAMEBUFFER_OPERATION)
        }
        guard let dt = drawTarget() else { return }
        let src: RenderTarget?
        if let rf = readFramebuffer { src = target(of: rf, draw: false) } else {
            syncCanvasSize()
            src = RenderTarget(key: Self.defaultTargetKey, colors: [self.dbColor.map { (texture: $0, level: 0, slice: 0, plane: 0, resolve: self.dbResolve, format: Self.rgba8Format) }],
                               depth: dbDepthStencil, stencil: attributes.stencil ? dbDepthStencil : nil, width: dbWidth, height: dbHeight,
                               samples: dbSamples, isDefault: true)
        }
        guard let st = src else { return }
        applyPendingClear(st.key)
        applyPendingClear(dt.key)
        endEncoder()
        let sameRect = s0 == d0
        let device = self.device
        let dbResolve = self.dbResolve, dbColor = self.dbColor
        // MSAA source → resolve (same rects).
        if st.samples > 1 {
            guard sameRect, dt.samples <= 1 else { return error(GL.INVALID_OPERATION) }
            recordInBuffer { cb in
                if mask & GL.COLOR_BUFFER_BIT != 0, let sc = st.colors.compactMap({ $0 }).first {
                    for c in dt.colors.compactMap({ $0 }) {
                        if st.isDefault, let res = dbResolve {
                            Self.copy(cb, device: device, from: res, level: 0, slice: 0, rect: s0, to: c.texture, level: c.level, slice: c.slice,
                                      at: (d0.0, d0.1), filter: filter, flipX: false, flipY: false, scale: false)
                            continue
                        }
                        let pd = MTLRenderPassDescriptor()
                        pd.colorAttachments[0].texture = sc.texture
                        pd.colorAttachments[0].loadAction = .load
                        pd.colorAttachments[0].storeAction = .storeAndMultisampleResolve
                        pd.colorAttachments[0].resolveTexture = c.texture
                        pd.colorAttachments[0].resolveLevel = c.level
                        pd.colorAttachments[0].resolveSlice = c.slice
                        cb.makeRenderCommandEncoder(descriptor: pd)?.endEncoding()
                    }
                }
                if mask & GL.DEPTH_BUFFER_BIT != 0, let sd = st.depth, let dd = dt.depth {
                    let pd = MTLRenderPassDescriptor()
                    pd.depthAttachment.texture = sd
                    pd.depthAttachment.loadAction = .load
                    pd.depthAttachment.storeAction = .storeAndMultisampleResolve
                    pd.depthAttachment.resolveTexture = dd
                    pd.depthAttachment.depthResolveFilter = .sample0
                    cb.makeRenderCommandEncoder(descriptor: pd)?.endEncoding()
                }
            }
            if dt.isDefault { dirtySincePresent = true }
            return
        }
        if mask & GL.COLOR_BUFFER_BIT != 0, let sc = st.colors.compactMap({ $0 }).first {
            let from = st.isDefault ? (dbResolve ?? sc.texture) : sc.texture
            recordInBuffer { cb in
                for c in dt.colors.compactMap({ $0 }) {
                    let target = dt.isDefault ? (dbColor ?? c.texture) : c.texture
                    if dt.isDefault && dt.samples > 1 {
                        // Blitting into the MSAA drawing buffer: draw into it.
                        WebGLPresenter.shared.drawCopy(cb, device: device, from: from, srcLevel: sc.level, srcSlice: sc.slice, srcRect: s0,
                                                       to: target, dstLevel: 0, dstSlice: 0, dstRect: d0, filter: filter, samples: dt.samples, resolve: dbResolve)
                    } else {
                        Self.copy(cb, device: device, from: from, level: sc.level, slice: sc.slice, rect: s0, to: target, level: c.level, slice: c.slice,
                                  at: (d0.0, d0.1), filter: filter, flipX: (s0.2 - s0.0) * (d0.2 - d0.0) < 0, flipY: (s0.3 - s0.1) * (d0.3 - d0.1) < 0,
                                  scale: !sameRect, dstRect: d0)
                    }
                }
            }
        }
        if dt.isDefault { dirtySincePresent = true }
    }

    /// Copies a rectangle (x0, y0, x1, y1) between textures: a blit when it is a straight copy of the
    /// same format, else a textured draw.
    private static func copy(_ cb: MTLCommandBuffer, device: MTLDevice, from: MTLTexture, level: Int, slice: Int, rect: (Int, Int, Int, Int),
                      to: MTLTexture, level dl: Int, slice ds: Int, at: (Int, Int), filter: Int, flipX: Bool, flipY: Bool,
                      scale: Bool, dstRect: (Int, Int, Int, Int)? = nil) {
        let sx = min(rect.0, rect.2), sy = min(rect.1, rect.3), sw = abs(rect.2 - rect.0), sh = abs(rect.3 - rect.1)
        if !scale && !flipX && !flipY && from.pixelFormat == to.pixelFormat && from.sampleCount == 1 && to.sampleCount == 1 {
            let cw = min(sw, from.width - sx, to.width - at.0), ch = min(sh, from.height - sy, to.height - at.1)
            guard cw > 0, ch > 0, sx >= 0, sy >= 0, at.0 >= 0, at.1 >= 0 else { return }
            guard let blit = cb.makeBlitCommandEncoder() else { return }
            blit.copy(from: from, sourceSlice: slice, sourceLevel: level, sourceOrigin: MTLOriginMake(sx, sy, 0), sourceSize: MTLSizeMake(cw, ch, 1),
                      to: to, destinationSlice: ds, destinationLevel: dl, destinationOrigin: MTLOriginMake(at.0, at.1, 0))
            blit.endEncoding()
            return
        }
        WebGLPresenter.shared.drawCopy(cb, device: device, from: from, srcLevel: level, srcSlice: slice, srcRect: rect,
                                       to: to, dstLevel: dl, dstSlice: ds, dstRect: dstRect ?? (at.0, at.1, at.0 + sw, at.1 + sh),
                                       filter: filter, samples: 1, resolve: nil)
    }

    /// copyTexImage2D / copyTexSubImage2D / copyTexSubImage3D from the read framebuffer.
    func copyTexImage(target: Int, level: Int, internalFormat: Int?, dstX: Int, dstY: Int, dstZ: Int, x: Int, y: Int, width: Int, height: Int, dims: Int) {
        guard let (t, face) = imageTarget(target, dims: dims) else { return }
        guard framebufferStatus(readFramebuffer) == GL.FRAMEBUFFER_COMPLETE else { return error(GL.INVALID_FRAMEBUFFER_OPERATION) }
        guard width >= 0, height >= 0, level >= 0 else { return error(GL.INVALID_VALUE) }
        var srcTex: MTLTexture?
        var srcLevel = 0, srcSlice = 0, fbW = 0, fbH = 0
        if let f = readFramebuffer {
            guard let st = self.target(of: f, draw: false), let c = st.colors.compactMap({ $0 }).first else { return error(GL.INVALID_OPERATION) }
            if st.samples > 1 { return error(GL.INVALID_OPERATION) }
            srcTex = c.texture; srcLevel = c.level; srcSlice = c.slice; fbW = st.width; fbH = st.height
            applyPendingClear(st.key)
        } else {
            syncCanvasSize()
            applyPendingClear(Self.defaultTargetKey)
            srcTex = dbResolve ?? dbColor; fbW = dbWidth; fbH = dbHeight
        }
        if let internalFormat {
            if t.immutable { return error(GL.INVALID_OPERATION) }
            let sized: Int
            switch internalFormat {
            case GL.RGBA: sized = GL.RGBA8
            case GL.RGB: sized = GL.RGB8
            case GL.LUMINANCE, GL.ALPHA, GL.LUMINANCE_ALPHA: sized = internalFormat
            default: sized = internalFormat
            }
            guard let fmt = WebGLFormats.info(sized) else { return error(GL.INVALID_ENUM) }
            if level == 0 {
                for f in 0..<t.levels.count { for l in 0..<16 { t.levels[f][l] = nil } }
                guard allocate(t, format: fmt, width: width, height: height, depth: 1) else { return }
            }
            if t.levels.isEmpty { t.levels = Array(repeating: Array(repeating: nil, count: 16), count: t.faces) }
            t.levels[face][level] = (width, height, 1, sized)
        } else {
            guard face < t.levels.count, let def = t.levels[face][level] else { return error(GL.INVALID_OPERATION) }
            guard dstX >= 0, dstY >= 0, dstX + width <= def.w, dstY + height <= def.h else { return error(GL.INVALID_VALUE) }
        }
        guard let dst = t.texture, let src = srcTex, width > 0, height > 0 else { return }
        let x0 = max(x, 0), y0 = max(y, 0), x1 = min(x + width, fbW), y1 = min(y + height, fbH)
        guard x1 > x0, y1 > y0 else { return }
        endEncoder()
        let slice = t.target == GL.TEXTURE_CUBE_MAP ? face : dstZ
        let device = self.device
        recordInBuffer { cb in
            Self.copy(cb, device: device, from: src, level: srcLevel, slice: srcSlice, rect: (x0, y0, x1, y1), to: dst, level: level, slice: slice,
                      at: (dstX + x0 - x, dstY + y0 - y), filter: GL.NEAREST, flipX: false, flipY: false, scale: false)
        }
        t.lastUse = commandSerial
    }
}

// MARK: - Shared Metal helpers

/// Black (0, 0, 0, 1) textures bound for incomplete / missing textures.
nonisolated final class WebGLStandIns: @unchecked Sendable {
    static let shared = WebGLStandIns()
    private let lock = NSLock()
    private var cache: [String: MTLTexture] = [:]

    func texture(for kind: GLSLSamplerKind, device: MTLDevice) -> MTLTexture? {
        let key = "\(kind.dim)|\(kind.resultScalar)|\(kind.isShadow)"
        lock.lock(); defer { lock.unlock() }
        if let t = cache[key] { return t }
        let d = MTLTextureDescriptor()
        d.width = 1; d.height = 1
        d.pixelFormat = kind.isShadow ? .depth32Float : kind.resultScalar == .int ? .rgba8Sint : kind.resultScalar == .uint ? .rgba8Uint : .rgba8Unorm
        switch kind.dim {
        case .d2: d.textureType = .type2D
        case .cube: d.textureType = .typeCube
        case .d3: d.textureType = .type3D
        case .array2D: d.textureType = .type2DArray
        }
        d.usage = .shaderRead
        d.storageMode = kind.isShadow ? .private : .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        if !kind.isShadow {
            let px: [UInt8] = kind.resultScalar == .float ? [0, 0, 0, 255] : [0, 0, 0, 1]
            let slices = kind.dim == .cube ? 6 : 1
            for s in 0..<slices { t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: s, withBytes: px, bytesPerRow: 4, bytesPerImage: 4) }
        }
        cache[key] = t
        return t
    }
}

/// Presented frames: top-row-first premultiplied RGBA8 textures, recycled once their image is gone.
nonisolated final class WebGLPresentPool: @unchecked Sendable {
    static let shared = WebGLPresentPool()
    private let lock = NSLock()
    private var free: [(texture: MTLTexture, at: CFAbsoluteTime)] = []

    final class Frame: @unchecked Sendable {
        let texture: MTLTexture
        init(texture: MTLTexture) { self.texture = texture }

        /// A CGImage whose bytes are read from the texture only when something asks for them
        /// (HydraDOM's Metal backend draws the texture itself: `WebGLFrameRegistry`).
        func makeImage(opaque: Bool) -> CGImage {
            let w = texture.width, h = texture.height
            let box = WebGLFrameBytes(texture: texture)
            var callbacks = CGDataProviderDirectCallbacks(
                version: 0,
                getBytePointer: { info in
                    guard let info else { return nil }
                    let b = Unmanaged<WebGLFrameBytes>.fromOpaque(info).takeUnretainedValue()
                    return UnsafeRawPointer(b.bytes())
                },
                releaseBytePointer: nil,
                getBytesAtPosition: nil,
                releaseInfo: { info in
                    guard let info else { return }
                    let b = Unmanaged<WebGLFrameBytes>.fromOpaque(info).takeRetainedValue()
                    WebGLPresentPool.shared.recycle(b.texture)
                })
            let info = Unmanaged.passRetained(box).toOpaque()
            let provider = CGDataProvider(directInfo: info, size: off_t(w * h * 4), callbacks: &callbacks)!
            let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
            let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
            WebGLFrameRegistry.shared.register(image, texture: texture)
            return image
        }
    }

    func texture(device: MTLDevice, width: Int, height: Int) -> Frame? {
        lock.lock()
        // A frame's image can be released while a display GPU frame still samples its texture:
        // reuse only textures released a few frames ago.
        let now = CFAbsoluteTimeGetCurrent()
        if let i = free.firstIndex(where: { $0.texture.width == width && $0.texture.height == height && now - $0.at > 0.1 }) {
            let t = free.remove(at: i).texture
            lock.unlock()
            return Frame(texture: t)
        }
        lock.unlock()
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        t.label = "rn.webgl.present"
        return Frame(texture: t)
    }

    func recycle(_ t: MTLTexture) {
        lock.lock(); defer { lock.unlock() }
        WebGLFrameRegistry.shared.unregister(t)
        free.append((t, CFAbsoluteTimeGetCurrent()))
        if free.count > 6 { free.removeFirst() }
    }
}

/// The bytes of a presented frame, read back once on demand.
nonisolated final class WebGLFrameBytes: @unchecked Sendable {
    let texture: MTLTexture
    private let lock = NSLock()
    private var data: UnsafeMutableRawPointer?
    init(texture: MTLTexture) { self.texture = texture }
    func bytes() -> UnsafeMutableRawPointer? {
        lock.lock(); defer { lock.unlock() }
        if let data { return data }
        let w = texture.width, h = texture.height
        let p = UnsafeMutableRawPointer.allocate(byteCount: w * h * 4, alignment: 16)
        texture.getBytes(p, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        data = p
        return p
    }
    deinit { data?.deallocate() }
}

/// CGImage (a presented WebGL frame) → its Metal texture, for HydraDOM's Metal backend.
nonisolated final class WebGLFrameRegistry: @unchecked Sendable {
    static let shared = WebGLFrameRegistry()
    private let lock = NSLock()
    private var byImage: [ObjectIdentifier: MTLTexture] = [:]
    private var imageOfTexture: [ObjectIdentifier: ObjectIdentifier] = [:]

    func register(_ image: CGImage, texture: MTLTexture) {
        lock.lock(); defer { lock.unlock() }
        if let old = imageOfTexture[ObjectIdentifier(texture)] { byImage[old] = nil }
        byImage[ObjectIdentifier(image)] = texture
        imageOfTexture[ObjectIdentifier(texture)] = ObjectIdentifier(image)
    }
    func unregister(_ texture: MTLTexture) {
        lock.lock(); defer { lock.unlock() }
        if let i = imageOfTexture.removeValue(forKey: ObjectIdentifier(texture)) { byImage[i] = nil }
    }
    func texture(for image: CGImage) -> MTLTexture? {
        lock.lock(); defer { lock.unlock() }
        return byImage[ObjectIdentifier(image)]
    }
}

/// Fullscreen passes: present (flip + alpha fixups) and textured copies (blitFramebuffer, copyTex*).
nonisolated final class WebGLPresenter: @unchecked Sendable {
    static let shared = WebGLPresenter()
    private let lock = NSLock()
    private var library: MTLLibrary?
    private var pipelines: [String: MTLRenderPipelineState] = [:]
    private var samplers: [Int: MTLSamplerState] = [:]

    static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 p [[position]]; float2 uv; };
    struct CopyParams { float4 src; float4 dst; float2 srcSize; uint level; uint slice; };
    vertex VOut pv(uint vid [[vertex_id]]) {
      float2 q = float2((vid << 1) & 2, vid & 2);
      VOut o; o.p = float4(q * 2.0 - 1.0, 0.0, 1.0); o.uv = float2(q.x, 1.0 - q.y); return o;
    }
    // Present: GL rows are bottom-up; the canvas image is top-first.
    fragment float4 pf(VOut in [[stage_in]], texture2d<float> t [[texture(0)]], constant uint& mode [[buffer(0)]]) {
      uint2 p = uint2(in.p.xy);
      float4 c = t.read(uint2(p.x, t.get_height() - 1 - p.y));
      if (mode & 1) c.a = 1.0;
      if (mode & 2) c.rgb *= c.a;
      return c;
    }
    vertex VOut cvx(uint vid [[vertex_id]], constant CopyParams& cp [[buffer(0)]]) {
      float2 q = float2((vid << 1) & 2, vid & 2) * 0.5;   // 0…1 over the big triangle: (0,0) (2,0) (0,2)
      VOut o;
      float2 d = mix(cp.dst.xy, cp.dst.zw, q * 2.0);
      o.p = float4(d * 2.0 - 1.0, 0.0, 1.0);
      o.p.y = -o.p.y;
      o.uv = mix(cp.src.xy, cp.src.zw, q * 2.0);
      return o;
    }
    fragment float4 cfx(VOut in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant CopyParams& cp [[buffer(0)]]) {
      return t.sample(s, in.uv, level(float(cp.level)));
    }
    fragment float4 cfxa(VOut in [[stage_in]], texture2d_array<float> t [[texture(0)]], sampler s [[sampler(0)]], constant CopyParams& cp [[buffer(0)]]) {
      return t.sample(s, in.uv, cp.slice, level(float(cp.level)));
    }
    """

    private func pipeline(device: MTLDevice, vertex: String, fragment: String, format: MTLPixelFormat, samples: Int) -> MTLRenderPipelineState? {
        let key = "\(vertex)|\(fragment)|\(format.rawValue)|\(samples)"
        if let p = pipelines[key] { return p }
        if library == nil { library = try? device.makeLibrary(source: Self.source, options: nil) }
        guard let lib = library else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: vertex)
        d.fragmentFunction = lib.makeFunction(name: fragment)
        d.colorAttachments[0].pixelFormat = format
        d.rasterSampleCount = samples
        let p = try? device.makeRenderPipelineState(descriptor: d)
        pipelines[key] = p
        return p
    }

    func encode(_ cb: MTLCommandBuffer, device: MTLDevice, from: MTLTexture, to: MTLTexture, forceOpaque: Bool, premultiply: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard let pipe = pipeline(device: device, vertex: "pv", fragment: "pf", format: to.pixelFormat, samples: 1) else { return }
        let pd = MTLRenderPassDescriptor()
        pd.colorAttachments[0].texture = to
        pd.colorAttachments[0].loadAction = .dontCare
        pd.colorAttachments[0].storeAction = .store
        guard let e = cb.makeRenderCommandEncoder(descriptor: pd) else { return }
        e.setRenderPipelineState(pipe)
        e.setFragmentTexture(from, index: 0)
        var mode: UInt32 = (forceOpaque ? 1 : 0) | (premultiply ? 2 : 0)
        e.setFragmentBytes(&mode, length: 4, index: 0)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
    }

    func drawCopy(_ cb: MTLCommandBuffer, device: MTLDevice, from: MTLTexture, srcLevel: Int, srcSlice: Int, srcRect: (Int, Int, Int, Int),
                  to: MTLTexture, dstLevel: Int, dstSlice: Int, dstRect: (Int, Int, Int, Int), filter: Int, samples: Int, resolve: MTLTexture?) {
        lock.lock(); defer { lock.unlock() }
        let array = from.textureType == .type2DArray
        guard from.textureType == .type2D || array else { return }
        guard let pipe = pipeline(device: device, vertex: "cvx", fragment: array ? "cfxa" : "cfx", format: to.pixelFormat, samples: samples) else { return }
        let pd = MTLRenderPassDescriptor()
        pd.colorAttachments[0].texture = to
        pd.colorAttachments[0].level = dstLevel
        pd.colorAttachments[0].slice = dstSlice
        pd.colorAttachments[0].loadAction = .load
        if let resolve { pd.colorAttachments[0].resolveTexture = resolve; pd.colorAttachments[0].storeAction = .storeAndMultisampleResolve }
        else { pd.colorAttachments[0].storeAction = .store }
        guard let e = cb.makeRenderCommandEncoder(descriptor: pd) else { return }
        e.setRenderPipelineState(pipe)
        let dw = Float(max(1, to.width >> dstLevel)), dh = Float(max(1, to.height >> dstLevel))
        let sw = Float(max(1, from.width >> srcLevel)), sh = Float(max(1, from.height >> srcLevel))
        struct CopyParams { var src: SIMD4<Float>; var dst: SIMD4<Float>; var srcSize: SIMD2<Float>; var level: UInt32; var slice: UInt32 }
        // GL rows are stored as is (row 0 = y 0): uv.y = y / height without a flip; the vertex shader
        // negates y like the GL path.
        var cp = CopyParams(src: SIMD4(Float(srcRect.0) / sw, Float(srcRect.1) / sh, Float(srcRect.2) / sw, Float(srcRect.3) / sh),
                            dst: SIMD4(Float(dstRect.0) / dw, Float(dstRect.1) / dh, Float(dstRect.2) / dw, Float(dstRect.3) / dh),
                            srcSize: SIMD2(sw, sh), level: UInt32(srcLevel), slice: UInt32(srcSlice))
        e.setVertexBytes(&cp, length: MemoryLayout<CopyParams>.stride, index: 0)
        e.setFragmentBytes(&cp, length: MemoryLayout<CopyParams>.stride, index: 0)
        e.setFragmentTexture(from, index: 0)
        let smp: MTLSamplerState?
        if let s = samplers[filter] { smp = s } else {
            let d = MTLSamplerDescriptor()
            d.minFilter = filter == GL.LINEAR ? .linear : .nearest
            d.magFilter = d.minFilter
            d.sAddressMode = .clampToEdge; d.tAddressMode = .clampToEdge
            smp = device.makeSamplerState(descriptor: d)
            samplers[filter] = smp
        }
        e.setFragmentSamplerState(smp, index: 0)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
    }
}
