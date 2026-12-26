import Foundation
import CoreGraphics
import Metal
import MetalPerformanceShaders
import QuartzCore
import simd

/// The HydraDOM v2 Metal painter (phase 2, 2026-09-30) — simple's `Renderer` (one
/// pipeline, `draw(_ list:to:clear:time:)`, triple-buffered) grown into a page painter.
///
/// `compile` turns a `HydraDisplayList` into a `HydraGPUScene` (once per generation);
/// `draw` / `snapshot` encode a frame of it: world matrices for this scroll position,
/// clip inverses, offscreen groups (children first), then the culled batches of the
/// root into the drawable. Group opacity, `mix-blend-mode` (backdrop copy + replace
/// pipeline), CSS filters (MPS blur + one colour matrix + drop shadows),
/// `backdrop-filter`, `mask-image` and path / glyph clips are offscreen groups.
/// Phase 3: nonisolated. A painter is used from **one** thread: `shared` (the launch
/// splash) on main; `pages` (page views) on the render queue (`HydraMetalRenderer`),
/// or on main in capture runs. `callbackQueue` is that thread's queue (completions,
/// texture uploads land there).
nonisolated final class HydraMetalPainter: @unchecked Sendable {
    struct Frame {
        var scene: HydraGPUScene
        /// Document scroll (CSS px) and per-scroller offsets (nodeID → CSS px).
        var docOffset: SIMD2<Float> = .zero
        var scrollerOffsets: [String: SIMD2<Float>] = [:]
        var scale: CGFloat
        var time: Float = 0
        /// Extra instances drawn after the scene in viewport space (splash material, …).
        var overlay: [HInstance] = []
    }
    struct Stats {
        var batchesDrawn = 0
        var batchesCulled = 0
        var instancesDrawn = 0
        var groups = 0
        var groupsCached = 0
        var passes = 0
        var cpuMs = 0.0
        var waitMs = 0.0       // in-flight semaphore + nextDrawable
        var encodeMs = 0.0
        var scheduleMs = 0.0   // waitUntilScheduled (presentsWithTransaction)
        var prepMs = 0.0       // worlds, clip inverses, per-frame buffers
        var groupsMs = 0.0     // offscreen group passes (incl. cache lookups)
        var rootMs = 0.0       // the root pass
        var backdropMs = 0.0   // backdrop copies + blurs (inside groups/root)
        var encoders = 0
    }

    static let shared: HydraMetalPainter? = HydraMetalPainter()
    /// The page views' painter (its own atlas / texture cache / group cache), so the
    /// splash on main and a page on the render queue never share state.
    static let pages: HydraMetalPainter? = HydraMetalPainter()
    /// Where GPU completions and texture-upload landings are delivered.
    var callbackQueue: DispatchQueue = .main {
        didSet { textures.callbackQueue = callbackQueue }
    }

    let device: MTLDevice
    let queue: MTLCommandQueue
    private let blendPipeline: MTLRenderPipelineState
    private let replacePipeline: MTLRenderPipelineState
    /// Destination-out: `<video>` holes (`TexRef.punch`).
    private let punchPipeline: MTLRenderPipelineState
    private let linear: MTLSamplerState
    private let nearest: MTLSamplerState
    private let wrap: MTLSamplerState
    let atlas: HydraGlyphAtlas
    let textures: HydraTextureCache
    private let dummyGray: MTLTexture
    private let dummyColor: MTLTexture
    private let inflight = DispatchSemaphore(value: 3)
    private let pool = HydraTexturePool()
    private var blurKernels: [Int: MPSImageGaussianBlur] = [:]
    /// Offscreen group textures kept across frames (scrolling): reused, shifted, while every
    /// space the group draws in moved by the same whole-pixel translation.
    /// Phase 3: keyed by the group's content hash (`HydraGPUScene.Group.contentHash`),
    /// so a texture survives a new scene (a commit elsewhere, an image landing) when
    /// the group's commands did not change; only groups whose every texture was
    /// resident are kept (no `loads` in the key any more).
    private struct GroupCacheEntry {
        var rect: CGRect
        var tex: MTLTexture
        var mask: MTLTexture?
        /// World matrices of the group's spaces (`spaces(of:)`, ascending) when drawn.
        var worlds: [simd_float4x4]
        var bytes: Int
        var lastUsed: Int
    }
    private var groupCache: [Int: GroupCacheEntry] = [:]
    private var groupCacheKey: (w: Int, h: Int, scale: CGFloat, epoch: Int)?
    private var groupCacheBytes = 0
    private var groupSpaces: [Int: [Int]] = [:]
    private var groupSpacesScene: ObjectIdentifier?
    private var frameTick = 0
    /// Set by `encodeItems` when a batch's texture was not resident (the pass is incomplete).
    private var encodeMissedTexture = false
    /// Page report: frames whose per-frame buffers could not be made (drawn blank), and whether the
    /// last frame lacked a texture it draws.
    private(set) var encodeFailures = 0
    private(set) var lastFrameMissedTexture = false
    static let groupCacheBudget = 64 << 20
    static let groupCacheEnabled = ProcessInfo.processInfo.environment["HYDRA_METAL_GROUP_CACHE"] != "0"
    /// Simple's niceties (gloss/glass/lighting) — off by default: pages must look like pages.
    var effects = UserDefaults.standard.bool(forKey: "hydra.effects")
    private(set) var lastStats = Stats()
    /// GPU time of the last completed frame (ms), from the command buffer's timestamps.
    private(set) var lastGPUMs = 0.0
    private(set) var framesCompleted = 0
    private(set) var gpuMsTotal = 0.0
    private(set) var cpuMsTotal = 0.0

    /// The shader library (`HydraMetalShaders.metal`). The browser compiles the `.metal` into its app's
    /// default.metallib; the HydraDOM package carries it as a SwiftPM resource (`.process`), compiled by the
    /// package build into the module bundle's default.metallib (2026-12-24). A host that also compiled the
    /// shaders into its own default library is the fallback. Prints `[HydraMetal] shader library …` once.
    static func shaderLibrary(_ device: MTLDevice) -> MTLLibrary? {
        var lib: MTLLibrary?
        var source = "none"
        if let l = try? device.makeDefaultLibrary(bundle: Bundle.module), l.functionNames.contains("hydra2_vertex") {
            lib = l; source = "package bundle"
        }
        if lib == nil, let l = device.makeDefaultLibrary(), l.functionNames.contains("hydra2_vertex") {
            lib = l; source = "app default"
        }
        HydraConsole.banner(false, "[HydraMetal] shader library: \(source) (\(device.name))")
        return lib
    }

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let lib = Self.shaderLibrary(device),
              let vf = lib.makeFunction(name: "hydra2_vertex"), let ff = lib.makeFunction(name: "hydra2_fragment")
        else { return nil }
        self.device = device
        self.queue = queue
        queue.label = "hydra.paint"
        func pipe(blend: Bool) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.label = blend ? "hydra.blend" : "hydra.replace"
            d.vertexFunction = vf
            d.fragmentFunction = ff
            let ca = d.colorAttachments[0]!
            ca.pixelFormat = .bgra8Unorm
            ca.isBlendingEnabled = blend
            ca.sourceRGBBlendFactor = .one
            ca.sourceAlphaBlendFactor = .one
            ca.destinationRGBBlendFactor = .oneMinusSourceAlpha
            ca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        guard let bp = pipe(blend: true), let rp = pipe(blend: false) else { return nil }
        blendPipeline = bp
        replacePipeline = rp
        let pd = MTLRenderPipelineDescriptor()
        pd.label = "hydra.punch"
        pd.vertexFunction = vf
        pd.fragmentFunction = ff
        let pca = pd.colorAttachments[0]!
        pca.pixelFormat = .bgra8Unorm
        pca.isBlendingEnabled = true
        pca.sourceRGBBlendFactor = .zero
        pca.sourceAlphaBlendFactor = .zero
        pca.destinationRGBBlendFactor = .oneMinusSourceAlpha
        pca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let pp = try? device.makeRenderPipelineState(descriptor: pd) else { return nil }
        punchPipeline = pp
        func sampler(_ f: MTLSamplerMinMagFilter, _ mode: MTLSamplerAddressMode, mip: Bool) -> MTLSamplerState {
            let sd = MTLSamplerDescriptor()
            sd.minFilter = f; sd.magFilter = f
            sd.mipFilter = mip ? .linear : .notMipmapped
            sd.sAddressMode = mode; sd.tAddressMode = mode
            if mip { sd.maxAnisotropy = 4 }
            return device.makeSamplerState(descriptor: sd)!
        }
        linear = sampler(.linear, .clampToEdge, mip: true)
        nearest = sampler(.nearest, .clampToZero, mip: false)
        wrap = sampler(.linear, .repeat, mip: true)
        atlas = HydraGlyphAtlas(device: device)
        textures = HydraTextureCache(device: device, queue: queue)
        func dummy(_ f: MTLPixelFormat) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: 1, height: 1, mipmapped: false)
            d.usage = .shaderRead
            d.storageMode = .shared
            let t = device.makeTexture(descriptor: d)!
            let z = [UInt8](repeating: 0, count: 4)
            t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: z, bytesPerRow: 4)
            return t
        }
        dummyGray = dummy(.r8Unorm)
        dummyColor = dummy(.rgba8Unorm)
    }

    // MARK: compile

    /// Compiles `list`; an atlas that filled up is reset and the list compiled again once.
    func compile(_ list: HydraDisplayList, resources: HydraResources?, scale: CGFloat) -> HydraGPUScene {
        var c = HydraSceneCompiler(atlas: atlas, textures: textures, scale: scale)
        c.effects = effects
        var scene = c.compile(list, resources: resources)
        if atlas.overflowed {
            atlas.reset()
            scene = c.compile(list, resources: resources)
        }
        scene.upload(device: device)
        scene.dropCPUCopies()
        return scene
    }

    /// A scene compiled before the atlas was reset refers to glyph pages that are gone.
    func isStale(_ scene: HydraGPUScene) -> Bool { scene.atlasEpoch != atlas.epoch }

    // MARK: frames

    static let presentationTraceEnabled = ProcessInfo.processInfo.environment["HYDRADOM_PRESENT_TRACE"] == "1"
    // Optional explicit drawable pixel coordinates, restricted to a few owned-fixture samples.
    private static let presentationProbePixels: [SIMD2<Int>] = {
        let spec = ProcessInfo.processInfo.environment["HYDRADOM_PRESENT_PIXELS"] ?? ""
        return spec.split(separator: ";").prefix(8).compactMap { point in
            let parts = point.split(separator: ",")
            guard parts.count == 2, let x = Int(parts[0]), let y = Int(parts[1]), x >= 0, y >= 0 else { return nil }
            return SIMD2(x, y)
        }
    }()

    private struct PresentationReadback: @unchecked Sendable {
        let points: [SIMD2<Int>]
        let buffer: MTLBuffer
        static let stride = 256

        func describe() -> String {
            points.enumerated().map { index, point in
                let bgra = buffer.contents().assumingMemoryBound(to: UInt8.self) + index * Self.stride
                return "(\(point.x),\(point.y))=\(bgra[2]),\(bgra[1]),\(bgra[0]),\(bgra[3])"
            }.joined(separator: " ")
        }
    }

    private func capturePresentationSamples(from target: MTLTexture, commandBuffer: MTLCommandBuffer) -> PresentationReadback? {
        let points = Self.presentationProbePixels.filter { $0.x < target.width && $0.y < target.height }
        let stride = PresentationReadback.stride
        guard target.pixelFormat == .bgra8Unorm, !points.isEmpty,
              let buffer = device.makeBuffer(length: points.count * stride, options: .storageModeShared),
              let blit = commandBuffer.makeBlitCommandEncoder() else { return nil }
        for (index, point) in points.enumerated() {
            blit.copy(from: target, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: point.x, y: point.y, z: 0),
                      sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                      to: buffer, destinationOffset: index * stride,
                      destinationBytesPerRow: stride, destinationBytesPerImage: stride)
        }
        blit.endEncoding()
        return PresentationReadback(points: points, buffer: buffer)
    }

    /// Encodes and presents one frame into `layer`. Returns false when no drawable came.
    @discardableResult
    func draw(_ frame: Frame, to layer: CAMetalLayer, presentWithTransaction: Bool = false,
              presentationTrace: String? = nil, onCompleted: (() -> Void)? = nil,
              onPresented: ((CFTimeInterval) -> Void)? = nil) -> Bool {
        let t0 = CACurrentMediaTime()
        inflight.wait()
        // never park the main thread for long on a drawable: skip the frame instead
        layer.allowsNextDrawableTimeout = true
        guard let drawable = layer.nextDrawable(), let cb = queue.makeCommandBuffer() else { inflight.signal(); return false }
        cb.label = "hydra.frame"
        var stats = Stats()
        let t1 = CACurrentMediaTime()
        stats.waitMs = (t1 - t0) * 1000
        let target = drawable.texture
        encode(frame, into: target, cb: cb, stats: &stats, presentationTrace: presentationTrace)
        stats.encodeMs = (CACurrentMediaTime() - t1) * 1000
        let pixelReadback = presentationTrace == nil ? nil : capturePresentationSamples(from: target, commandBuffer: cb)
        if let presentationTrace {
            print("[HydraPresent] submit \(presentationTrace) drawable=\(target.width)x\(target.height) batches=\(stats.batchesDrawn) imageMissing=\(lastFrameMissedTexture) time=\(CACurrentMediaTime())")
        }
        #if !targetEnvironment(simulator)
        if onPresented != nil || presentationTrace != nil {
            drawable.addPresentedHandler { d in
                if let presentationTrace { print("[HydraPresent] shown \(presentationTrace) time=\(d.presentedTime)") }
                onPresented?(d.presentedTime)
            }
        }
        #else
        // the simulator SDK has no presented handler: the GPU completion time stands in
        if let onPresented { cb.addCompletedHandler { _ in onPresented(CACurrentMediaTime()) } }
        #endif
        if !presentWithTransaction { cb.present(drawable) }
        let sem = inflight
        let leases = pool.endFrame()
        cb.addCompletedHandler { [weak self] buffer in
            if let presentationTrace {
                let error = buffer.error as NSError?
                let samples = buffer.status == .completed ? (pixelReadback?.describe() ?? "none") : "unavailable"
                print("[HydraPresent] done \(presentationTrace) status=\(buffer.status.rawValue) error=\(error?.domain ?? "none")/\(error?.code ?? 0) samples=\(samples) time=\(CACurrentMediaTime())")
            }
            let gpu = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            HydraGPUBusy.note(start: buffer.gpuStartTime, end: buffer.gpuEndTime)
            HydraTexturePool.release(leases)
            sem.signal()
            (self?.callbackQueue ?? .main).async {
                guard let self else { return }
                self.lastGPUMs = gpu
                self.gpuMsTotal += gpu
                self.framesCompleted += 1
                onCompleted?()
            }
        }
        cb.commit()
        if presentWithTransaction {
            // presented inside the current Core Animation transaction (moves with the view)
            let t2 = CACurrentMediaTime()
            cb.waitUntilScheduled()
            drawable.present()
            stats.scheduleMs = (CACurrentMediaTime() - t2) * 1000
        }
        stats.cpuMs = (CACurrentMediaTime() - t0) * 1000
        cpuMsTotal += stats.cpuMs
        lastStats = stats
        return true
    }

    /// Renders `frame` into a CGImage of `size` px (the capture path; waits for the GPU).
    func snapshot(_ frame: Frame, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: d), let cb = queue.makeCommandBuffer() else { return nil }
        var stats = Stats()
        encode(frame, into: tex, cb: cb, stats: &stats)
        let leases = pool.endFrame()
        cb.commit()
        cb.waitUntilCompleted()
        HydraTexturePool.release(leases)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        tex.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // MARK: encoding

    private struct Pass {
        var target: MTLTexture
        var origin: SIMD2<Float>       // frame device px of the target's (0,0)
        var size: SIMD2<Float>
    }

    private struct FrameState {
        var worlds: [simd_float4x4]
        var spaceBuffer: MTLBuffer
        var clipBuffer: MTLBuffer
        var frameRect: CGRect
        var groupRect: [Int: CGRect] = [:]
        var groupTex: [Int: MTLTexture] = [:]
        var groupMask: [Int: MTLTexture] = [:]
        var groupsMissingTextures: Set<Int> = []
    }

    private func encode(_ frame: Frame, into target: MTLTexture, cb: MTLCommandBuffer, stats: inout Stats,
                        presentationTrace: String? = nil) {
        let tPrep = CACurrentMediaTime()
        textures.beginFrame()
        lastFrameMissedTexture = false
        let scene = frame.scene
        let s = Float(frame.scale)
        let worlds = scene.worlds(scale: s, docOffset: frame.docOffset, scrollerOffsets: frame.scrollerOffsets)
        // clip inverses for this frame
        var clips = [HClip](repeating: HClip(), count: max(1, scene.clips.count))
        for i in 1..<max(1, scene.clips.count) {
            let c = scene.clips[i]
            let w = worlds[c.space]
            let a = w.columns.0.x, b = w.columns.0.y, cc = w.columns.1.x, d = w.columns.1.y
            let tx = w.columns.3.x, ty = w.columns.3.y
            let det = a * d - b * cc
            guard abs(det) > 1e-9 else { continue }
            let ia = d / det, ib = -b / det, ic = -cc / det, id = a / det
            clips[i] = HClip(rect: c.rect, rx: c.rx, ry: c.ry,
                             inv0: SIMD4(ia, ib, ic, id),
                             inv1: SIMD4(-(ia * tx + ic * ty), -(ib * tx + id * ty), 1 / sqrt(abs(det)), 0),
                             meta: SIMD4(UInt32(c.parent), c.inverted ? 1 : 0, 0, 0))
        }
        guard let spaceBuffer = device.makeBuffer(bytes: worlds, length: max(1, worlds.count) * MemoryLayout<simd_float4x4>.stride,
                                                  options: .storageModeShared),
              let clipBuffer = device.makeBuffer(bytes: clips, length: clips.count * MemoryLayout<HClip>.stride,
                                                 options: .storageModeShared) else { encodeFailures += 1; return }
        let frameRect = CGRect(x: 0, y: 0, width: target.width, height: target.height)
        var st = FrameState(worlds: worlds, spaceBuffer: spaceBuffer, clipBuffer: clipBuffer, frameRect: frameRect)
        let tGroups = CACurrentMediaTime()
        stats.prepMs = (tGroups - tPrep) * 1000

        // groups: pre-order list from the root (explicit stack), bounds bottom-up
        var order: [Int] = []
        var stack: [Int] = [0]
        while let g = stack.popLast() {
            order.append(g)
            for item in scene.groups[g].items.reversed() { if case .group(let c) = item, !scene.groups[c].dead { stack.append(c) } }
        }
        // the cache is per drawable size, scale and atlas epoch; entries by content hash
        frameTick += 1
        let key = (w: target.width, h: target.height, scale: frame.scale, epoch: atlas.epoch)
        if groupCacheKey.map({ $0.w != key.w || $0.h != key.h || $0.scale != key.scale || $0.epoch != key.epoch }) ?? true {
            groupCache.removeAll(); groupCacheBytes = 0
            groupCacheKey = key
        }
        if groupSpacesScene != ObjectIdentifier(scene) { groupSpaces.removeAll(); groupSpacesScene = ObjectIdentifier(scene) }
        var skip = Set<Int>()     // inside a cached ancestor: nothing to do
        var cached = Set<Int>()
        func children(_ g: Int) -> [Int] {
            scene.groups[g].items.compactMap { if case .group(let c) = $0, !scene.groups[c].dead { return c }; return nil }
        }
        for g in order where g != 0 {
            if skip.contains(g) { for c in children(g) { skip.insert(c) }; continue }
            let hash = scene.groups[g].contentHash
            guard Self.groupCacheEnabled, hash != 0, let e = groupCache[hash],
                  let delta = sameShift(e.worlds, spaces(of: g, scene).map { worlds[$0] }) else { continue }
            groupCache[hash]?.lastUsed = frameTick
            st.groupRect[g] = e.rect.offsetBy(dx: delta.x, dy: delta.y)
            st.groupTex[g] = e.tex
            st.groupMask[g] = e.mask
            cached.insert(g)
            for c in children(g) { skip.insert(c) }
        }
        var cacheable = Set<Int>()
        for g in order.reversed() where g != 0 && !skip.contains(g) && !cached.contains(g) {
            let grp = scene.groups[g]
            var u = CGRect.null
            for item in grp.items {
                switch item {
                case .batch(let b): if let r = worlds[b.space].bounds(of: b.bounds) { u = u.union(r) }
                case .group(let c): if let r = st.groupRect[c] { u = u.union(r) }
                }
            }
            guard !u.isNull else { continue }
            let blurPx = CGFloat(grp.blurSigma * s * 3)
            var shadowPad: CGFloat = 0
            for d in grp.dropShadows { shadowPad = max(shadowPad, CGFloat(d.sigma * s * 3) + CGFloat(max(abs(d.offset.x), abs(d.offset.y)) * s)) }
            let grown = u.insetBy(dx: -(blurPx + shadowPad), dy: -(blurPx + shadowPad)).integral
            let limit = frameRect.insetBy(dx: -(blurPx + shadowPad), dy: -(blurPx + shadowPad))
            guard grown.intersects(limit) else { continue }
            // a group that fits whole is rendered whole and kept; a huge one only where it shows
            let wantBytes = Int(grown.width * grown.height) * 4
            if Self.groupCacheEnabled, scene.groups[g].contentHash != 0, groupCacheBytes + wantBytes > Self.groupCacheBudget {
                evictGroups(toFit: wantBytes)
            }
            let whole = Self.groupCacheEnabled && scene.groups[g].contentHash != 0 && grown.width <= 4096 && grown.height <= 4096
                && groupCacheBytes + wantBytes <= Self.groupCacheBudget
                && !children(g).contains { !cacheable.contains($0) && !cached.contains($0) }
            let r = whole ? grown : grown.intersection(limit).integral
            guard !r.isNull, r.width >= 1, r.height >= 1, r.width <= 8192, r.height <= 8192 else { continue }
            st.groupRect[g] = r
            if whole { cacheable.insert(g) }
        }
        // render the offscreen groups, children first
        for g in order.reversed() where g != 0 && !skip.contains(g) && !cached.contains(g) {
            guard let r = st.groupRect[g] else { continue }
            let grp = scene.groups[g]
            let keep = cacheable.contains(g)
            func texture(_ w: Int, _ h: Int) -> MTLTexture? {
                guard keep else { return pool.lease(device: device, width: w, height: h) }
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: max(1, w), height: max(1, h), mipmapped: false)
                d.usage = [.renderTarget, .shaderRead, .shaderWrite]
                d.storageMode = .private
                let t = device.makeTexture(descriptor: d)
                t?.label = "hydra.layer.cached"
                return t
            }
            guard let tex = texture(Int(r.width), Int(r.height)) else { continue }
            // a pooled texture is bucketed (≥ r): the pass covers all of it, 1 px = 1 px
            let pass = Pass(target: tex, origin: SIMD2(Float(r.minX), Float(r.minY)), size: SIMD2(Float(tex.width), Float(tex.height)))
            encodeMissedTexture = false
            encodeItems(grp.items, pass: pass, clear: SIMD4<Float>(repeating: 0), scene: scene, frame: frame, st: &st, cb: cb, stats: &stats)
            var result = tex
            if grp.blurSigma > 0.01, let out = texture(tex.width, tex.height) {
                blur(sigmaPx: grp.blurSigma * s, clamp: false).encode(commandBuffer: cb, sourceTexture: tex, destinationTexture: out)
                result = out
            }
            st.groupTex[g] = result
            if let mask = grp.mask, !mask.isEmpty, let mt = texture(tex.width, tex.height) {
                encodeItems(mask, pass: Pass(target: mt, origin: pass.origin, size: pass.size), clear: SIMD4<Float>(repeating: 0),
                            scene: scene, frame: frame, st: &st, cb: cb, stats: &stats)
                st.groupMask[g] = mt
            }
            if encodeMissedTexture { st.groupsMissingTextures.insert(g) }
            if keep, !encodeMissedTexture {
                let hash = grp.contentHash
                let ws = spaces(of: g, scene).map { worlds[$0] }
                let bytes = result.width * result.height * 4 * (st.groupMask[g] == nil ? 1 : 2)
                if let old = groupCache[hash] { groupCacheBytes -= old.bytes }
                groupCache[hash] = GroupCacheEntry(rect: r, tex: result, mask: st.groupMask[g], worlds: ws, bytes: bytes,
                                                   lastUsed: frameTick)
                groupCacheBytes += bytes
            }
            stats.groups += 1
        }
        stats.groupsCached = cached.count
        if frameTick % 120 == 0 {
            // Groups not drawn for a while (another page state, scrolled far away).
            for (h, e) in groupCache where e.lastUsed < frameTick - 600 { groupCache[h] = nil; groupCacheBytes -= e.bytes }
        }
        // the root into the target
        let tRoot = CACurrentMediaTime()
        stats.groupsMs = (tRoot - tGroups) * 1000
        defer { stats.rootMs = (CACurrentMediaTime() - tRoot) * 1000 }
        let canvas = SIMD4<Float>(scene.canvasColor)
        encodeItems(scene.groups[0].items, pass: Pass(target: target, origin: .zero, size: SIMD2(Float(target.width), Float(target.height))),
                    clear: canvas, scene: scene, frame: frame, st: &st, cb: cb, stats: &stats,
                    overlay: frame.overlay, presentationTrace: presentationTrace)
    }

    /// Every space a group's subtree draws in, with their ancestors (clips live there).
    private func spaces(of g: Int, _ scene: HydraGPUScene) -> [Int] {
        if let s = groupSpaces[g] { return s }
        var set = Set<Int>()
        var stack = [g]
        while let x = stack.popLast() {
            let grp = scene.groups[x]
            for item in grp.items + (grp.mask ?? []) {
                switch item {
                case .batch(let b):
                    var sp = b.space
                    while set.insert(sp).inserted, sp != 0 { sp = scene.spaces[sp].parent }
                case .group(let c): stack.append(c)
                }
            }
        }
        let out = Array(set).sorted()
        groupSpaces[g] = out
        return out
    }

    /// Memory warning: textures the current frame does not use, and the cached groups.
    func trimCaches() {
        textures.trim()
        groupCache.removeAll(); groupCacheBytes = 0
    }

    /// Least recently used groups out until `bytes` more fit the budget.
    private func evictGroups(toFit bytes: Int) {
        let order = groupCache.sorted { $0.value.lastUsed < $1.value.lastUsed }
        for (h, e) in order where groupCacheBytes + bytes > Self.groupCacheBudget && e.lastUsed < frameTick {
            groupCache[h] = nil
            groupCacheBytes -= e.bytes
        }
    }

    /// The common whole-pixel translation between two frames' matrices of the same spaces
    /// (in the same order), or nil when anything else changed (scale, rotation, a scroller
    /// moving on its own, another space structure).
    private func sameShift(_ old: [simd_float4x4], _ now: [simd_float4x4]) -> CGPoint? {
        guard old.count == now.count else { return nil }
        var delta: SIMD2<Float>?
        for (a, b) in zip(old, now) {
            for c in 0..<3 where simd_length(a[c] - b[c]) > 1e-4 { return nil }
            if abs(a.columns.3.w - b.columns.3.w) > 1e-6 { return nil }
            let d = SIMD2(b.columns.3.x - a.columns.3.x, b.columns.3.y - a.columns.3.y)
            if let e = delta {
                if simd_length(d - e) > 1e-3 { return nil }
            } else {
                if abs(d.x - d.x.rounded()) > 1e-3 || abs(d.y - d.y.rounded()) > 1e-3 { return nil }
                delta = d
            }
        }
        guard let d = delta else { return .zero }
        return CGPoint(x: CGFloat(d.x.rounded()), y: CGFloat(d.y.rounded()))
    }

    private func blur(sigmaPx: Float, clamp: Bool) -> MPSImageGaussianBlur {
        let k = max(1, Int((sigmaPx * 4).rounded())) * 2 + (clamp ? 1 : 0)
        if let b = blurKernels[k] { return b }
        let b = MPSImageGaussianBlur(device: device, sigma: Float(k / 2) / 4)
        b.edgeMode = clamp ? .clamp : .zero
        blurKernels[k] = b
        return b
    }

    private func makeEncoder(_ pass: Pass, load: MTLLoadAction, clear: SIMD4<Float>, scene: HydraGPUScene,
                             frame: Frame, st: FrameState, cb: MTLCommandBuffer) -> MTLRenderCommandEncoder? {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = pass.target
        rp.colorAttachments[0].loadAction = load
        rp.colorAttachments[0].storeAction = .store
        rp.colorAttachments[0].clearColor = MTLClearColor(red: Double(clear.x), green: Double(clear.y),
                                                         blue: Double(clear.z), alpha: Double(clear.w))
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return nil }
        enc.label = "hydra.pass"
        enc.setRenderPipelineState(blendPipeline)
        var u = HUniforms(target: pass.size, origin: pass.origin, scale: Float(frame.scale), time: frame.time,
                          effects: effects ? 1 : 0, pad: 0)
        enc.setVertexBuffer(scene.instanceBuffer, offset: 0, index: 0)
        enc.setFragmentBuffer(scene.instanceBuffer, offset: 0, index: 0)
        enc.setVertexBuffer(st.spaceBuffer, offset: 0, index: 1)
        enc.setVertexBytes(&u, length: MemoryLayout<HUniforms>.stride, index: 2)
        enc.setFragmentBytes(&u, length: MemoryLayout<HUniforms>.stride, index: 2)
        enc.setFragmentBuffer(st.clipBuffer, offset: 0, index: 3)
        enc.setFragmentBuffer(scene.floatBuffer, offset: 0, index: 4)
        enc.setFragmentSamplerState(linear, index: 0)
        enc.setFragmentSamplerState(nearest, index: 1)
        enc.setFragmentSamplerState(wrap, index: 2)
        enc.setFragmentTexture(dummyColor, index: 1)
        enc.setFragmentTexture(dummyColor, index: 2)
        enc.setFragmentTexture(dummyColor, index: 3)
        for i in 0..<8 {
            enc.setFragmentTexture(i < atlas.pages.count ? atlas.pages[i] : dummyGray, index: 4 + i)
        }
        return enc
    }

    private func encodeItems(_ items: [HydraGPUScene.Item], pass: Pass, clear: SIMD4<Float>, scene: HydraGPUScene,
                             frame: Frame, st: inout FrameState, cb: MTLCommandBuffer, stats: inout Stats,
                             overlay: [HInstance] = [], presentationTrace: String? = nil) {
        stats.passes += 1
        guard var enc = makeEncoder(pass, load: .clear, clear: clear, scene: scene, frame: frame, st: st, cb: cb) else { return }
        let passRect = CGRect(x: CGFloat(pass.origin.x), y: CGFloat(pass.origin.y),
                              width: CGFloat(pass.size.x), height: CGFloat(pass.size.y)).insetBy(dx: -2, dy: -2)
        // Images this far around the pass are uploaded ahead (one pass height above and below),
        // so scrolling finds them resident; nothing farther is touched (evictable).
        let prefetchRect = passRect.insetBy(dx: -passRect.width * 0.25, dy: -passRect.height)
        var prefetch: [(CGImage, Int)] = []
        var loggedImages = 0
        defer {
            // after the pass: what it draws takes the upload slots first
            for (img, level) in prefetch { _ = textures.texture(for: img, level: level) }
        }
        for item in items {
            switch item {
            case .batch(let b):
                guard let r = st.worlds[b.space].bounds(of: b.bounds), r.intersects(passRect) else {
                    stats.batchesCulled += 1
                    if case .image(let img, let level) = b.tex, !HydraTextureCache.eagerUploadsLegacy,
                       let r = st.worlds[b.space].bounds(of: b.bounds), r.intersects(prefetchRect) {
                        prefetch.append((img, level))
                    }
                    continue
                }
                switch b.tex {
                case .none: break
                case .image(let img, let level):
                    guard let t = textures.texture(for: img, level: level) else { encodeMissedTexture = true; lastFrameMissedTexture = true; continue }
                    if let presentationTrace, loggedImages < 8 {
                        loggedImages += 1
                        print("[HydraPresent] bind \(presentationTrace) start=\(b.start) count=\(b.count) bounds=\(r) bitmap=\(ObjectIdentifier(img)) source=\(img.width)x\(img.height) texture=\(ObjectIdentifier(t)) size=\(t.width)x\(t.height) level=\(level) mips=\(t.mipmapLevelCount)")
                    }
                    enc.setFragmentTexture(t, index: 1)
                case .mask(let t):
                    enc.setFragmentTexture(t, index: 1)
                case .punch:
                    enc.setRenderPipelineState(punchPipeline)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                                       instanceCount: b.count, baseInstance: b.start)
                    enc.setRenderPipelineState(blendPipeline)
                    stats.batchesDrawn += 1
                    stats.instancesDrawn += b.count
                    continue
                }
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                                   instanceCount: b.count, baseInstance: b.start)
                stats.batchesDrawn += 1
                stats.instancesDrawn += b.count
            case .group(let g):
                guard let r = st.groupRect[g], let tex = st.groupTex[g], r.intersects(passRect) else { continue }
                // A child can composite a partial result until its images upload. Any ancestor
                // that draws it must also remain uncached so the upload redraw reaches the child.
                if st.groupsMissingTextures.contains(g) { encodeMissedTexture = true }
                let grp = scene.groups[g]
                let dev = SIMD4(Float(r.minX), Float(r.minY), Float(r.width), Float(r.height))
                let texRect = SIMD4(Float(r.minX), Float(r.minY), Float(tex.width), Float(tex.height))
                // backdrop-filter: the target under the layer, filtered, laid back clipped
                // WebKit filters only the backdrop under the element, edges duplicated
                // (clamp): nothing outside its box bleeds in
                var brect = r
                if let br = grp.backdropRect, let d = st.worlds[grp.space].bounds(of: br) {
                    // whole device pixels inside the border box (no neighbouring row bleeds in)
                    let x0 = ceil(d.minX - 0.01), y0 = ceil(d.minY - 0.01)
                    let x1 = floor(d.maxX + 0.01), y1 = floor(d.maxY + 0.01)
                    if x1 > x0, y1 > y0 { brect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0) }
                }
                let tb = CACurrentMediaTime()
                defer { stats.backdropMs += (CACurrentMediaTime() - tb) * 1000 }
                if grp.hasBackdrop, let copy = copyBackdrop(&enc, pass: pass, rect: brect, scene: scene, frame: frame, st: st, cb: cb, exact: true) {
                    var src = copy
                    if grp.backdropBlur > 0.01, let out = pool.lease(device: device, width: copy.width, height: copy.height, exact: true) {
                        enc.endEncoding()
                        blur(sigmaPx: grp.backdropBlur * Float(frame.scale), clamp: true).encode(commandBuffer: cb, sourceTexture: copy, destinationTexture: out)
                        src = out
                        guard let e = makeEncoder(pass, load: .load, clear: clear, scene: scene, frame: frame, st: st, cb: cb) else { return }
                        enc = e
                    }
                    var bi = composite(dev, opacity: 1, kind: 2)
                    bi.p0 = SIMD4(Float(brect.minX), Float(brect.minY), Float(copy.width), Float(copy.height))
                    bi.meta.z = UInt32(grp.backdropClip)
                    bi.meta.w = grp.backdropMatrix
                    drawSingle(bi, texture: src, enc: enc, scene: scene)
                }
                for d in grp.dropShadows {
                    var si = composite(dev, opacity: 1, kind: 1)
                    si.p0 = texRect
                    si.color = d.color * grp.opacity
                    si.p2 = SIMD4(d.offset.x * Float(frame.scale), d.offset.y * Float(frame.scale), 0, 0)
                    si.meta.z = UInt32(grp.parentClip)
                    var shadowTex = tex
                    if d.sigma > 0.01, let out = pool.lease(device: device, width: tex.width, height: tex.height) {
                        enc.endEncoding()
                        blur(sigmaPx: d.sigma * Float(frame.scale), clamp: false).encode(commandBuffer: cb, sourceTexture: tex, destinationTexture: out)
                        shadowTex = out
                        guard let e = makeEncoder(pass, load: .load, clear: clear, scene: scene, frame: frame, st: st, cb: cb) else { return }
                        enc = e
                    }
                    drawSingle(si, texture: shadowTex, enc: enc, scene: scene)
                }
                var ci = composite(dev, opacity: grp.opacity, kind: 0)
                ci.p0 = texRect
                ci.p1.x = Float(grp.blend)
                ci.meta.z = UInt32(grp.parentClip)
                ci.meta.w = grp.colorMatrix
                if let m = st.groupMask[g] {
                    ci.p1.y = 1
                    ci.p1.z = grp.maskLuminance ? 1 : 0
                    enc.setFragmentTexture(m, index: 3)
                }
                // the backdrop copy must have the group texture's size (both are sampled through
                // `texRect`): exact for a kept (cached) texture, bucketed for a pooled one
                let exactTex = tex.width == Int(r.width) && tex.height == Int(r.height)
                if grp.blend != 0, let back = copyBackdrop(&enc, pass: pass, rect: r, scene: scene, frame: frame, st: st, cb: cb,
                                                           exact: exactTex) {
                    enc.setRenderPipelineState(replacePipeline)
                    enc.setFragmentTexture(back, index: 2)
                    drawSingle(ci, texture: tex, enc: enc, scene: scene)
                    enc.setRenderPipelineState(blendPipeline)
                } else {
                    drawSingle(ci, texture: tex, enc: enc, scene: scene)
                }
                enc.setFragmentTexture(dummyColor, index: 3)
            }
        }
        if !overlay.isEmpty {
            for inst in overlay { drawSingle(inst, texture: nil, enc: enc, scene: scene) }
        }
        enc.endEncoding()
    }

    private func composite(_ dev: SIMD4<Float>, opacity: Float, kind: Float) -> HInstance {
        var i = HInstance()
        i.bounds = dev
        i.p0 = dev
        i.p1 = SIMD4(0, 0, 0, kind)
        i.color = SIMD4(repeating: max(0, min(1, opacity)))
        i.meta = SIMD4(HMode.composite.rawValue, 0, 0, 0)
        return i
    }

    /// One instance from bytes (composites, overlays), then the scene buffer again.
    private func drawSingle(_ inst: HInstance, texture: MTLTexture?, enc: MTLRenderCommandEncoder, scene: HydraGPUScene) {
        var i = inst
        enc.setVertexBytes(&i, length: MemoryLayout<HInstance>.stride, index: 0)
        enc.setFragmentBytes(&i, length: MemoryLayout<HInstance>.stride, index: 0)
        if let texture { enc.setFragmentTexture(texture, index: 1) }
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 1, baseInstance: 0)
        enc.setVertexBuffer(scene.instanceBuffer, offset: 0, index: 0)
        enc.setFragmentBuffer(scene.instanceBuffer, offset: 0, index: 0)
    }

    /// Ends the encoder, copies the target under `rect` (frame px) into a pooled texture of
    /// `rect`'s size, and reopens the encoder (load). nil when nothing overlaps.
    private func copyBackdrop(_ enc: inout MTLRenderCommandEncoder, pass: Pass, rect: CGRect, scene: HydraGPUScene,
                              frame: Frame, st: FrameState, cb: MTLCommandBuffer, exact: Bool = false) -> MTLTexture? {
        let tr = CGRect(x: CGFloat(pass.origin.x), y: CGFloat(pass.origin.y), width: CGFloat(pass.size.x), height: CGFloat(pass.size.y))
        let x = rect.intersection(tr).integral
        guard !x.isNull, x.width >= 1, x.height >= 1,
              let copy = pool.lease(device: device, width: Int(rect.width), height: Int(rect.height), exact: exact) else { return nil }
        enc.endEncoding()
        if let blit = cb.makeBlitCommandEncoder() {
            let sx = Int(x.minX - tr.minX), sy = Int(x.minY - tr.minY)
            let w = min(Int(x.width), pass.target.width - sx, copy.width - Int(x.minX - rect.minX))
            let h = min(Int(x.height), pass.target.height - sy, copy.height - Int(x.minY - rect.minY))
            if w > 0, h > 0 {
                blit.copy(from: pass.target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: sx, y: sy, z: 0),
                          sourceSize: MTLSize(width: w, height: h, depth: 1), to: copy, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: Int(x.minX - rect.minX), y: Int(x.minY - rect.minY), z: 0))
            }
            blit.endEncoding()
        }
        if let e = makeEncoder(pass, load: .load, clear: .zero, scene: scene, frame: frame, st: st, cb: cb) { enc = e }
        return copy
    }
}

