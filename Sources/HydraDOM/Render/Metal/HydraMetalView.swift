import Foundation
import CoreGraphics
import Metal
import QuartzCore
import UIKit

/// HydraDOM v2 Metal backend (phase 2, 2026-09-30): the `HydraBackend` that
/// `HydraRenderView` hosts when Metal is available (`HydraBackends.metalFactory`,
/// registered by `HydraMetalBackend.register()` at app start).
///
/// The host owns everything that is not painting — the list build, the document-sized
/// view in SwiftUI's page scroll view (native inertia / rubber-banding, `window.scrollY`
/// through its `onScroll`), taps against the list's hit regions, image loads. It keeps
/// this view's frame on the visible viewport; here a `CAMetalLayer` draws the compiled
/// scene at the host's scroll offset:
///
/// * `present` compiles the list once (`HydraGPUScene`); a scroll frame recomputes only
///   the space matrices + clip inverses and re-encodes the culled batches — nothing is
///   re-built on the CPU, so a tall page costs the same per frame as a short one.
/// * Draws only when the list, the scroll offset or a texture changed (no display link);
///   scroll frames come at the scroll view's own rate (120 Hz on ProMotion).
/// * `presentsWithTransaction`: the drawable is presented in the Core Animation
///   transaction that moves this view, so the content never lags the frame by one vsync.
/// * Capture mode (an auto-compare run): `flush` also renders the frame offscreen
///   (`HydraMetalPainter.snapshot`) into a plain layer above the Metal layer, because the
///   ladder's capture (`layer.render(in:)`) cannot read a `CAMetalLayer`; image uploads
///   are synchronous there so the capture never misses a pending texture. Phase 3: **interactive frames are drawn off
///   the main thread.** The scroll-time cost on main was this view's encode (~3–4 ms/frame on the simulator, mostly a
///   product site's `backdrop-filter` nav: backdrop copy + MPS blur + encoder restarts), which the UIKit path never
///   pays (Core Animation composites in the render server). Now, outside capture runs, the view is *stationary* — the
///   host puts it over the page's scroll view instead of inside the scrolling document — so its content can lag the
///   scroll by a frame without moving under the user; `HydraMetalRenderer` compiles and draws on one serial queue
///   (`presentsWithTransaction` off), and main only posts the latest offset. Capture runs keep the synchronous
///   main-thread path (in-document, `presentsWithTransaction`, offscreen snapshot) byte for byte.
///   `HYDRADOM_METAL_ASYNC=0` = the phase-2 path everywhere (A/B).
@MainActor
final class HydraMetalBackend: HydraBackend {
    static func register() {
        guard HydraBackends.metalFactory == nil else { return }
        HydraBackends.metalFactory = {
            guard let painter = HydraMetalPainter.pages else { return nil }
            return HydraMetalBackend(painter: painter)
        }
    }

    private let metalView: HydraMetalView
    var view: UIView { metalView }
    var wantsStationaryView: Bool { metalView.renderer.isAsync }

    init(painter: HydraMetalPainter) {
        metalView = HydraMetalView(painter: painter)
    }

    func present(_ list: HydraDisplayList, resources: HydraResources) { metalView.present(list, resources: resources) }
    func scroll(to documentOffset: CGPoint) { metalView.scroll(to: documentOffset) }
    func scroll(scroller nodeID: String, to offset: CGPoint) { metalView.renderer.setScrollerOffset(nodeID, offset) }
    func flush() { metalView.flush() }
    func setPageScale(_ scale: CGFloat) { metalView.pageScale = scale }
    func trimMemory() { metalView.renderer.trimMemory() }
    func reportLines() -> [String] {
        let v = metalView
        return ["metal view frame=\(v.frame) hidden=\(v.isHidden) alpha=\(v.alpha) inWindow=\(v.window != nil) superview=\(v.superview.map { String(describing: type(of: $0)) } ?? "nil") async=\(v.renderer.isAsync)",
                "metal last draw: " + v.renderer.statusReport()]
    }
}