/// Offscreen textures for groups, reused across frames. Leases of a frame go back when
/// its command buffer completes (any thread).
nonisolated final class HydraTexturePool: @unchecked Sendable {
    private let lock = NSLock()
    private var free: [Int: [MTLTexture]] = [:]
    private var leased: [MTLTexture] = []
    private var freeBytes = 0
    static let maxFreeBytes = 96 << 20

    private static func key(_ w: Int, _ h: Int) -> Int { (w << 16) | h }

    func lease(device: MTLDevice, width: Int, height: Int, exact: Bool = false) -> MTLTexture? {
        // 64-px buckets keep the pool small while a layer animates its size; `exact` for
        // textures a blur reads to their edges (a bucket's spare pixels would bleed in)
        let w = exact ? max(1, width) : max(64, (width + 63) / 64 * 64)
        let h = exact ? max(1, height) : max(64, (height + 63) / 64 * 64)
        lock.lock()
        if var list = free[Self.key(w, h)], let t = list.popLast() {
            free[Self.key(w, h)] = list
            freeBytes -= w * h * 4
            leased.append(t)
            lock.unlock()
            return t
        }
        lock.unlock()
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        t.label = "hydra.layer"
        lock.lock(); leased.append(t); lock.unlock()
        return t
    }

    /// The textures leased since the last call (hand them to `release` when the GPU is done).
    func endFrame() -> [(HydraTexturePool, MTLTexture)] {
        lock.lock()
        let out = leased.map { (self, $0) }
        leased.removeAll()
        lock.unlock()
        return out
    }

    static func release(_ leases: [(HydraTexturePool, MTLTexture)]) {
        for (pool, t) in leases {
            pool.lock.lock()
            let bytes = t.width * t.height * 4
            if pool.freeBytes + bytes <= maxFreeBytes {
                pool.free[key(t.width, t.height), default: []].append(t)
                pool.freeBytes += bytes
            }
            pool.lock.unlock()
        }
    }

    var bytesHeld: Int { lock.lock(); defer { lock.unlock() }; return freeBytes }
}