/// Owns the painter for one page view and draws its frames — on the shared render
/// queue (interactive) or inline on main (capture runs). Main writes the latest inputs
/// into a locked inbox and asks for a draw; the queue coalesces requests and draws the
/// newest state once per request.
nonisolated final class HydraMetalRenderer: @unchecked Sendable {
    /// One queue for every page view: the `pages` painter is used from it only.
    static let queue = DispatchQueue(label: "hydra.render", qos: .userInteractive)
    static let asyncEnabled = ProcessInfo.processInfo.environment["HYDRADOM_METAL_ASYNC"] != "0"

    let painter: HydraMetalPainter
    private(set) var layer: CAMetalLayer
    let isAsync: Bool

    private struct Inbox {
        var list: HydraDisplayList?
        var resources: HydraResources?
        var offset = CGPoint.zero
        var offsetSetAt: CFTimeInterval = 0
        var scrollerOffsets: [String: SIMD2<Float>] = [:]
        var scrollerVersion = 0
        var drawableSize = CGSize.zero
        var scale: CGFloat = 3
        var visible = false
        var texturesLanded = 0
    }
    private let lock = NSLock()
    private var inbox = Inbox()
    private var drawPending = false

    // Render-thread state (the queue, or main in capture runs).
    private var scene: HydraGPUScene?
    private var sceneList: HydraDisplayList?
    private var sceneResources: HydraResources?
    private var drawnKey: (gen: Int, offset: CGPoint, size: CGSize, epoch: Int, textures: Int, scrollers: Int)?
    private var lastSubmissionMissedTexture = false
    private var waitingForTexturePresentation = false
    /// The device scale the scene was compiled at (the page scale changes it: Desktop view mode zoom).
    private var sceneScale: CGFloat = 0
    private var trace = Trace()

    private struct Trace {
        var frames = 0, wall = 0.0, cpu = 0.0, missed = 0
        var split = (wait: 0.0, encode: 0.0, schedule: 0.0)
        var encode = (prep: 0.0, groups: 0.0, root: 0.0, backdrop: 0.0)
        var start = CACurrentMediaTime()
    }

    /// Live renderers: an upload that lands redraws them (on the painter's queue).
    private static let liveLock = NSLock()
    nonisolated(unsafe) private static var live = NSHashTable<HydraMetalRenderer>.weakObjects()

    init(painter: HydraMetalPainter, layer: CAMetalLayer, async: Bool) {
        self.painter = painter
        self.layer = layer
        self.isAsync = async
        painter.callbackQueue = async ? Self.queue : .main
        Self.liveLock.lock(); Self.live.add(self); Self.liveLock.unlock()
        painter.textures.onLoad = {
            HydraMetalRenderer.liveLock.lock()
            let all = HydraMetalRenderer.live.allObjects
            HydraMetalRenderer.liveLock.unlock()
            for r in all { r.textureLanded() }
        }
    }

    /// The view's own layer (it exists only after the view's `super.init`).
    func attach(_ layer: CAMetalLayer) {
        lock.lock(); self.layer = layer; lock.unlock()
    }

    // MARK: Main-thread inputs

    func present(_ list: HydraDisplayList, resources: HydraResources) {
        lock.lock(); inbox.list = list; inbox.resources = resources; lock.unlock()
        requestDraw()
    }

    func setOffset(_ p: CGPoint) {
        lock.lock()
        let changed = inbox.offset != p
        inbox.offset = p
        if changed { inbox.offsetSetAt = CACurrentMediaTime() }
        lock.unlock()
        if changed, HydraScrollTrace.enabled { HydraScrollTrace.shared.offsetSet() }
        if changed { requestDraw() }
    }

    func setScrollerOffset(_ id: String, _ p: CGPoint) {
        let v = SIMD2(Float(p.x), Float(p.y))
        lock.lock()
        let changed = inbox.scrollerOffsets[id] != v
        if changed { inbox.scrollerOffsets[id] = v; inbox.scrollerVersion += 1 }
        lock.unlock()
        if changed { requestDraw() }
    }

    func setSurface(drawableSize: CGSize, scale: CGFloat, visible: Bool) {
        lock.lock()
        let changed = inbox.drawableSize != drawableSize || inbox.scale != scale || inbox.visible != visible
        inbox.drawableSize = drawableSize; inbox.scale = scale; inbox.visible = visible
        lock.unlock()
        if changed { requestDraw() }
    }

    /// Memory warning: on the render queue (or main in capture runs), the painter's caches.
    func trimMemory() {
        let work: () -> Void = { [weak self] in self?.painter.trimCaches() }
        if isAsync { Self.queue.async(execute: work) } else { work() }
    }

    /// Called on the painter's queue when a texture upload lands.
    func textureLanded() {
        lock.lock(); inbox.texturesLanded += 1; lock.unlock()
        requestDraw()
    }

    /// Async: one coalesced draw on the queue. Capture (inline): drawn by the host's
    /// run-loop-turn draw (`HydraMetalView.setNeedsDraw`), nothing here.
    var onNeedsDraw: (@MainActor () -> Void)?
    func requestDraw() {
        guard isAsync else {
            if Thread.isMainThread { MainActor.assumeIsolated { onNeedsDraw?() } }
            else { DispatchQueue.main.async { [weak self] in self?.onNeedsDraw?() } }
            return
        }
        lock.lock()
        let schedule = !drawPending
        drawPending = true
        lock.unlock()
        guard schedule else { return }
        Self.queue.async { [weak self] in self?.drawIfNeeded() }
    }

    // MARK: Render thread

    /// The current scene (capture snapshot); compiles a pending list first.
    func currentScene() -> HydraGPUScene? {
        lock.lock(); let box = inbox; inbox.list = nil; inbox.resources = nil; lock.unlock()
        if let list = box.list { compile(list, resources: box.resources, scale: box.scale) }
        if let s = scene, painter.isStale(s), let list = sceneList { compile(list, resources: sceneResources, scale: box.scale) }
        return scene
    }

    func frame(for scene: HydraGPUScene, offset: CGPoint, scrollers: [String: SIMD2<Float>], scale: CGFloat) -> HydraMetalPainter.Frame {
        HydraMetalPainter.Frame(scene: scene, docOffset: SIMD2(Float(offset.x), Float(offset.y)),
                                scrollerOffsets: scrollers, scale: scale)
    }

    func snapshotInputs() -> (offset: CGPoint, scrollers: [String: SIMD2<Float>], scale: CGFloat) {
        lock.lock(); defer { lock.unlock() }
        return (inbox.offset, inbox.scrollerOffsets, inbox.scale)
    }

    /// Draws if anything that shows changed since the last frame. Async: on the queue; capture: on main inside the
    /// run-loop turn (`presentWithTransaction`). Page report (2026-10-21, a social site white screen): the last draw
    /// decision, read on main.
    private var status = "no draw yet"
    private var drawsDone = 0
    func statusReport() -> String { lock.lock(); defer { lock.unlock() }; return status }
    private func noteStatus(_ s: String) {
        let t = String(format: "%.1f", CACurrentMediaTime())
        lock.lock(); status = "@\(t)s " + s; lock.unlock()
    }

    func drawIfNeeded() {
        lock.lock()
        drawPending = false
        let box = inbox
        inbox.list = nil
        inbox.resources = nil
        lock.unlock()
        if let list = box.list { compile(list, resources: box.resources, scale: box.scale) }
        guard box.visible, box.drawableSize.width > 0, box.drawableSize.height > 0 else {
            noteStatus("skipped: visible=\(box.visible) drawable=\(box.drawableSize) draws=\(drawsDone)"); return
        }
        if let s = scene, painter.isStale(s), let list = sceneList { compile(list, resources: sceneResources, scale: box.scale) }
        if scene != nil, sceneScale != box.scale, let list = sceneList {
            compile(list, resources: sceneResources, scale: box.scale)
            drawnKey = nil
        }
        guard let scene, let list = sceneList else { noteStatus("skipped: no scene draws=\(drawsDone)"); return }
        let key = (list.generation, box.offset, box.drawableSize, painter.atlas.epoch, box.texturesLanded, box.scrollerVersion)
        if let d = drawnKey, d.gen == key.0, d.offset == key.1, d.size == key.2, d.epoch == key.3, d.textures == key.4,
           d.scrollers == key.5 { return }
        let t0 = CACurrentMediaTime()
        let f = frame(for: scene, offset: box.offset, scrollers: box.scrollerOffsets, scale: box.scale)
        let setAt = box.offsetSetAt
        let scrollFrame = HydraScrollTrace.enabled && d0OffsetChanged(box.offset)
        let submission = drawsDone + 1
        let watchTexturePresentation = isAsync && (lastSubmissionMissedTexture || waitingForTexturePresentation)
        let onPresented: ((CFTimeInterval) -> Void)? = scrollFrame || watchTexturePresentation ? { [weak self] time in
            if scrollFrame { HydraScrollTrace.shared.presented(at: time, offsetSetAt: setAt) }
            if watchTexturePresentation {
                #if targetEnvironment(simulator)
                // The simulator's timestamp measures GPU completion, not presentation.
                self?.texturePresentationReported(0, submission: submission)
                #else
                self?.texturePresentationReported(time, submission: submission)
                #endif
            }
        } : nil
        let presentationTrace = HydraMetalPainter.presentationTraceEnabled
            ? "renderer=\(ObjectIdentifier(self)) frame=\(submission) gen=\(list.generation) texEpoch=\(box.texturesLanded) offset=\(box.offset) expectedDrawable=\(box.drawableSize)" : nil
        guard painter.draw(f, to: layer, presentWithTransaction: !isAsync, presentationTrace: presentationTrace,
                           onPresented: onPresented) else {
            trace.missed += 1
            // no drawable: try again shortly (never spin)
            if isAsync {
                Self.queue.asyncAfter(deadline: .now() + .milliseconds(4)) { [weak self] in self?.requestDraw() }
            } else {
                DispatchQueue.main.async { [weak self] in self?.requestDraw() }
            }
            return
        }
        drawnKey = key
        drawsDone = submission
        lastSubmissionMissedTexture = painter.lastFrameMissedTexture
        waitingForTexturePresentation = watchTexturePresentation && !lastSubmissionMissedTexture
        let st = painter.lastStats
        let tex = painter.textures
        noteStatus("drew gen=\(list.generation) offset=\(box.offset) drawable=\(box.drawableSize) scale=\(box.scale) draws=\(drawsDone) noDrawable=\(trace.missed) batches=\(st.batchesDrawn) culled=\(st.batchesCulled) inst=\(st.instancesDrawn) sceneInst=\(scene.instanceCount) sceneBuffers=\(scene.instanceBuffer != nil && scene.floatBuffer != nil) groups=\(st.groups) encodeFailures=\(painter.encodeFailures) missedTex=\(painter.lastFrameMissedTexture) texMB=\(tex.totalBytes >> 20) uploads=\(tex.loadCount) uploadAvg=\(Int(tex.uploadMs.total / Double(max(1, tex.uploadMs.n))))ms uploadMax=\(Int(tex.uploadMs.max))ms inFlight=\(tex.uploadsInFlightCount) atlasPages=\(painter.atlas.pages.count)")
        let ms = (CACurrentMediaTime() - t0) * 1000
        if HydraMetalView.trace { traceFrame(ms) }
    }

    /// The final async drawable that replaces a frame missing textures can be skipped even
    /// after successful GPU completion. A zero timestamp alone does not prove an on-screen
    /// failure. Give only this transition one retry once newer frames have had time to land.
    private func texturePresentationReported(_ time: CFTimeInterval, submission: Int) {
        let delay: DispatchTimeInterval = time > 0 ? .milliseconds(0) : .milliseconds(34)
        Self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.drawsDone == submission, self.waitingForTexturePresentation else { return }
            self.waitingForTexturePresentation = false
            guard time <= 0 else { return }
            if HydraMetalPainter.presentationTraceEnabled {
                print("[HydraPresent] retry renderer=\(ObjectIdentifier(self)) frame=\(submission) time=\(CACurrentMediaTime())")
            }
            self.drawnKey = nil
            self.requestDraw()
        }
    }

    private func d0OffsetChanged(_ p: CGPoint) -> Bool { drawnKey.map { $0.offset != p } ?? false }

    private func compile(_ list: HydraDisplayList, resources: HydraResources?, scale: CGFloat) {
        let t0 = CACurrentMediaTime()
        let s = painter.compile(list, resources: resources, scale: scale)
        scene = s
        sceneScale = scale
        sceneList = list
        sceneResources = resources
        guard HydraMetalView.trace else { return }
        PerfTrace.count(isAsync ? "hydra.compile(render)" : "hydra.compile(main)", ms: (CACurrentMediaTime() - t0) * 1000)
        print(String(format: "[HydraMetal] compile gen=%d cmds=%d instances=%d glyphs=%d masks=%d groups=%d clips=%d spaces=%d ms=%.1f atlasPages=%d atlasMB=%.1f texMB=%.1f thread=%@",
                     list.generation, s.stats.commands, s.instanceCount, s.stats.glyphs, s.stats.masks, s.groups.count - 1,
                     s.clips.count - 1, s.spaces.count, s.compileMs, painter.atlas.pages.count,
                     Double(painter.atlas.bytes) / 1_048_576, Double(painter.textures.totalBytes) / 1_048_576,
                     isAsync ? "render" : "main"))
    }

    private func traceFrame(_ wall: Double) {
        let st = painter.lastStats
        PerfTrace.count(isAsync ? "hydra.draw(render)" : "hydra.draw(main)", ms: wall)
        trace.frames += 1
        trace.wall += wall
        trace.cpu += st.cpuMs
        trace.split.wait += st.waitMs; trace.split.encode += st.encodeMs; trace.split.schedule += st.scheduleMs
        trace.encode.prep += st.prepMs; trace.encode.groups += st.groupsMs; trace.encode.root += st.rootMs
        trace.encode.backdrop += st.backdropMs
        let now = CACurrentMediaTime()
        guard now - trace.start > 2 else { return }
        let n = Double(max(1, trace.frames))
        print(String(format: "[HydraMetal] frames=%d in %.1fs (wait %.2f + encode %.2f + schedule %.2f ms) cpu/frame=%.2fms %@/frame=%.2fms noDrawable=%d gpu/frame(last)=%.2fms gpuAvg=%.2fms batches=%d culled=%d inst=%d groups=%d cachedGroups=%d passes=%d",
                     trace.frames, now - trace.start, trace.split.wait / n, trace.split.encode / n, trace.split.schedule / n,
                     trace.cpu / n, isAsync ? "render" : "main", trace.wall / n, trace.missed, painter.lastGPUMs,
                     painter.gpuMsTotal / Double(max(1, painter.framesCompleted)), st.batchesDrawn, st.batchesCulled,
                     st.instancesDrawn, st.groups, st.groupsCached, st.passes))
        print(String(format: "[HydraMetal] encode split prep=%.2f groups=%.2f root=%.2f (composites+backdrops %.2f) ms/frame",
                     trace.encode.prep / n, trace.encode.groups / n, trace.encode.root / n, trace.encode.backdrop / n))
        trace = Trace()
    }
}

@MainActor
final class HydraMetalView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private let painter: HydraMetalPainter
    let renderer: HydraMetalRenderer
    /// The ladder's capture reads layer contents, not Metal drawables.
    static let captureMode = UserDefaults.standard.bool(forKey: "hydradom.autoCompare")
        || ProcessInfo.processInfo.environment["HYDRADOM_METAL_CAPTURE"] == "1"
    private lazy var captureLayer: CALayer = {
        let l = CALayer()
        l.contentsGravity = .resize
        layer.addSublayer(l)
        return l
    }()
    static let trace = ProcessInfo.processInfo.environment["HYDRADOM_PERF_TRACE"] == "1"
        || ProcessInfo.processInfo.environment["HYDRADOM_DEBUG"] == "1"
    private var offset = CGPoint.zero
    private var capturedOffset = CGPoint(x: -1, y: -1)

    init(painter: HydraMetalPainter) {
        self.painter = painter
        let async = HydraMetalRenderer.asyncEnabled && !Self.captureMode
        renderer = HydraMetalRenderer(painter: painter, layer: CAMetalLayer(), async: async)
        super.init(frame: .zero)
        isOpaque = true
        isUserInteractionEnabled = false   // taps belong to the host (hit regions)
        metalLayer.device = painter.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = false  // blend modes copy the backdrop out of the drawable
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        // capture runs: in step with the host moving the view; async: never waits on main
        metalLayer.presentsWithTransaction = !async
        metalLayer.maximumDrawableCount = 3
        renderer.attach(metalLayer)
        renderer.onNeedsDraw = { [weak self] in self?.setNeedsDraw() }
        if Self.captureMode { painter.textures.synchronousUploads = true }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Device pixels per CSS px: the screen scale times the page scale (Desktop view mode shows the
    /// page zoomed out; the host gives this view the page scale as a layer transform, so its bounds stay
    /// in CSS px and the drawable stays at screen resolution).
    private var scale: CGFloat { (window?.screen.scale ?? UIScreen.main.scale) * pageScale }
    var pageScale: CGFloat = 1 {
        didSet {
            guard pageScale != oldValue else { return }
            syncSurface()
        }
    }

    /// `<video>` holes (`HydraVideoOverlay.swift`): no opaque layer background behind the drawable,
    /// or the holes show the canvas colour instead of the players under the view.
    var showsVideoHoles = false {
        didSet {
            guard showsVideoHoles != oldValue else { return }
            isOpaque = !showsVideoHoles
            layer.isOpaque = !showsVideoHoles
            if showsVideoHoles { backgroundColor = .clear } else { backgroundColor = lastCanvas }
        }
    }
    private var lastCanvas: UIColor?

    func present(_ list: HydraDisplayList, resources: HydraResources) {
        lastCanvas = UIColor(red: CGFloat(list.canvasColor.r), green: CGFloat(list.canvasColor.g),
                             blue: CGFloat(list.canvasColor.b), alpha: 1)
        backgroundColor = showsVideoHoles ? .clear : lastCanvas
        renderer.present(list, resources: resources)
    }

    func scroll(to documentOffset: CGPoint) {
        offset = documentOffset
        // the capture layer is refreshed by the next `flush` (a capture lays out first)
        if Self.captureMode, !captureLayer.isHidden, documentOffset != capturedOffset { captureLayer.isHidden = true }
        renderer.setOffset(documentOffset)
    }

    /// Capture runs: one draw per run-loop turn, just before Core Animation commits that
    /// turn's transaction (the one that moves this view).
    private var drawObserver: CFRunLoopObserver?
    private func setNeedsDraw() {
        guard !renderer.isAsync, drawObserver == nil else { return }
        // CA's commit observer runs at order 2 000 000; draw just before it
        let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue,
                                                     false, 1_999_000) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let o = self.drawObserver { CFRunLoopRemoveObserver(CFRunLoopGetMain(), o, .commonModes) }
                self.drawObserver = nil
                self.renderer.drawIfNeeded()
            }
        }
        drawObserver = obs
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
    }

    func flush() {
        guard !renderer.isAsync else { renderer.requestDraw(); return }
        renderer.drawIfNeeded()
        if Self.captureMode { captureNow() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncSurface()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncSurface()
    }

    private func syncSurface() {
        let px = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if px.width > 0, px.height > 0, metalLayer.drawableSize != px {
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = px
        }
        renderer.setSurface(drawableSize: px, scale: scale, visible: window != nil && bounds.width > 0 && bounds.height > 0)
    }

    /// The frame, rendered offscreen, as plain layer contents (what `layer.render(in:)` sees).
    private func captureNow() {
        guard let scene = renderer.currentScene(), bounds.width > 0 else { return }
        let w = Int((bounds.width * scale).rounded()), h = Int((bounds.height * scale).rounded())
        let inputs = renderer.snapshotInputs()
        guard let img = painter.snapshot(renderer.frame(for: scene, offset: inputs.offset, scrollers: inputs.scrollers,
                                                        scale: scale), width: w, height: h) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        captureLayer.frame = bounds
        captureLayer.contents = img
        captureLayer.contentsScale = scale
        captureLayer.isHidden = false
        capturedOffset = offset
        CATransaction.commit()
    }
}

/// `HYDRADOM_SCROLL_TRACE=1`: scroll pacing of the Metal page view — offsets the scroll view
/// posted vs frames presented, latency from the offset change on main to the drawable's
/// on-glass time (`presentedHandler`), and presented-interval gaps. One line per second.
nonisolated final class HydraScrollTrace: @unchecked Sendable {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_SCROLL_TRACE"] == "1"
    static let shared = HydraScrollTrace()
    private let lock = NSLock()
    private var sets = 0, presents = 0, dropped = 0
    private var latencies: [Double] = []
    private var intervals: [Double] = []
    private var lastPresent: CFTimeInterval = 0
    private var windowStart = CACurrentMediaTime()

    func offsetSet() {
        lock.lock(); sets += 1; lock.unlock()
        flushIfDue()
    }

    func presented(at t: CFTimeInterval, offsetSetAt: CFTimeInterval) {
        lock.lock()
        if t <= 0 { dropped += 1 } else {
            presents += 1
            latencies.append((t - offsetSetAt) * 1000)
            if lastPresent > 0, t - lastPresent < 0.25 { intervals.append((t - lastPresent) * 1000) }
            lastPresent = t
        }
        lock.unlock()
    }

    private func flushIfDue() {
        lock.lock()
        let now = CACurrentMediaTime()
        guard now - windowStart >= 1 else { lock.unlock(); return }
        let l = latencies.sorted(), iv = intervals.sorted()
        let line = String(format: "[HydraScroll] %.1fs offsets=%d presented=%d notShown=%d latency p50=%.1f p90=%.1f max=%.1f ms interval p50=%.1f p90=%.1f max=%.1f ms gaps>1.5x=%d",
                          now - windowStart, sets, presents, dropped, Self.pct(l, 0.5), Self.pct(l, 0.9), l.last ?? 0,
                          Self.pct(iv, 0.5), Self.pct(iv, 0.9), iv.last ?? 0,
                          iv.filter { $0 > 1.5 * max(1, Self.pct(iv, 0.5)) }.count)
        sets = 0; presents = 0; dropped = 0; latencies.removeAll(); intervals.removeAll(); windowStart = now
        lock.unlock()
        print(line); fflush(stdout)
    }

    private static func pct(_ a: [Double], _ q: Double) -> Double { a.isEmpty ? 0 : a[min(a.count - 1, Int(Double(a.count) * q))] }
}
