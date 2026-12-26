// CanvasElementView.swift
//
// <canvas> 2D (HTML §4.12.5, rendering §15.4.1)
//
//   CanvasBitmapStore   one per process: HNode -> CanvasSurface registry, the command
//                       executor behind `__rnCanvas(el, op, …)` (both engines), the pattern
//                       table, and the push of fresh bitmaps to the views on screen.
//   CanvasSurface       one per canvas element: a 1x RGBA (premultiplied, sRGB) CGBitmap of
//                       `width` x `height` attribute pixels, the drawing state stack
//                       (transform, styles, line/text/shadow/compositing state; the clip
//                       lives in the CG gstate), the current default path in *bitmap*
//                       coordinates (canvas path points are transformed when they are
//                       added) and the executor of one decoded command.
//   CanvasElementView   what a rendered <canvas> paints: the bitmap, scaled to the content
//                       box like WebKit (1 bitmap px -> CSS px x (box / bitmap)), placed by
//                       `object-fit` / `object-position`.
//
// The JS side (`ScriptEngine.canvasElementPolyfill`) owns the IDL surface and the cheap state (property getters, the
// transform mirror, the save/restore stack for the getters) and batches every drawing call into ONE command string per
// microtask: tokens separated by U+001F, `@ <obj>` switches the target canvas, objects that cannot travel in a string
// (source images, ImageData bytes) go in a side list. Synchronous reads (getImageData, toDataURL, isPointInPath,
// createPattern) flush the batch first. Changing the `width`/`height` attributes gives the canvas a fresh (cleared)
// surface.

#if canImport(UIKit)
import UIKit
import CoreText
#if !os(watchOS)   // Apple Watch target: no AVAssetImageGenerator (canvas on the watch)
import AVFoundation
#endif

// MARK: - Store

@MainActor
final class CanvasBitmapStore {

    static let shared = CanvasBitmapStore()

    /// `HYDRADOM_CANVAS_DEBUG=1` prints every flush as `[Canvas] …`.
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_DEBUG"] == "1"
    /// `HYDRADOM_PERF_TRACE=1 HYDRADOM_CANVAS_PROFILE=1`: time per command (`canvas.op.<op>` counters).
    static let profileOps = PerfTrace.enabled && ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_PROFILE"] == "1"

    /// WebKit iOS refuses canvases above 4096 x 4096 device pixels of area (16 777 216);
    /// such a canvas keeps its box but draws nothing and serialises to "data:,".
    static let maxArea = 16_777_216

    /// Page base URL for `drawImage(img)` / `createPattern(img)` sources (set by the JS engine).
    var baseURL: URL?

    private var surfaces: [UUID: CanvasSurface] = [:]
    private var views: [UUID: [WeakCanvasView]] = [:]
    private var dirty: Set<UUID> = []
    private var pushScheduled = false

    private var patterns: [Int: CanvasPatternImage] = [:]
    private var patternOrder: [Int] = []
    private var nextPatternID = 1
    private static let maxPatterns = 256

    /// Images decoded here (file: / data: sources not yet in the renderer's cache).
    private let imageCache = NSCache<NSString, CanvasImageBox>()
    /// HTML §4.8.4.3: an `<img>` keeps its image data while it lives. The pixels a canvas may draw from an element (a
    /// detached `new Image()` once loaded, a document `<img>` once drawn) are held per element, not only in the
    /// renderer's byte-budgeted decoded cache: a page's court background (`new Image()`, 800x454) was evicted there by
    /// a dozen 1024² team logos before its first `drawImage`, which then drew nothing every frame. Weak keys: the
    /// pixels go with the element. `HYDRADOM_CANVAS_ELEMENT_IMAGES=0`
    /// = the old cache-only lookup (A/B).
    private struct ElementImageEntry { @HWeakRef var node: HNode?; let image: CanvasElementImage }
    private var elementImages: [HNodeKey: ElementImageEntry] = [:]
    /// The pixels held for `node` (an entry whose element is gone, or another element at a reused key, misses).
    /// Whether an element image is held under this node key (no tree read: a caller on main filters with it before it
    /// reads the node, whose liveness check takes Just's tree lock).
    func holdsElementImage(key: HNodeKey) -> Bool { elementImages[key] != nil }
    private func heldElementImage(_ node: HNode) -> CanvasElementImage? {
        guard let entry = elementImages[node.hkey], entry.node == node else { return nil }
        return entry.image
    }
    /// Holds `image` for `node`; entries of elements that are gone are dropped first (the weak-key table did that itself).
    private func holdElementImage(_ image: CanvasElementImage, for node: HNode) {
        for (key, entry) in elementImages where entry.node == nil { elementImages[key] = nil }
        elementImages[node.hkey] = ElementImageEntry(node: node, image: image)
    }
    private var elementLoads: Set<String> = []
    nonisolated static let elementImagesEnabled = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_ELEMENT_IMAGES"] != "0"
    #if !os(watchOS)
    private var videoGenerators: [String: AVAssetImageGenerator] = [:]
    #endif

    /// The executor used when a command's target is missing (keeps the token stream aligned).
    private let sink = CanvasSurface(node: nil, width: 0, height: 0)

    private init() {
        imageCache.countLimit = 64
        CanvasPresentGate.commit = { CanvasBitmapStore.shared.commitFrames() }
    }

    // MARK: Surfaces

    /// HTML §4.12.5: the bitmap is `width` x `height` attribute pixels, parsed as
    /// non-negative integers (default 300 x 150 when absent or unparsable).
    nonisolated static func bitmapSize(of node: HNode) -> (Int, Int) {
        func parse(_ raw: String?, _ fallback: Int) -> Int {
            guard let raw else { return fallback }
            var scalars = Substring(raw).unicodeScalars.drop(while: {
                $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\u{0C}" || $0 == "\r"
            })
            if scalars.first == "+" { scalars = scalars.dropFirst() }
            var value = 0, digits = 0
            for s in scalars {
                guard s.value >= 48, s.value <= 57 else { break }
                value = min(value * 10 + Int(s.value - 48), 1 << 30)
                digits += 1
            }
            return digits > 0 ? value : fallback
        }
        return (parse(node.attributes["width"], 300), parse(node.attributes["height"], 150))
    }

    /// The canvas's surface at its current attribute size; a size change replaces it
    /// with a fresh (transparent, default-state) one.
    func surface(for node: HNode) -> CanvasSurface {
        let (w, h) = Self.bitmapSize(of: node)
        if let s = surfaces[node.id], s.width == w, s.height == h { return s }
        let s = CanvasSurface(node: node, width: w, height: h)
        surfaces[node.id] = s
        if nodeRefs[node.id]?.node != node { nodeRefs[node.id] = WeakNode(node) }
        pruneSurfaces()
        markDrawn(node.id)
        return s
    }

    /// The bitmap a view should show (UIKit `CanvasElementView`, HydraDOM), without
    /// allocating one for a canvas nothing drew on.
    ///
    /// Per-frame repaint fix: between a bitmap reset (`canvas.width = …`, a size change, `reset()`) and the next draw,
    /// this hands out the last frame the canvas showed for up to `holdSeconds`, then the cleared bitmap. A page that
    /// re-assigns the canvas size before redrawing on a later task (a page re-creates its court renderer, which resets
    /// the canvas, on every React render) flickered between blank and drawn whenever a push or a page rebuild landed in
    /// that window. Script reads (`getImageData`, `toDataURL`, `drawImage(canvas)`) always see the real bitmap.
    /// `HYDRADOM_CANVAS_HOLD_FRAME=0` = show the reset bitmap at once (A/B).
    func image(for node: HNode) -> CGImage? {
        let id = node.id
        if let gl = glFrames[id] { return gl }   // a WebGL canvas: its last presented frame
        var current: CGImage?
        var drawn = false
        if CanvasPresentGate.active {
            // Atomic presentation: what the last finished page task left, never the bitmap mid-task.
            if let f = front[id] { current = f.image; drawn = f.drawn }
        } else if let s = surfaces[id] {
            let (w, h) = Self.bitmapSize(of: node)
            if s.width == w, s.height == h {
                current = s.snapshot()
                drawn = s.hasDrawn
            } else {
                surfaces[id] = nil
            }
        }
        guard Self.holdLastFrame else { return current }
        if drawn, let current {
            presented[id] = current
            clearedSince[id] = nil
            return current
        }
        guard let last = presented[id] else { return current }
        let now = CACurrentMediaTime()
        let since = clearedSince[id] ?? now
        if now - since < Self.holdSeconds {
            if clearedSince[id] == nil {
                clearedSince[id] = now
                // Show the cleared bitmap if nothing is drawn before the hold ends.
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdSeconds + 0.01) { [weak self] in
                    MainActor.assumeIsolated { self?.markDirty(id) }
                }
            }
            if PerfTrace.enabled { PerfTrace.count("canvas.heldFrame", ms: 0) }
            return last
        }
        presented[id] = nil
        clearedSince[id] = nil
        return current
    }

    /// `HYDRADOM_CANVAS_HOLD_FRAME=0`: a reset canvas shows its cleared bitmap immediately.
    nonisolated static let holdLastFrame = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_HOLD_FRAME"] != "0"
    static let holdSeconds: CFTimeInterval = 0.25
    /// The last drawn frame handed out per canvas, and since when it stands in for a reset bitmap.
    private var presented: [UUID: CGImage] = [:]
    private var clearedSince: [UUID: CFTimeInterval] = [:]

    private func pruneSurfaces() {
        if glFrames.count > 8 {
            for id in Array(glFrames.keys) where nodeRefs[id]?.node == nil { glFrames[id] = nil }
        }
        guard surfaces.count > 8 else { return }
        for (id, s) in surfaces where s.node == nil {
            surfaces[id] = nil; views[id] = nil; presented[id] = nil; clearedSince[id] = nil; front[id] = nil; pendingCommit.remove(id)
        }
        if front.count > 16 { for id in Array(front.keys) where nodeRefs[id]?.node == nil { front[id] = nil } }
        for (id, ref) in nodeRefs where ref.node == nil { nodeRefs[id] = nil }
        if presented.count > 16 {
            for id in Array(presented.keys) where surfaces[id] == nil && views[id] == nil { presented[id] = nil; clearedSince[id] = nil }
        }
    }

    // MARK: Views

    func attach(_ view: any CanvasBitmapView, to node: HNode) {
        var list = (views[node.id] ?? []).filter { $0.view != nil && $0.view !== view }
        list.append(WeakCanvasView(view))
        views[node.id] = list
        view.node = node
        let (w, h) = Self.bitmapSize(of: node)
        let img = image(for: node)
        view.setBitmap(img, bitmapSize: img.map { CGSize(width: $0.width, height: $0.height) } ?? CGSize(width: w, height: h))
    }

    // MARK: Frame audit (debug)

    /// `HYDRADOM_CANVAS_FRAME_AUDIT=1`: every frame pushed to the display is checked against the geometry of (a 360 x 600
    /// canvas: 30 px cells, magenta marker drawn last at the bottom right) and `[CanvasAudit] pushed=… partial=…
    /// torn=…` is printed once a second. Other canvases are skipped.
    nonisolated static let frameAudit = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_FRAME_AUDIT"] == "1"
    private var audit = (pushed: 0, partial: 0, torn: 0, since: CFTimeInterval(0))

    private func auditFrame(_ image: CGImage?) {
        guard let image, image.width == 360, image.height == 600,
              let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return }
        let bpr = image.bytesPerRow
        func px(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let o = y * bpr + x * 4
            return (Int(p[o]), Int(p[o + 1]), Int(p[o + 2]))
        }
        func kind(_ c: (Int, Int, Int)) -> Character {
            if c.0 > 180 && c.1 < 90 && c.2 < 90 { return "R" }
            if c.2 > 180 && c.0 < 90 && c.1 < 90 { return "B" }
            if c.0 > 200 && c.2 > 200 && c.1 < 80 { return "M" }
            return "?"
        }
        var kinds: [Character] = []
        for r in 0..<20 { for k in 0..<12 where !(r == 19 && k == 11) { kinds.append(kind(px(k * 30 + 15, r * 30 + 15))) } }
        let marker = kind(px(346, 586))
        audit.pushed += 1
        let reds = kinds.filter { $0 == "R" }.count, blues = kinds.filter { $0 == "B" }.count
        if marker != "M" || reds + blues != kinds.count {
            audit.partial += 1
            if audit.partial <= 2 { print("[CanvasAudit] partial frame, cells=" + String(kinds) + " marker=\(marker)") }
        }
        else if reds > 0 && blues > 0 { audit.torn += 1 }
        let now = CACurrentMediaTime()
        if audit.since == 0 { audit.since = now }
        if now - audit.since >= 1 {
            print("[CanvasAudit] pushed=\(audit.pushed) partial=\(audit.partial) torn=\(audit.torn)")
            audit = (0, 0, 0, now)
        }
    }

    // MARK: Atomic presentation (2026-12-23)
    //
    // HTML "update the rendering": a canvas shows its bitmap as it is after the task that drew it. With page JS
    // on the page thread, main ran each draw hop (JeffJS's per-microtask flush, Just's queued commands) and pushed
    // the bitmap at its next turn, while the page was still inside its rAF callback: the court showed only the
    // floor, or the floor and one player's legs. Now drawing marks the canvas *pending*; views, HydraDOM's builds
    // and patches read `front` — the snapshot taken at `commitFrames()`, which the page thread posts after the job
    // that drew (`CanvasPresentGate.taskEnded`, ordered after that job's draw hops on main's queue). Script reads
    // (`getImageData`, `toDataURL`, `drawImage(canvas)`) keep reading the live bitmap. A canvas drawn by a path with
    // no task end (none known) is committed by the watchdog once no page-side draw happened for 100 ms, or after 1 s. Unthreaded pages (JavaScriptCore, page thread off) push as before: their tasks end before main's
    // next turn. `HYDRADOM_CANVAS_ATOMIC_PRESENT_LEGACY=1` = push the live bitmap (old); `HYDRADOM_CANVAS_PRESENT_DEBUG=1`
    // prints `[CanvasPresent]` once a second (commits, canvases, watchdog commits).
    private struct FrontFrame { var image: CGImage?; var drawn: Bool }
    private var front: [UUID: FrontFrame] = [:]
    private var pendingCommit: Set<UUID> = []
    private var pendingSince: CFTimeInterval = 0
    private var watchdogArmed = false
    private var watchdogDrawSeq = -1
    private var commitStats = (commits: 0, canvases: 0, watchdog: 0, since: CFTimeInterval(0))

    /// Drawing changed the canvas's bitmap: shown at the next commit (gated) or the next push.
    private func markDrawn(_ id: UUID) {
        guard CanvasPresentGate.active else { markDirty(id); return }
        if pendingCommit.isEmpty { pendingSince = CACurrentMediaTime() }
        pendingCommit.insert(id)
        armWatchdog()
    }

    /// End of a page task that drew: every pending canvas presents what it holds now.
    func commitFrames(watchdog: Bool = false) {
        guard !pendingCommit.isEmpty else { return }
        for id in pendingCommit {
            var f = FrontFrame(image: nil, drawn: false)
            if let s = surfaces[id] {
                let size = (s.node ?? nodeRefs[id]?.node).map { Self.bitmapSize(of: $0) }
                if size.map({ $0 == (s.width, s.height) }) ?? true { f = FrontFrame(image: s.snapshot(), drawn: s.hasDrawn) }
            }
            front[id] = f
            markDirty(id)
        }
        if CanvasPresentGate.debug {
            let now = CACurrentMediaTime()
            if commitStats.since == 0 { commitStats.since = now }
            commitStats.commits += 1
            commitStats.canvases += pendingCommit.count
            if watchdog { commitStats.watchdog += 1 }
            if now - commitStats.since >= 1 {
                print("[CanvasPresent] commits=\(commitStats.commits) canvases=\(commitStats.canvases) watchdog=\(commitStats.watchdog) in \(String(format: "%.2f", now - commitStats.since)) s")
                commitStats = (0, 0, 0, now)
            }
        }
        pendingCommit.removeAll()
        pendingSince = 0
    }

    private func armWatchdog() {
        guard !watchdogArmed else { return }
        watchdogArmed = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            MainActor.assumeIsolated { self?.watchdogTick() }
        }
    }

    private func watchdogTick() {
        watchdogArmed = false
        guard !pendingCommit.isEmpty else { watchdogDrawSeq = -1; return }
        let seq = CanvasPresentGate.drawSeq
        if watchdogDrawSeq == seq || CACurrentMediaTime() - pendingSince > 1 {
            watchdogDrawSeq = -1
            commitFrames(watchdog: true)
            return
        }
        watchdogDrawSeq = seq
        armWatchdog()
    }

    private func markDirty(_ id: UUID) {
        dirty.insert(id)
        guard !pushScheduled else { return }
        pushScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.pushDirty() }
        }
    }

    private func pushDirty() {
        let perfStart = PerfTrace.enabled ? CFAbsoluteTimeGetCurrent() : 0
        defer { if PerfTrace.enabled { PerfTrace.count("canvas.push", ms: (CFAbsoluteTimeGetCurrent() - perfStart) * 1000) } }
        pushScheduled = false
        let ids = dirty
        dirty.removeAll()
        if Self.frameAudit {
            for id in ids {
                guard let node = surfaces[id]?.node ?? nodeRefs[id]?.node else { continue }
                auditFrame(image(for: node))
            }
        }
        var changed: [HNode] = []
        for id in ids {
            if !observers.isEmpty, let node = surfaces[id]?.node ?? nodeRefs[id]?.node { changed.append(node) }
            guard let list = views[id] else { continue }
            let live = list.compactMap { $0.view }
            if live.isEmpty { views[id] = nil; continue }
            guard let node = live.first?.node ?? surfaces[id]?.node else { continue }
            let (w, h) = Self.bitmapSize(of: node)
            let img = image(for: node)
            // A held frame (see `image(for:)`) keeps its own size for `object-fit`.
            let size = img.map { CGSize(width: $0.width, height: $0.height) } ?? CGSize(width: w, height: h)
            for v in live { v.setBitmap(img, bitmapSize: size) }
        }
        // HydraDOM paints canvases from the store, not from views: tell it which changed.
        if !changed.isEmpty {
            observers.removeAll { $0.observer == nil }
            for o in observers { o.observer?.canvasBitmapsChanged(changed) }
        }
    }

    /// Per-frame repaint fix: HydraDOM's render view updates the canvas draws of the list it shows when a canvas
    /// presents a new frame (no page rebuild).
    private struct WeakObserver { weak var observer: (any CanvasBitmapObserver)? }
    private var observers: [WeakObserver] = []
    private struct WeakNode { @HWeakRef var node: HNode?; init(_ n: HNode) { node = n } }
    /// The element of every canvas the store has seen (a reset drops its surface).
    private var nodeRefs: [UUID: WeakNode] = [:]

    // MARK: WebGL frames

    /// The last frame each WebGL canvas presented (`renderengine/WebGL/`): what views, HydraDOM and
    /// 2D `drawImage(glCanvas)` show. Premultiplied RGBA8, top row first; HydraDOM's Metal backend
    /// draws the frame's texture directly (`WebGLFrameRegistry`).
    private var glFrames: [UUID: CGImage] = [:]

    func presentGLFrame(_ image: CGImage, for node: HNode) {
        glFrames[node.id] = image
        if nodeRefs[node.id]?.node != node { nodeRefs[node.id] = WeakNode(node) }
        pruneSurfaces()
        markDirty(node.id)
    }

    /// The pixels texImage2D(source) uploads: the decoded image as is (no prepared copy), a 2D
    /// canvas's bitmap, a WebGL canvas's frame, a video's current frame.
    func webGLSourceImage(_ node: HNode) -> CGImage? {
        switch node.tagName?.lowercased() {
        case "img", "image": return imageElementSource(node)?.image
        default: return sourceImage(node)?.image
        }
    }

    func addObserver(_ observer: any CanvasBitmapObserver) {
        observers.removeAll { $0.observer == nil || $0.observer === observer }
        observers.append(WeakObserver(observer: observer))
    }

    // MARK: Bridge entry

    /// `__rnCanvas(el, op, …)` from either engine.
    func perform(_ op: String, node: HNode?, args: [CanvasBridgeValue]) -> CanvasBridgeValue {
        switch op {
        case "flush":
            guard case .string(let commands)? = args.first else { return .none }
            var objs: [CanvasBridgeValue] = []
            if args.count > 1, case .list(let l) = args[1] { objs = l }
            run(commands, objs: objs)
            return .none
        case "reset":
            guard let node else { return .none }
            surfaces[node.id] = nil
            if nodeRefs[node.id] == nil { nodeRefs[node.id] = WeakNode(node) }
            markDrawn(node.id)
            return .none
        case "color":
            guard case .string(let s)? = args.first else { return .string("") }
            return .string(CanvasColor.normalized(s) ?? "")
        case "font":
            guard case .string(let s)? = args.first else { return .string("") }
            return .string(CanvasFont.parse(s)?.serialized ?? "")
        case "measureText":
            return .string(measureText(args))
        case "fillText", "strokeText":
            guard let node, args.count >= 3, let text = args[0].string,
                  let x = args[1].number, let y = args[2].number, x.isFinite, y.isFinite else { return .none }
            let width = args.count > 3 ? args[3].number.map { CGFloat($0) } : nil
            if let width, !(width.isFinite && width > 0) { return .none }
            surface(for: node).drawText(text, x: CGFloat(x), y: CGFloat(y), maxWidth: width, stroke: op == "strokeText")
            markDrawn(node.id)
            return .none
        case "getImageData":
            guard let node else { return .none }
            let n = args.map { v -> Int in
                let d = v.number ?? 0
                return d.isFinite && abs(d) < 1e9 ? Int(d) : 0
            }
            guard n.count >= 4 else { return .none }
            return .bytes(surface(for: node).imageData(x: n[0], y: n[1], w: n[2], h: n[3]))
        case "toDataURL":
            guard let node else { return .string("data:,") }
            let type = args.first?.string ?? "image/png"
            let quality = args.count > 1 ? args[1].number : nil
            return .string(surface(for: node).dataURL(type: type, quality: quality))
        case "isPointInPath", "isPointInStroke":
            guard let node, args.count >= 3 else { return .number(0) }
            let s = surface(for: node)
            let x = args[0].number ?? .nan, y = args[1].number ?? .nan
            let rule = args[2].string ?? "nonzero"
            let pathTokens = args.count > 3 ? (args[3].string ?? "") : ""
            let hit = s.hitTest(x: x, y: y, rule: rule, pathTokens: pathTokens, stroke: op == "isPointInStroke", store: self)
            return .number(hit ? 1 : 0)
        case "createPattern":
            guard args.count >= 2, case .node(let src) = args[0] else { return .number(-1) }
            guard let img = sourceImage(src) else { return .number(-1) }
            let rep = args[1].string ?? "repeat"
            return .number(Double(registerPattern(CanvasPatternImage(image: img.image, size: img.size, repetition: rep))))
        default:
            return .none
        }
    }

    // MARK: Command stream

    private func run(_ commands: String, objs: [CanvasBridgeValue]) {
        let perfStart = PerfTrace.enabled ? CFAbsoluteTimeGetCurrent() : 0
        defer { if PerfTrace.enabled { PerfTrace.count("canvas.flush", ms: (CFAbsoluteTimeGetCurrent() - perfStart) * 1000) } }
        var reader = CanvasTokenReader(commands)
        var target: CanvasSurface = sink
        var count = 0
        while let op = reader.next() {
            if op == "@" {
                let index = reader.int()
                if index >= 0, index < objs.count, case .node(let n) = objs[index] {
                    target = surface(for: n)
                    markDrawn(n.id)
                } else {
                    target = sink
                }
                continue
            }
            if Self.profileOps {
                let t0 = CFAbsoluteTimeGetCurrent()
                target.execute(op, &reader, objs: objs, store: self)
                PerfTrace.count("canvas.op." + op, ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000)
            } else {
                target.execute(op, &reader, objs: objs, store: self)
            }
            count += 1
        }
        if Self.debug { print("[Canvas] flush ops=\(count) bytes=\(commands.utf8.count) objs=\(objs.count)") }
    }

    // MARK: Patterns

    func registerPattern(_ p: CanvasPatternImage) -> Int {
        let id = nextPatternID
        nextPatternID += 1
        patterns[id] = p
        patternOrder.append(id)
        if patternOrder.count > Self.maxPatterns {
            let old = patternOrder.removeFirst()
            patterns[old] = nil
        }
        return id
    }

    func pattern(_ id: Int) -> CanvasPatternImage? { patterns[id] }

    // MARK: Image sources

    /// A drawable source: `<img>` (decoded), `<canvas>` (its bitmap) or `<video>` (the
    /// current frame). `size` is the source's natural size in CSS px — the coordinate
    /// space of `drawImage`'s source rectangle.
    func sourceImage(_ node: HNode, base: URL? = nil) -> (image: CGImage, size: CGSize)? {
        switch node.tagName?.lowercased() {
        case "canvas":
            if let gl = glFrames[node.id] { return (gl, CGSize(width: gl.width, height: gl.height)) }
            let s = surface(for: node)
            guard let img = s.snapshot() else { return nil }
            return (img, CGSize(width: s.width, height: s.height))
        case "img", "image":
            return imageElementSource(node, base: base).map { (preparedSource($0.image), $0.size) }
        case "video":
            return videoFrame(node)
        default:
            return nil
        }
    }

    /// Native Just drawing uses the same rasterisation and geometry as the existing canvas command stream.
    func drawImage(_ source: HNode, in canvas: HNode, coordinates: [Double], base: URL?) -> Bool {
        guard let bitmap = sourceImage(source, base: base) else { return false }
        surface(for: canvas).drawImage(bitmap.image, natural: bitmap.size, args: coordinates.map { CGFloat($0) },
                                      store: source.tagName == "canvas" ? nil : self)
        markDrawn(canvas.id)
        return true
    }

    /// Per-frame repaint fix: `<img>` sources resampled to the device size they are drawn at, made on the second draw
    /// at that size (one-off sizes are drawn directly) and kept in the prepared-source budget.
    /// `HYDRADOM_CANVAS_SCALED_SOURCES=0` = off (A/B).
    static let scaledSourcesEnabled = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_SCALED_SOURCES"] != "0"
    private struct ScaledKey: Hashable { let source: ObjectIdentifier; let w: Int; let h: Int }
    private var scaledSources: [ScaledKey: (source: CGImage, image: CGImage)] = [:]
    private var scaledOrder: [ScaledKey] = []
    private var scaledBytes = 0
    private var scaledSeen: Set<ScaledKey> = []

    func scaledSource(_ image: CGImage, width w: Int, height h: Int) -> CGImage? {
        guard Self.scaledSourcesEnabled, w > 0, h > 0, w <= 4096, h <= 4096,
              w != image.width || h != image.height else { return nil }
        let key = ScaledKey(source: ObjectIdentifier(image), w: w, h: h)
        if let hit = scaledSources[key], hit.source === image { return hit.image }
        // Only sizes drawn more than once (an animation's per-frame sizes are not cached).
        guard scaledSeen.contains(key) else {
            if scaledSeen.count > 512 { scaledSeen.removeAll() }
            scaledSeen.insert(key)
            return nil
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { return nil }
        scaledSources[key] = (image, out)
        scaledOrder.append(key)
        scaledBytes += w * h * 4
        while scaledBytes > Self.preparedBudgetBytes, scaledOrder.count > 1 {
            let old = scaledOrder.removeFirst()
            if let e = scaledSources.removeValue(forKey: old) { scaledBytes -= e.image.width * e.image.height * 4 }
        }
        if PerfTrace.enabled { PerfTrace.count("canvas.scaleSource", ms: 0) }
        return out
    }

    /// `HYDRADOM_CANVAS_PREPARED_SOURCES=0`: draw decoded `<img>` sources as they come (A/B).
    static let preparedSourcesEnabled = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_PREPARED_SOURCES"] != "0"
    private var preparedSources: [ObjectIdentifier: (source: CGImage, image: CGImage, bytes: Int)] = [:]
    private var preparedOrder: [ObjectIdentifier] = []
    private var preparedBytes = 0
    private static let preparedBudgetBytes = 24 << 20

    /// Per-frame repaint fix: an `<img>` source redrawn into a bitmap in the canvas's own format (8-bit premultiplied
    /// RGBA, sRGB) once, kept while the decoded image is the same object. Drawing the decoded image itself paid its
    /// decode / colour conversion on every `drawImage`: a page draws a court and two logos per frame on each canvas —
    /// 2.7 ms per call in an optimised build, ~90 % of the canvas raster time.
    private func preparedSource(_ image: CGImage) -> CGImage {
        guard Self.preparedSourcesEnabled else { return image }
        let key = ObjectIdentifier(image)
        if let hit = preparedSources[key], hit.source === image {
            if let i = preparedOrder.lastIndex(of: key), i != preparedOrder.count - 1 {
                preparedOrder.remove(at: i)
                preparedOrder.append(key)
            }
            return hit.image
        }
        let w = image.width, h = image.height, bytes = w * h * 4
        guard w > 0, h > 0, bytes <= Self.preparedBudgetBytes / 2,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return image }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { return image }
        if preparedSources[key] != nil, let i = preparedOrder.firstIndex(of: key) {
            preparedBytes -= preparedSources[key]?.bytes ?? 0
            preparedOrder.remove(at: i)
        }
        preparedSources[key] = (image, out, bytes)
        preparedOrder.append(key)
        preparedBytes += bytes
        while preparedBytes > Self.preparedBudgetBytes, preparedOrder.count > 1 {
            let old = preparedOrder.removeFirst()
            preparedBytes -= preparedSources.removeValue(forKey: old)?.bytes ?? 0
        }
        if PerfTrace.enabled { PerfTrace.count("canvas.prepareSource", ms: 0) }
        return out
    }

    func imageSourceURL(_ node: HNode, base: URL? = nil) -> URL? {
        let raw = node.attributes["__currentsrc"].flatMap { $0.isEmpty ? nil : $0 } ?? node.attributes["src"] ??
            (node.tagName == "image" ? (node.attributes["href"] ?? node.attributes["xlink:href"]) : nil)
        guard let raw, !raw.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        if raw.lowercased().hasPrefix("data:") {
            return URL(string: raw) ?? URL(string: raw.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "")
        }
        return URL(string: raw.trimmingCharacters(in: .whitespaces), relativeTo: base ?? baseURL)?.absoluteURL
    }

    private func imageElementSource(_ node: HNode, base: URL? = nil) -> (image: CGImage, size: CGSize)? {
        guard let url = imageSourceURL(node, base: base) else { return nil }
        let source = RenderImagePipeline.Source(url, node: node)
        if Self.elementImagesEnabled, let held = heldElementImage(node), held.url == source.cacheID {
            return (held.image, elementPointSize(node, held.image, held.size))
        }
        var cg: CGImage?
        var pointSize = CGSize.zero
        if let hit = RenderImagePipeline.cached(source: source) {
            cg = hit.image.cgImage
            pointSize = hit.intrinsicSize
        } else if let box = imageCache.object(forKey: source.cacheID as NSString) {
            cg = box.image
            pointSize = box.size
        } else {
            var data: Data?
            if url.isFileURL { data = try? Data(contentsOf: url) }
            else if url.scheme?.lowercased() == "data" { data = RenderImagePipeline.decodeDataURL(url.absoluteString) }
            // The computed image type (`ResourceMIMEType`): an SVG resource is only drawn
            // once the pipeline has rasterised it (the cache hit above); bytes of any other
            // type decode as a raster or not at all — never sniffed as SVG.
            if ResourceMIMEType.imageKind(for: url) == .svg { data = nil }
            if let data, let ui = RenderImagePipeline.decodeRaster(data), let c = ui.cgImage {
                cg = c
                pointSize = ui.size
                imageCache.setObject(CanvasImageBox(image: c, size: ui.size), forKey: source.cacheID as NSString)
            }
        }
        guard let image = cg else {
            // Not decoded anywhere (evicted, or a document `<img>` the renderer has not
            // painted): load it for the element; the page's next draw gets it.
            if Self.elementImagesEnabled, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                retainElementImage(node, url: url)
            }
            return nil
        }
        if Self.elementImagesEnabled {
            holdElementImage(CanvasElementImage(url: source.cacheID, image: image, size: pointSize), for: node)
        }
        return (image, elementPointSize(node, image, pointSize))
    }

    /// The density-corrected natural size the layout uses, when the renderer stamped it.
    private func elementPointSize(_ node: HNode, _ image: CGImage, _ size: CGSize) -> CGSize {
        func attr(_ k: String) -> CGFloat? { node.attributes[k].flatMap { Double($0) }.map { CGFloat($0) } }
        if let w = attr("__intrinsicwidth"), let h = attr("__intrinsicheight"), w > 0, h > 0 {
            return CGSize(width: w, height: h)
        }
        if size.width <= 0 || size.height <= 0 { return CGSize(width: image.width, height: image.height) }
        return size
    }

    /// Fetch + decode `url` for `node` (full size, outside the shared decoded caches) and
    /// hold it for the element.
    private func retainElementImage(_ node: HNode, url: URL, decode: Bool = false, completion: ((CGSize?) -> Void)? = nil) {
        let source = RenderImagePipeline.Source(url, node: node)
        let key = source.cacheID
        if let held = heldElementImage(node), held.url == key, !decode || held.isDecoded {
            completion?(held.size)
            return
        }
        // A HydraDOM page's network policy (`setNetworkPolicy(_:document:)`): a refused image is a broken one.
        if refusesNetwork(url, for: node) { completion?(nil); return }
        let scale = UIScreen.main.scale
        let first = elementLoads.insert(key).inserted
        // A draw that missed asks every frame: one load per URL at a time (the pipeline
        // coalesces the decode too); an explicit load (`completion`) always runs.
        guard first || completion != nil else { return }
        let nodeRef = HWeakRef(wrappedValue: node)
        Task { @MainActor [weak self] in
            let loaded = await RenderImagePipeline.shared.load(source: source, targetSize: nil, scale: scale, cacheDecoded: false)
            var image = loaded?.image.cgImage
            #if !os(watchOS)
            if decode, let loaded { image = await loaded.image.byPreparingForDisplay()?.cgImage }
            #endif
            guard let self else { completion?(nil); return }
            if first { self.elementLoads.remove(key) }
            // Keyed by URL: a later `src` makes the lookup miss (`held.url`), never draws this.
            if let node = nodeRef.wrappedValue, let loaded, let image {
                self.holdElementImage(CanvasElementImage(url: key, image: image, size: loaded.intrinsicSize,
                                                         isDecoded: decode), for: node)
            }
            completion?(decode && image == nil ? nil : loaded?.intrinsicSize)
        }
    }

    /// An explicitly prepared bitmap for this element's current request.
    func preparedImage(for node: HNode, url: URL) -> CanvasElementImage? {
        guard let held = heldElementImage(node), held.isDecoded,
              held.url == RenderImagePipeline.Source(url, node: node).cacheID else { return nil }
        return held
    }

    private func videoFrame(_ node: HNode) -> (image: CGImage, size: CGSize)? {
        #if os(watchOS)
        return nil   // no video on the watch (its MediaElementCenter never reaches readyState 2)
        #else
        let center = MediaElementCenter.shared
        guard case .number(let ready) = center.perform("readyState", node: node, number: nil, string: nil),
              ready >= 2,
              case .string(let src) = center.perform("currentSrc", node: node, number: nil, string: nil),
              let url = URL(string: src) else { return nil }
        var time = 0.0
        if case .number(let t) = center.perform("currentTime", node: node, number: nil, string: nil) { time = t }
        let gen: AVAssetImageGenerator
        if let g = videoGenerators[src] { gen = g } else {
            gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
            gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
            if videoGenerators.count > 4 { videoGenerators.removeAll() }
            videoGenerators[src] = gen
        }
        guard let frame = try? gen.copyCGImage(at: CMTime(seconds: time, preferredTimescale: 600), actualTime: nil) else { return nil }
        var size = CGSize(width: frame.width, height: frame.height)
        if case .number(let vw) = center.perform("videoWidth", node: node, number: nil, string: nil),
           case .number(let vh) = center.perform("videoHeight", node: node, number: nil, string: nil), vw > 0, vh > 0 {
            size = CGSize(width: vw, height: vh)
        }
        return (frame, size)
        #endif
    }

    /// Fetch + decode an image for a detached `<img>` (`new Image()`); the raster lands in
    /// the renderer's decoded-image cache, so `drawImage` finds it. `nil` = network error or
    /// undecodable.
    func loadImage(url: URL, for node: HNode? = nil, decode: Bool = false, completion: @escaping (CGSize?) -> Void) {
        if let node, Self.elementImagesEnabled || decode {
            retainElementImage(node, url: url, decode: decode, completion: completion)
            return
        }
        let scale = UIScreen.main.scale
        let source = RenderImagePipeline.Source(url, node: node)
        Task { @MainActor in
            let loaded = await RenderImagePipeline.shared.load(source: source, targetSize: nil, scale: scale)
            completion(loaded?.intrinsicSize)
        }
    }

    // MARK: Text metrics

    /// "width,abLeft,abRight,fontAscent,fontDescent,abAscent,abDescent,emAscent,emDescent,hanging,alphabetic,ideographic"
    private func measureText(_ args: [CanvasBridgeValue]) -> String {
        let text = args.first?.string ?? ""
        let font = CanvasFont.parse(args.count > 1 ? (args[1].string ?? "") : "") ?? CanvasFont.default
        let align = args.count > 2 ? (args[2].string ?? "start") : "start"
        let baseline = args.count > 3 ? (args[3].string ?? "alphabetic") : "alphabetic"
        let direction = args.count > 4 ? (args[4].string ?? "ltr") : "ltr"
        let t = CanvasText.layout(text, font: font)
        let dx = CanvasText.alignOffset(width: t.width, align: align, direction: direction)
        let dy = CanvasText.baselineOffset(font: font, baseline: baseline)
        // `dy` moves the alphabetic baseline down from the textBaseline line.
        let values: [CGFloat] = [
            t.width,
            dx - t.ink.minX,
            t.ink.maxX - dx,
            font.ascent - dy,
            font.descent + dy,
            t.ink.maxY - dy,
            -t.ink.minY + dy,
            font.emAscent - dy,
            font.emDescent + dy,
            font.ascent * 0.8 - dy,
            -dy,
            -font.descent - dy
        ]
        return values.map { CanvasFormat.number($0) }.joined(separator: ",")
    }
}

/// Per-frame repaint fix: notified (main actor, once per run-loop push) with the canvases whose shown bitmap changed —
/// HydraDOM's render view, which has no `CanvasElementView`s. A value crossing the canvas / image bridge (the page
/// engine's canvas bridge -> `CanvasBitmapStore.perform`)
nonisolated enum CanvasBridgeValue {
    case none
    case number(Double)
    case string(String)
    case bytes([UInt8])
    case node(HNode)
    case list([CanvasBridgeValue])
}

@MainActor protocol CanvasBitmapObserver: AnyObject {
    func canvasBitmapsChanged(_ nodes: [HNode])
}

/// A view that shows one canvas's bitmap (the UIKit renderer's `CanvasElementView`; HydraDOM paints
/// canvases from the store instead and registers as a `CanvasBitmapObserver`).
@MainActor protocol CanvasBitmapView: AnyObject {
    var node: HNode? { get set }
    func setBitmap(_ image: CGImage?, bitmapSize: CGSize)
}

private struct WeakCanvasView {
    weak var view: (any CanvasBitmapView)?
    init(_ v: any CanvasBitmapView) { view = v }
}

/// A canvas source's pixels held for its `<img>` (`CanvasBitmapStore.elementImages`).
final class CanvasElementImage: NSObject {
    let url: String
    let image: CGImage
    let size: CGSize
    let isDecoded: Bool
    init(url: String, image: CGImage, size: CGSize, isDecoded: Bool = false) {
        self.url = url; self.image = image; self.size = size; self.isDecoded = isDecoded
    }
}

final class CanvasImageBox: NSObject {
    let image: CGImage
    let size: CGSize
    init(image: CGImage, size: CGSize) { self.image = image; self.size = size }
}

struct CanvasPatternImage {
    let image: CGImage
    let size: CGSize
    let repetition: String
}

extension CanvasBridgeValue {
    var number: Double? {
        switch self {
        case .number(let d): return d
        case .string(let s): return Double(s)
        default: return nil
        }
    }
    var string: String? {
        switch self {
        case .string(let s): return s
        case .number(let d): return CanvasFormat.number(CGFloat(d))
        default: return nil
        }
    }
}

extension CGAffineTransform {
    /// a·d − b·c; 0 means the transform is not invertible.
    var determinant: CGFloat { a * d - b * c }
}

// MARK: - Token reader

struct CanvasTokenReader {
    private let tokens: [Substring]
    private var index = 0

    init(_ s: String) {
        tokens = s.isEmpty ? [] : s.split(separator: "\u{1F}", omittingEmptySubsequences: false)
    }

    mutating func next() -> Substring? {
        guard index < tokens.count else { return nil }
        defer { index += 1 }
        return tokens[index]
    }
    mutating func num() -> CGFloat {
        guard let t = next() else { return .nan }
        return Double(t).map { CGFloat($0) } ?? .nan
    }
    mutating func int() -> Int {
        let v = num()
        return v.isFinite && abs(v) < 1e15 ? Int(v) : -1
    }
    mutating func str() -> String { next().map(String.init) ?? "" }
    /// A token that may be "u" (the argument was not passed).
    mutating func optionalNum() -> CGFloat? {
        guard let t = next() else { return nil }
        if t == "u" { return nil }
        return Double(t).map { CGFloat($0) } ?? .nan
    }
}

// MARK: - Colours

enum CanvasColor {
    private static var cache: [String: CGColor?] = [:]
    static let transparentBlack = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)
    static let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)

    /// CSS Color 4 parse (the style system's parser); `currentColor` is black here
    /// (the canvas element's `color` is not tracked by the bitmap).
    static func parse(_ raw: String) -> CGColor? {
        if let hit = cache[raw] { return hit }
        let v = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var out: CGColor?
        if v == "currentcolor" {
            out = black
        } else if let c = CSSValueParser.parseColorRGBA(v) {
            func clip(_ x: Double) -> CGFloat { x.isNaN ? 0 : CGFloat(max(0, min(1, x))) }
            out = CGColor(srgbRed: clip(c.r), green: clip(c.g), blue: clip(c.b), alpha: clip(c.a))
        }
        if cache.count > 4096 { cache.removeAll() }
        cache[raw] = out
        return out
    }

    /// HTML §4.12.5.1.? "serialization of a color": `#rrggbb` when opaque, else
    /// `rgba(r, g, b, a)`.
    static func normalized(_ raw: String) -> String? {
        guard let c = parse(raw), let comps = c.components, comps.count >= 4 else { return nil }
        let r = Int((comps[0] * 255).rounded()), g = Int((comps[1] * 255).rounded()), b = Int((comps[2] * 255).rounded())
        let a = comps[3]
        if a >= 1 { return String(format: "#%02x%02x%02x", r, g, b) }
        return "rgba(\(r), \(g), \(b), \(alphaString(a)))"
    }

    private static func alphaString(_ a: CGFloat) -> String {
        let a8 = (a * 255).rounded()
        if a8 <= 0 { return "0" }
        for digits in 1...3 {
            let p = pow(10.0, Double(digits))
            let v = (Double(a) * p).rounded() / p
            if (v * 255).rounded() == Double(a8) { return CanvasFormat.number(CGFloat(v)) }
        }
        return CanvasFormat.number(CGFloat((Double(a) * 1000).rounded() / 1000))
    }
}

enum CanvasFormat {
    /// A double the way JS's Number::toString prints the common cases.
    static func number(_ v: CGFloat) -> String {
        let d = Double(v)
        if !d.isFinite { return d.isNaN ? "NaN" : (d > 0 ? "Infinity" : "-Infinity") }
        if d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
        return "\(d)"
    }
}

// MARK: - Fonts

/// A canvas `font` value (HTML §4.12.5.1.8: CSS `font` shorthand syntax, relative
/// sizes against 10px sans-serif, the canvas default).
struct CanvasFont {
    let serialized: String
    let font: CTFont
    let size: CGFloat
    let ascent: CGFloat
    let descent: CGFloat
    let emAscent: CGFloat
    let emDescent: CGFloat

    nonisolated(unsafe) private static var cache: [String: CanvasFont?] = [:]
    static let `default`: CanvasFont = parse("10px sans-serif")!

    /// A web font arrived (or a script face came / went): the same font value can now name another face.
    static func fontsChanged() { cache.removeAll() }

    static func parse(_ raw: String) -> CanvasFont? {
        if let hit = cache[raw] { return hit }
        let out = compute(raw)
        if cache.count > 512 { cache.removeAll() }
        cache[raw] = out
        return out
    }

    private static func compute(_ raw: String) -> CanvasFont? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        let lower = value.lowercased()
        if ["inherit", "initial", "unset", "revert", "revert-layer"].contains(lower) { return nil }
        // Tokenise, keeping quoted family names whole.
        var tokens: [String] = []
        var cur = ""
        var quote: Character?
        for ch in value {
            if let q = quote {
                cur.append(ch)
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch; cur.append(ch)
            } else if ch.isWhitespace {
                if !cur.isEmpty { tokens.append(cur); cur = "" }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { tokens.append(cur) }

        var italic = false, smallCaps = false, weight = 400
        var stretch: String?
        var sizeIndex: Int?
        let stretchWords: Set<String> = ["ultra-condensed", "extra-condensed", "condensed", "semi-condensed",
                                         "semi-expanded", "expanded", "extra-expanded", "ultra-expanded"]
        for (i, t) in tokens.enumerated() {
            let l = t.lowercased()
            if l == "normal" { continue }
            if l == "italic" || l == "oblique" { italic = true; continue }
            if l == "small-caps" { smallCaps = true; continue }
            if l == "bold" { weight = 700; continue }
            if l == "bolder" { weight = 700; continue }
            if l == "lighter" { weight = 100; continue }
            if stretchWords.contains(l) { stretch = l; continue }
            if let n = Int(l), n >= 1, n <= 1000, i + 1 < tokens.count { weight = n; continue }
            sizeIndex = i
            break
        }
        guard let si = sizeIndex else { return nil }
        var sizeToken = tokens[si]
        var familyStart = si + 1
        if let slash = sizeToken.firstIndex(of: "/") {
            sizeToken = String(sizeToken[..<slash])
        } else if familyStart < tokens.count, tokens[familyStart].hasPrefix("/") {
            familyStart += tokens[familyStart] == "/" ? 2 : 1
        }
        guard let px = fontSize(sizeToken), px >= 0, familyStart < tokens.count else { return nil }
        let family = tokens[familyStart...].joined(separator: " ")
        guard !family.isEmpty, !family.hasSuffix(",") else { return nil }

        var parts: [String] = []
        if italic { parts.append("italic") }
        if smallCaps { parts.append("small-caps") }
        if weight != 400 { parts.append(weight == 700 ? "bold" : String(weight)) }
        if let stretch { parts.append(stretch) }
        parts.append(CanvasFormat.number(px) + "px")
        parts.append(family)

        let face = WebFontRegistry.resolveFace(familyList: family, weight: weight, italic: italic, size: px)
        let ct = face.font as CTFont
        let asc = FontMetrics.contentAscent(ct), desc = FontMetrics.contentDescent(ct)
        let rawAsc = CTFontGetAscent(ct), rawDesc = CTFontGetDescent(ct)
        let em = rawAsc + rawDesc > 0 ? px / (rawAsc + rawDesc) : 0
        return CanvasFont(serialized: parts.joined(separator: " "), font: ct, size: px,
                          ascent: asc, descent: desc,
                          emAscent: rawAsc * em, emDescent: rawDesc * em)
    }

    private static func fontSize(_ token: String) -> CGFloat? {
        let t = token.lowercased()
        let keywords: [String: CGFloat] = ["xx-small": 9, "x-small": 10, "small": 13, "medium": 16,
                                           "large": 18, "x-large": 24, "xx-large": 32, "xxx-large": 48,
                                           "smaller": 10 / 1.2, "larger": 12]
        if let k = keywords[t] { return k }
        let units: [(String, CGFloat)] = [("px", 1), ("pt", 4.0 / 3.0), ("pc", 16), ("in", 96), ("cm", 96 / 2.54),
                                          ("mm", 96 / 25.4), ("q", 96 / 101.6), ("rem", 16), ("em", 10),
                                          ("ex", 5), ("ch", 5), ("%", 0.1)]
        for (u, f) in units where t.hasSuffix(u) {
            guard let n = Double(t.dropLast(u.count)), n.isFinite else { return nil }
            return CGFloat(n) * f
        }
        if t == "0" { return 0 }
        return nil
    }
}

// MARK: - Text

enum CanvasText {
    struct Layout {
        let line: CTLine
        let width: CGFloat
        /// Ink bounds relative to the start of the alphabetic baseline, y up.
        let ink: CGRect
    }

    static func layout(_ text: String, font: CanvasFont) -> Layout {
        // HTML §4.12.5.1.8 text preparation: ASCII whitespace becomes U+0020.
        let prepared = String(text.map { "\t\n\u{0C}\r".contains($0) ? " " : $0 })
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font.font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: prepared, attributes: attrs))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        var ink = CTLineGetImageBounds(line, nil)
        if ink.isNull || ink.isInfinite { ink = .zero }
        return Layout(line: line, width: width, ink: ink)
    }

    /// How far left of `x` the text starts.
    static func alignOffset(width: CGFloat, align: String, direction: String) -> CGFloat {
        let rtl = direction == "rtl"
        switch align {
        case "center": return width / 2
        case "right": return width
        case "end": return rtl ? 0 : width
        case "start": return rtl ? width : 0
        default: return 0
        }
    }

    /// How far below `y` the alphabetic baseline sits (WebKit `textOffset`).
    static func baselineOffset(font: CanvasFont, baseline: String) -> CGFloat {
        switch baseline {
        case "top", "hanging": return font.ascent
        case "bottom", "ideographic": return -font.descent
        // WebKit: `fontMetrics.intHeight() / 2 - intDescent()` (integer halving).
        case "middle": return floor((font.ascent + font.descent) / 2) - font.descent
        default: return 0
        }
    }
}

// MARK: - Drawing state

enum CanvasPaint {
    case color(CGColor)
    case gradient(CanvasGradientSpec)
    case pattern(CanvasPatternImage)
}

struct CanvasGradientSpec {
    enum Kind { case linear(CGPoint, CGPoint), radial(CGPoint, CGFloat, CGPoint, CGFloat), conic(CGFloat, CGPoint) }
    let kind: Kind
    let gradient: CGGradient?
}

struct CanvasGState {
    var ctm: CGAffineTransform = .identity
    var fill: CanvasPaint = .color(CanvasColor.black)
    var stroke: CanvasPaint = .color(CanvasColor.black)
    var lineWidth: CGFloat = 1
    var lineCap: CGLineCap = .butt
    var lineJoin: CGLineJoin = .miter
    var miterLimit: CGFloat = 10
    var dash: [CGFloat] = []
    var dashOffset: CGFloat = 0
    var alpha: CGFloat = 1
    var blend: CGBlendMode = .normal
    /// Compositing operators that affect the whole clip region, not only the shape
    /// (Compositing 1 §9.1: source-in, source-out, destination-in, destination-atop, copy).
    var unbounded = false
    var font: CanvasFont = .default
    var textAlign = "start"
    var textBaseline = "alphabetic"
    var direction = "ltr"
    var shadowColor: CGColor = CanvasColor.transparentBlack
    var shadowBlur: CGFloat = 0
    var shadowOffset: CGSize = .zero
    var smoothing = true

    var shadowActive: Bool {
        shadowColor.alpha > 0 && (shadowBlur > 0 || shadowOffset.width != 0 || shadowOffset.height != 0)
    }
}

// MARK: - Surface

final class CanvasSurface {
    @HWeakRef var node: HNode?
    let width: Int
    let height: Int
    private let cg: CGContext?

    private var state = CanvasGState()
    private var stack: [CanvasGState] = []
    private var path = CGMutablePath()
    private var tempPath: CGMutablePath?
    private var pathMatrices: [CGAffineTransform] = []
    private var cachedImage: CGImage?
    private var generation = 0
    private var cachedGeneration = -1

    init(node: HNode?, width: Int, height: Int) {
        self.node = node
        self.width = width
        self.height = height
        if width > 0, height > 0, width * height <= CanvasBitmapStore.maxArea,
           let space = CGColorSpace(name: CGColorSpace.sRGB),
           let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                               bytesPerRow: width * 4, space: space,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) {
            // Canvas coordinates: origin top-left, y down; 1 unit = 1 bitmap pixel.
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            ctx.interpolationQuality = .default
            cg = ctx
        } else {
            cg = nil
        }
    }

    func snapshot() -> CGImage? {
        guard let cg else { return nil }
        if cachedGeneration == generation, let cachedImage { return cachedImage }
        cachedImage = cg.makeImage()
        cachedGeneration = generation
        return cachedImage
    }

    private func touched() { generation &+= 1 }

    /// Something was drawn since the surface was created (per-frame repaint fix: a
    /// fresh surface after a reset / size change is not a frame worth showing yet).
    var hasDrawn: Bool { generation != 0 }

    // MARK: Command executor

    func execute(_ op: Substring, _ r: inout CanvasTokenReader, objs: [CanvasBridgeValue], store: CanvasBitmapStore) {
        switch op {
        // -- state --
        case "fs": state.fill = .color(CanvasColor.parse(r.str()) ?? CanvasColor.black)
        case "ss": state.stroke = .color(CanvasColor.parse(r.str()) ?? CanvasColor.black)
        case "fg": state.fill = .gradient(readGradient(&r))
        case "sg": state.stroke = .gradient(readGradient(&r))
        case "fp": if let p = store.pattern(r.int()) { state.fill = .pattern(p) }
        case "sp": if let p = store.pattern(r.int()) { state.stroke = .pattern(p) }
        case "lw": let v = r.num(); if v.isFinite, v > 0 { state.lineWidth = v }
        case "lc":
            switch r.str() { case "round": state.lineCap = .round; case "square": state.lineCap = .square; default: state.lineCap = .butt }
        case "lj":
            switch r.str() { case "round": state.lineJoin = .round; case "bevel": state.lineJoin = .bevel; default: state.lineJoin = .miter }
        case "ml": let v = r.num(); if v.isFinite, v > 0 { state.miterLimit = v }
        case "ld":
            let n = max(0, r.int())
            var d: [CGFloat] = []
            for _ in 0..<n { d.append(r.num()) }
            if d.allSatisfy({ $0.isFinite && $0 >= 0 }) { state.dash = d.count % 2 == 1 ? d + d : d }
        case "lo": let v = r.num(); if v.isFinite { state.dashOffset = v }
        case "ga": let v = r.num(); if v.isFinite, v >= 0, v <= 1 { state.alpha = v }
        case "gc": setComposite(r.str())
        case "ft": if let f = CanvasFont.parse(r.str()) { state.font = f }
        case "ta": state.textAlign = r.str()
        case "tb": state.textBaseline = r.str()
        case "dr": let d = r.str(); state.direction = d == "rtl" ? "rtl" : "ltr"
        case "sc": state.shadowColor = CanvasColor.parse(r.str()) ?? CanvasColor.transparentBlack
        case "sb": let v = r.num(); if v.isFinite, v >= 0 { state.shadowBlur = v }
        case "sx": let v = r.num(); if v.isFinite { state.shadowOffset.width = v }
        case "sy": let v = r.num(); if v.isFinite { state.shadowOffset.height = v }
        case "is": state.smoothing = r.int() != 0
        case "sv":
            stack.append(state)
            cg?.saveGState()
        case "rs":
            if let top = stack.popLast() {
                state = top
                cg?.restoreGState()
            }
        case "rt":
            while stack.popLast() != nil { cg?.restoreGState() }
            state = CanvasGState()
            path = CGMutablePath()
            clearAll()
        // -- transforms --
        case "tf":
            let m = readMatrix(&r)
            if let m { state.ctm = m.concatenating(state.ctm) }
        case "st":
            let m = readMatrix(&r)
            if let m { state.ctm = m }
        // -- path building --
        case "p(":
            tempPath = CGMutablePath()
            pathMatrices = []
        case "p)":
            break
        case "pm":
            if let m = readMatrix(&r) { pathMatrices.append(m.concatenating(pathMatrix)) }
            else { pathMatrices.append(pathMatrix) }
        case "pM":
            _ = pathMatrices.popLast()
        case "pd":
            let d = r.str()
            currentPath.addPath(parseSVGPathD(d), transform: pathMatrix)
        case "bp":
            path = CGMutablePath()
            tempPath = nil
        case "mt":
            let x = r.num(), y = r.num()
            guard finite(x, y) else { return }
            currentPath.move(to: CGPoint(x: x, y: y).applying(pathMatrix))
        case "lt":
            let x = r.num(), y = r.num()
            guard finite(x, y) else { return }
            let p = CGPoint(x: x, y: y).applying(pathMatrix)
            if currentPath.isEmpty { currentPath.move(to: p) } else { currentPath.addLine(to: p) }
        case "qt":
            let cx = r.num(), cy = r.num(), x = r.num(), y = r.num()
            guard finite(cx, cy, x, y) else { return }
            let m = pathMatrix
            let c = CGPoint(x: cx, y: cy).applying(m)
            if currentPath.isEmpty { currentPath.move(to: c) }
            currentPath.addQuadCurve(to: CGPoint(x: x, y: y).applying(m), control: c)
        case "bt":
            let c1x = r.num(), c1y = r.num(), c2x = r.num(), c2y = r.num(), x = r.num(), y = r.num()
            guard finite(c1x, c1y, c2x, c2y, x, y) else { return }
            let m = pathMatrix
            let c1 = CGPoint(x: c1x, y: c1y).applying(m)
            if currentPath.isEmpty { currentPath.move(to: c1) }
            currentPath.addCurve(to: CGPoint(x: x, y: y).applying(m), control1: c1,
                                 control2: CGPoint(x: c2x, y: c2y).applying(m))
        case "at":
            let x1 = r.num(), y1 = r.num(), x2 = r.num(), y2 = r.num(), rad = r.num()
            guard finite(x1, y1, x2, y2, rad), rad >= 0 else { return }
            arcTo(CGPoint(x: x1, y: y1), CGPoint(x: x2, y: y2), rad)
        case "ar":
            let x = r.num(), y = r.num(), rad = r.num(), a0 = r.num(), a1 = r.num(), ccw = r.int() != 0
            guard finite(x, y, rad, a0, a1), rad >= 0 else { return }
            ellipse(CGPoint(x: x, y: y), rad, rad, 0, a0, a1, ccw)
        case "el":
            let x = r.num(), y = r.num(), rx = r.num(), ry = r.num(), rot = r.num(), a0 = r.num(), a1 = r.num(), ccw = r.int() != 0
            guard finite(x, y, rx, ry, rot, a0, a1), rx >= 0, ry >= 0 else { return }
            ellipse(CGPoint(x: x, y: y), rx, ry, rot, a0, a1, ccw)
        case "re":
            let x = r.num(), y = r.num(), w = r.num(), h = r.num()
            guard finite(x, y, w, h) else { return }
            let m = pathMatrix
            currentPath.move(to: CGPoint(x: x, y: y).applying(m))
            currentPath.addLine(to: CGPoint(x: x + w, y: y).applying(m))
            currentPath.addLine(to: CGPoint(x: x + w, y: y + h).applying(m))
            currentPath.addLine(to: CGPoint(x: x, y: y + h).applying(m))
            currentPath.closeSubpath()
            currentPath.move(to: CGPoint(x: x, y: y).applying(m))
        case "rr", "rR":
            let x = r.num(), y = r.num(), w = r.num(), h = r.num()
            var radii: [CGFloat] = []
            for _ in 0..<8 { radii.append(r.num()) }
            guard finite(x, y, w, h), radii.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return }
            if op == "rR", w < 0 || h < 0 {
                // Construct in positive local coordinates, then reflect to retain the signed winding.
                let reflection = CGAffineTransform(a: w < 0 ? -1 : 1, b: 0, c: 0, d: h < 0 ? -1 : 1, tx: x, ty: y)
                roundRect(0, 0, abs(w), abs(h), radii, transform: reflection.concatenating(pathMatrix))
            } else {
                roundRect(x, y, w, h, radii)
            }
        case "cp":
            if !currentPath.isEmpty { currentPath.closeSubpath() }
        // -- painting --
        case "fi": let rule = r.str(); fillPath(path, rule: rule)
        case "Fi": let rule = r.str(); fillPath(tempPath ?? CGMutablePath(), rule: rule); tempPath = nil
        case "sk": strokePath(path)
        case "Sk": strokePath(tempPath ?? CGMutablePath()); tempPath = nil
        case "cl": let rule = r.str(); clip(path, rule: rule)
        case "Cl": let rule = r.str(); clip(tempPath ?? CGMutablePath(), rule: rule); tempPath = nil
        case "fr":
            let x = r.num(), y = r.num(), w = r.num(), h = r.num()
            guard finite(x, y, w, h), w != 0, h != 0 else { return }
            fillPath(rectPath(x, y, w, h), rule: "nonzero")
        case "sr":
            let x = r.num(), y = r.num(), w = r.num(), h = r.num()
            guard finite(x, y, w, h), w != 0 || h != 0 else { return }
            if w == 0 || h == 0 {
                let p = CGMutablePath()
                p.move(to: CGPoint(x: x, y: y).applying(state.ctm))
                p.addLine(to: CGPoint(x: x + w, y: y + h).applying(state.ctm))
                strokePath(p)
            } else {
                strokePath(rectPath(x, y, w, h))
            }
        case "cr":
            let x = r.num(), y = r.num(), w = r.num(), h = r.num()
            guard finite(x, y, w, h), let cg else { return }
            cg.saveGState()
            cg.setBlendMode(.clear)
            cg.addPath(rectPath(x, y, w, h))
            cg.fillPath()
            cg.restoreGState()
            touched()
        case "tx", "tX":
            let text = r.str(), x = r.num(), y = r.num(), maxW = r.optionalNum()
            guard finite(x, y) else { return }
            if let maxW, !(maxW.isFinite && maxW > 0) { return }
            drawText(text, x: x, y: y, maxWidth: maxW, stroke: op == "tX")
        case "di":
            let index = r.int(), argc = max(0, r.int())
            var a: [CGFloat] = []
            for _ in 0..<argc { a.append(r.num()) }
            guard index >= 0, index < objs.count, case .node(let src) = objs[index],
                  let source = store.sourceImage(src) else { return }
            drawImage(source.image, natural: source.size, args: a, store: src.tagName?.lowercased() == "canvas" ? nil : store)
        case "pi":
            let index = r.int()
            var a: [Int] = []
            for _ in 0..<8 { a.append(r.int()) }
            guard index >= 0, index < objs.count, case .bytes(let bytes) = objs[index] else { return }
            putImageData(bytes, width: a[0], height: a[1], dx: a[2], dy: a[3],
                         dirty: (a[4], a[5], a[6], a[7]))
        default:
            // Unknown opcode: the stream is out of step — stop this batch rather than draw garbage.
            if CanvasBitmapStore.debug { print("[Canvas] unknown op \(op)") }
            while r.next() != nil {}
        }
    }

    // MARK: Helpers

    private func finite(_ v: CGFloat...) -> Bool { v.allSatisfy { $0.isFinite } }

    private var currentPath: CGMutablePath { tempPath ?? path }
    private var pathMatrix: CGAffineTransform { pathMatrices.last ?? state.ctm }

    private func readMatrix(_ r: inout CanvasTokenReader) -> CGAffineTransform? {
        let a = r.num(), b = r.num(), c = r.num(), d = r.num(), e = r.num(), f = r.num()
        guard finite(a, b, c, d, e, f) else { return nil }
        return CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
    }

    private func readGradient(_ r: inout CanvasTokenReader) -> CanvasGradientSpec {
        let kind = r.str()
        var k: CanvasGradientSpec.Kind
        switch kind {
        case "R":
            let x0 = r.num(), y0 = r.num(), r0 = r.num(), x1 = r.num(), y1 = r.num(), r1 = r.num()
            k = .radial(CGPoint(x: x0, y: y0), r0, CGPoint(x: x1, y: y1), r1)
        case "C":
            let a = r.num(), x = r.num(), y = r.num()
            k = .conic(a, CGPoint(x: x, y: y))
        default:
            let x0 = r.num(), y0 = r.num(), x1 = r.num(), y1 = r.num()
            k = .linear(CGPoint(x: x0, y: y0), CGPoint(x: x1, y: y1))
        }
        let n = max(0, r.int())
        var colors: [CGColor] = []
        var locations: [CGFloat] = []
        for _ in 0..<n {
            let off = r.num()
            let c = CanvasColor.parse(r.str()) ?? CanvasColor.transparentBlack
            locations.append(off.isFinite ? off : 0)
            colors.append(c)
        }
        var gradient: CGGradient?
        if !colors.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB) {
            if colors.count == 1 { colors.append(colors[0]); locations.append(locations[0]) }
            gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)
        }
        return CanvasGradientSpec(kind: k, gradient: gradient)
    }

    private func setComposite(_ op: String) {
        var unbounded = false
        let mode: CGBlendMode
        switch op {
        case "source-over": mode = .normal
        case "source-in": mode = .sourceIn; unbounded = true
        case "source-out": mode = .sourceOut; unbounded = true
        case "source-atop": mode = .sourceAtop
        case "destination-over": mode = .destinationOver
        case "destination-in": mode = .destinationIn; unbounded = true
        case "destination-out": mode = .destinationOut
        case "destination-atop": mode = .destinationAtop; unbounded = true
        case "lighter", "plus-lighter": mode = .plusLighter
        case "copy": mode = .copy; unbounded = true
        case "xor": mode = .xor
        case "multiply": mode = .multiply
        case "screen": mode = .screen
        case "overlay": mode = .overlay
        case "darken": mode = .darken
        case "lighten": mode = .lighten
        case "color-dodge": mode = .colorDodge
        case "color-burn": mode = .colorBurn
        case "hard-light": mode = .hardLight
        case "soft-light": mode = .softLight
        case "difference": mode = .difference
        case "exclusion": mode = .exclusion
        case "hue": mode = .hue
        case "saturation": mode = .saturation
        case "color": mode = .color
        case "luminosity": mode = .luminosity
        default: return
        }
        state.blend = mode
        state.unbounded = unbounded
    }

    private func rectPath(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGMutablePath {
        let p = CGMutablePath()
        let m = state.ctm
        p.move(to: CGPoint(x: x, y: y).applying(m))
        p.addLine(to: CGPoint(x: x + w, y: y).applying(m))
        p.addLine(to: CGPoint(x: x + w, y: y + h).applying(m))
        p.addLine(to: CGPoint(x: x, y: y + h).applying(m))
        p.closeSubpath()
        return p
    }

    /// `arc` / `ellipse` (HTML §4.12.5.1.11): computed on the unit circle, mapped by
    /// scale(rx, ry) · rotate · translate · the path matrix. `anticlockwise = false`
    /// means increasing angles, i.e. CG's `clockwise: false`.
    private func ellipse(_ c: CGPoint, _ rx: CGFloat, _ ry: CGFloat, _ rotation: CGFloat,
                         _ start: CGFloat, _ end: CGFloat, _ ccw: Bool) {
        var endAngle = end
        let twoPi = CGFloat.pi * 2
        if !ccw, end - start >= twoPi { endAngle = start + twoPi }
        else if ccw, start - end >= twoPi { endAngle = start - twoPi }
        let m = CGAffineTransform(scaleX: rx, y: ry)
            .concatenating(CGAffineTransform(rotationAngle: rotation))
            .concatenating(CGAffineTransform(translationX: c.x, y: c.y))
            .concatenating(pathMatrix)
        if rx == 0 || ry == 0 {
            // Degenerate: a line to the end point (the scale collapses the circle).
            let p0 = CGPoint(x: cos(start), y: sin(start)).applying(m)
            let p1 = CGPoint(x: cos(endAngle), y: sin(endAngle)).applying(m)
            if currentPath.isEmpty { currentPath.move(to: p0) } else { currentPath.addLine(to: p0) }
            currentPath.addLine(to: p1)
            return
        }
        currentPath.addArc(center: .zero, radius: 1, startAngle: start, endAngle: endAngle,
                           clockwise: ccw, transform: m)
    }

    /// `arcTo` in user space (the current point is mapped back through the path
    /// matrix), appended to the device path without starting a new subpath.
    private func arcTo(_ p1: CGPoint, _ p2: CGPoint, _ radius: CGFloat) {
        let m = pathMatrix
        if currentPath.isEmpty { currentPath.move(to: p1.applying(m)) }
        guard m.determinant != 0 else { return }
        let p0 = currentPath.currentPoint.applying(m.inverted())
        let d1 = CGPoint(x: p0.x - p1.x, y: p0.y - p1.y), d2 = CGPoint(x: p2.x - p1.x, y: p2.y - p1.y)
        let cross = d1.x * d2.y - d1.y * d2.x
        if (p0.x == p1.x && p0.y == p1.y) || (p1.x == p2.x && p1.y == p2.y) || radius == 0 || abs(cross) < 1e-9 {
            currentPath.addLine(to: p1.applying(m))
            return
        }
        let user = CGMutablePath()
        user.move(to: p0)
        user.addArc(tangent1End: p1, tangent2End: p2, radius: radius)
        appendContinuing(user, transform: m)
    }

    /// Adds `userPath`'s elements after its first move-to, mapped by `transform`.
    private func appendContinuing(_ userPath: CGPath, transform m: CGAffineTransform) {
        var first = true
        let target = currentPath
        userPath.applyWithBlock { el in
            let e = el.pointee
            switch e.type {
            case .moveToPoint:
                if first { first = false } else { target.move(to: e.points[0].applying(m)) }
            case .addLineToPoint:
                target.addLine(to: e.points[0].applying(m))
            case .addQuadCurveToPoint:
                target.addQuadCurve(to: e.points[1].applying(m), control: e.points[0].applying(m))
            case .addCurveToPoint:
                target.addCurve(to: e.points[2].applying(m), control1: e.points[0].applying(m), control2: e.points[1].applying(m))
            case .closeSubpath:
                target.closeSubpath()
            @unknown default:
                break
            }
            first = false
        }
    }

    /// `roundRect` with per-corner (x, y) radii: tl, tr, br, bl (already clamped by JS).
    private func roundRect(_ x0: CGFloat, _ y0: CGFloat, _ w0: CGFloat, _ h0: CGFloat, _ r: [CGFloat],
                           transform: CGAffineTransform? = nil) {
        var x = x0, y = y0, w = w0, h = h0
        var tl = CGSize(width: r[0], height: r[1]), tr = CGSize(width: r[2], height: r[3])
        var br = CGSize(width: r[4], height: r[5]), bl = CGSize(width: r[6], height: r[7])
        if w < 0 { x += w; w = -w; swap(&tl, &tr); swap(&bl, &br) }
        if h < 0 { y += h; h = -h; swap(&tl, &bl); swap(&tr, &br) }
        // Scale all radii down when adjacent ones overlap (CSS Backgrounds §5.5).
        let scales = [w / max(tl.width + tr.width, 1e-9), w / max(bl.width + br.width, 1e-9),
                      h / max(tl.height + bl.height, 1e-9), h / max(tr.height + br.height, 1e-9)]
        let s = min(1, scales.min() ?? 1)
        func sc(_ v: CGSize) -> CGSize { CGSize(width: v.width * s, height: v.height * s) }
        tl = sc(tl); tr = sc(tr); br = sc(br); bl = sc(bl)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: x + tl.width, y: y))
        p.addLine(to: CGPoint(x: x + w - tr.width, y: y))
        cornerArc(p, CGPoint(x: x + w - tr.width, y: y + tr.height), tr, -.pi / 2)
        p.addLine(to: CGPoint(x: x + w, y: y + h - br.height))
        cornerArc(p, CGPoint(x: x + w - br.width, y: y + h - br.height), br, 0)
        p.addLine(to: CGPoint(x: x + bl.width, y: y + h))
        cornerArc(p, CGPoint(x: x + bl.width, y: y + h - bl.height), bl, .pi / 2)
        p.addLine(to: CGPoint(x: x, y: y + tl.height))
        cornerArc(p, CGPoint(x: x + tl.width, y: y + tl.height), tl, .pi)
        p.closeSubpath()
        let m = transform ?? pathMatrix
        currentPath.addPath(p, transform: m)
        currentPath.move(to: CGPoint(x: x0, y: y0).applying(m))
    }

    private func cornerArc(_ p: CGMutablePath, _ c: CGPoint, _ r: CGSize, _ start: CGFloat) {
        guard r.width > 0, r.height > 0 else { return }
        let m = CGAffineTransform(scaleX: r.width, y: r.height).concatenating(CGAffineTransform(translationX: c.x, y: c.y))
        p.addArc(center: .zero, radius: 1, startAngle: start, endAngle: start + .pi / 2, clockwise: false, transform: m)
    }

    private func clearAll() {
        guard let cg else { return }
        cg.saveGState()
        cg.resetClip()
        cg.clear(CGRect(x: 0, y: 0, width: width, height: height))
        cg.restoreGState()
        touched()
    }

    // MARK: Painting

    /// Global alpha, compositing and shadow around one drawing operation. Unbounded
    /// operators and shadowed non-colour paints draw into a transparency layer so the
    /// operator applies to the whole clip region / the shadow is cast by the result.
    private func composite(needsLayerForShadow: Bool, _ body: (CGContext) -> Void) {
        guard let cg else { return }
        cg.saveGState()
        cg.setAlpha(state.alpha)
        cg.setBlendMode(state.blend)
        if state.shadowActive {
            // Shadow offsets are in bitmap space, unaffected by the transform; CG's base
            // space is y-up.
            cg.setShadow(offset: CGSize(width: state.shadowOffset.width, height: -state.shadowOffset.height),
                         blur: state.shadowBlur, color: state.shadowColor)
        }
        let layer = state.unbounded || (needsLayerForShadow && state.shadowActive)
        if layer { cg.beginTransparencyLayer(auxiliaryInfo: nil) }
        body(cg)
        if layer { cg.endTransparencyLayer() }
        cg.restoreGState()
        touched()
    }

    private func isColor(_ p: CanvasPaint) -> Bool { if case .color = p { return true }; return false }

    private func fillPath(_ devicePath: CGPath, rule: String) {
        guard !devicePath.isEmpty else { return }
        let evenOdd = rule == "evenodd"
        let paint = state.fill
        let ctm = state.ctm
        composite(needsLayerForShadow: !isColor(paint)) { cg in
            cg.addPath(devicePath)
            switch paint {
            case .color(let c):
                cg.setFillColor(c)
                cg.fillPath(using: evenOdd ? .evenOdd : .winding)
            case .gradient(let g):
                cg.clip(using: evenOdd ? .evenOdd : .winding)
                cg.concatenate(ctm)
                drawGradient(g, in: cg)
            case .pattern(let p):
                cg.clip(using: evenOdd ? .evenOdd : .winding)
                cg.concatenate(ctm)
                drawPattern(p, in: cg)
            }
        }
    }

    private func strokePath(_ devicePath: CGPath) {
        guard !devicePath.isEmpty, state.ctm.determinant != 0 else { return }
        var inverse = state.ctm.inverted()
        guard let userPath = devicePath.copy(using: &inverse) else { return }
        let paint = state.stroke
        let st = state
        composite(needsLayerForShadow: !isColor(paint)) { cg in
            cg.concatenate(st.ctm)
            cg.setLineWidth(st.lineWidth)
            cg.setLineCap(st.lineCap)
            cg.setLineJoin(st.lineJoin)
            cg.setMiterLimit(st.miterLimit)
            if !st.dash.isEmpty, st.dash.contains(where: { $0 > 0 }) {
                cg.setLineDash(phase: st.dashOffset, lengths: st.dash)
            }
            cg.addPath(userPath)
            switch paint {
            case .color(let c):
                cg.setStrokeColor(c)
                cg.strokePath()
            case .gradient(let g):
                cg.replacePathWithStrokedPath()
                cg.clip()
                drawGradient(g, in: cg)
            case .pattern(let p):
                cg.replacePathWithStrokedPath()
                cg.clip()
                drawPattern(p, in: cg)
            }
        }
    }

    private func clip(_ devicePath: CGPath, rule: String) {
        guard let cg else { return }
        if devicePath.isEmpty {
            cg.clip(to: CGRect.zero)
            return
        }
        cg.addPath(devicePath)
        cg.clip(using: rule == "evenodd" ? .evenOdd : .winding)
    }

    private func drawGradient(_ g: CanvasGradientSpec, in cg: CGContext) {
        guard let gradient = g.gradient else { return }
        let opts: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        switch g.kind {
        case .linear(let p0, let p1):
            guard p0 != p1, p0.x.isFinite, p0.y.isFinite, p1.x.isFinite, p1.y.isFinite else { return }
            cg.drawLinearGradient(gradient, start: p0, end: p1, options: opts)
        case .radial(let c0, let r0, let c1, let r1):
            guard !(c0 == c1 && r0 == r1), r0 >= 0, r1 >= 0 else { return }
            cg.drawRadialGradient(gradient, startCenter: c0, startRadius: r0, endCenter: c1, endRadius: r1, options: opts)
        case .conic(let angle, let c):
            guard angle.isFinite, c.x.isFinite, c.y.isFinite else { return }
            CGContextDrawConicGradient(cg, gradient, c, angle)
        }
    }

    /// Pattern space = user space at paint time, one image at (0, 0) of its natural size.
    private func drawPattern(_ p: CanvasPatternImage, in cg: CGContext) {
        let w = p.size.width, h = p.size.height
        guard w > 0, h > 0 else { return }
        cg.interpolationQuality = state.smoothing ? .default : .none
        let big: CGFloat = 1e7
        switch p.repetition {
        case "no-repeat":
            drawUpright(p.image, in: CGRect(x: 0, y: 0, width: w, height: h), cg)
            return
        case "repeat-x": cg.clip(to: CGRect(x: -big, y: 0, width: 2 * big, height: h))
        case "repeat-y": cg.clip(to: CGRect(x: 0, y: -big, width: w, height: 2 * big))
        default: break
        }
        // Flipping around y = h/2 maps the tile grid onto itself and puts each tile upright.
        cg.translateBy(x: 0, y: h)
        cg.scaleBy(x: 1, y: -1)
        cg.draw(p.image, in: CGRect(x: 0, y: 0, width: w, height: h), byTiling: true)
    }

    private func drawUpright(_ image: CGImage, in rect: CGRect, _ cg: CGContext) {
        cg.saveGState()
        cg.translateBy(x: rect.minX, y: rect.maxY)
        cg.scaleBy(x: 1, y: -1)
        cg.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        cg.restoreGState()
    }

    // MARK: Text

    fileprivate func drawText(_ text: String, x: CGFloat, y: CGFloat, maxWidth: CGFloat?, stroke: Bool) {
        let st = state
        let t = CanvasText.layout(text, font: st.font)
        guard t.width > 0 || !text.isEmpty else { return }
        var scaleX: CGFloat = 1
        if let maxWidth, t.width > maxWidth, t.width > 0 { scaleX = maxWidth / t.width }
        let dx = CanvasText.alignOffset(width: t.width, align: st.textAlign, direction: st.direction) * scaleX
        let dy = CanvasText.baselineOffset(font: st.font, baseline: st.textBaseline)
        let paint = stroke ? st.stroke : st.fill
        composite(needsLayerForShadow: !isColor(paint)) { cg in
            cg.concatenate(st.ctm)
            cg.saveGState()
            cg.translateBy(x: x - dx, y: y + dy)
            cg.scaleBy(x: scaleX, y: 1)
            cg.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            cg.textPosition = .zero
            if stroke {
                cg.setLineWidth(st.lineWidth)
                cg.setLineJoin(st.lineJoin)
                cg.setLineCap(st.lineCap)
                cg.setMiterLimit(st.miterLimit)
                if !st.dash.isEmpty, st.dash.contains(where: { $0 > 0 }) {
                    cg.setLineDash(phase: st.dashOffset, lengths: st.dash)
                }
            }
            switch paint {
            case .color(let c):
                if stroke { cg.setStrokeColor(c); cg.setTextDrawingMode(.stroke) }
                else { cg.setFillColor(c); cg.setTextDrawingMode(.fill) }
                CTLineDraw(t.line, cg)
                cg.restoreGState()
            case .gradient(let g):
                cg.setTextDrawingMode(stroke ? .strokeClip : .clip)
                CTLineDraw(t.line, cg)
                cg.restoreGState()
                drawGradient(g, in: cg)
            case .pattern(let p):
                cg.setTextDrawingMode(stroke ? .strokeClip : .clip)
                CTLineDraw(t.line, cg)
                cg.restoreGState()
                drawPattern(p, in: cg)
            }
        }
    }

    // MARK: Images

    /// `drawImage` with 2 (dx, dy), 4 (dx, dy, dw, dh) or 8 (sx, sy, sw, sh, dx, dy, dw, dh)
    /// numbers; the source rectangle is in the source's natural (CSS px) units and is
    /// clipped to the source, the destination in proportion (HTML §4.12.5.1.14).
    fileprivate func drawImage(_ image: CGImage, natural: CGSize, args a: [CGFloat], store: CanvasBitmapStore? = nil) {
        guard a.allSatisfy({ $0.isFinite }) else { return }
        var sx: CGFloat = 0, sy: CGFloat = 0, sw = natural.width, sh = natural.height
        var dx: CGFloat, dy: CGFloat, dw: CGFloat, dh: CGFloat
        switch a.count {
        case 2: dx = a[0]; dy = a[1]; dw = sw; dh = sh
        case 4: dx = a[0]; dy = a[1]; dw = a[2]; dh = a[3]
        case 8: sx = a[0]; sy = a[1]; sw = a[2]; sh = a[3]; dx = a[4]; dy = a[5]; dw = a[6]; dh = a[7]
        default: return
        }
        guard sw != 0, sh != 0, dw != 0, dh != 0 else { return }
        if sw < 0 { sx += sw; sw = -sw }
        if sh < 0 { sy += sh; sh = -sh }
        if dw < 0 { dx += dw; dw = -dw }
        if dh < 0 { dy += dh; dh = -dh }
        let kx = dw / sw, ky = dh / sh
        let x0 = max(sx, 0), y0 = max(sy, 0)
        let x1 = min(sx + sw, natural.width), y1 = min(sy + sh, natural.height)
        guard x1 > x0, y1 > y0 else { return }
        let dest = CGRect(x: dx + (x0 - sx) * kx, y: dy + (y0 - sy) * ky, width: (x1 - x0) * kx, height: (y1 - y0) * ky)
        guard finite(dest.minX, dest.minY, dest.maxX, dest.maxY, dest.width, dest.height) else { return }
        // Source pixels per natural unit.
        let px = CGFloat(image.width) / natural.width, py = CGFloat(image.height) / natural.height
        var drawn = image
        var drawRect = dest
        if x0 > 0 || y0 > 0 || x1 < natural.width || y1 < natural.height {
            let crop = CGRect(x: x0 * px, y: y0 * py, width: (x1 - x0) * px, height: (y1 - y0) * py)
            let integral = crop.integral
            if let c = image.cropping(to: integral) {
                drawn = c
                // Stretch the whole cropped pixels so the requested sub-rect lands on `dest`.
                let sxk = dest.width / crop.width, syk = dest.height / crop.height
                drawRect = CGRect(x: dest.minX - (crop.minX - integral.minX) * sxk,
                                  y: dest.minY - (crop.minY - integral.minY) * syk,
                                  width: integral.width * sxk, height: integral.height * syk)
            }
        }
        guard finite(drawRect.minX, drawRect.minY, drawRect.maxX, drawRect.maxY) else { return }
        let st = state
        // Per-frame repaint fix: a source drawn again at the same device size (an axis-aligned transform) is resampled
        // once and then copied 1:1. a page draws a 1024² logo at ~100 px twice per frame per canvas: CG re-read and
        // filtered the whole source each time (~2.5 ms a call).
        if let store, drawn === image, st.smoothing, st.ctm.b == 0, st.ctm.c == 0 {
            let width = (drawRect.width * abs(st.ctm.a)).rounded(), height = (drawRect.height * abs(st.ctm.d)).rounded()
            if (1...4096).contains(width), (1...4096).contains(height),
               let scaled = store.scaledSource(drawn, width: Int(width), height: Int(height)) { drawn = scaled }
        }
        composite(needsLayerForShadow: false) { cg in
            cg.concatenate(st.ctm)
            if drawRect != dest { cg.clip(to: dest) }
            cg.interpolationQuality = st.smoothing ? .default : .none
            drawUpright(drawn, in: drawRect, cg)
        }
    }

    // MARK: Pixels

    /// Unpremultiplied RGBA of the rectangle (outside the bitmap: transparent black).
    func imageData(x: Int, y: Int, w: Int, h: Int) -> [UInt8] {
        guard w > 0, h > 0, w * h <= 1 << 28 else { return [] }
        var out = [UInt8](repeating: 0, count: w * h * 4)
        guard let cg, let data = cg.data else { return out }
        let src = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let rowBytes = cg.bytesPerRow
        let cx0 = max(x, 0), cx1 = min(x + w, width)
        let cy0 = max(y, 0), cy1 = min(y + h, height)
        guard cx1 > cx0, cy1 > cy0 else { return out }
        out.withUnsafeMutableBufferPointer { dst in
            for row in cy0..<cy1 {
                let s = src + row * rowBytes
                let d = (row - y) * w * 4
                for col in cx0..<cx1 {
                    let si = col * 4, di = d + (col - x) * 4
                    let a = Int(s[si + 3])
                    if a == 0 { continue }
                    if a == 255 {
                        dst[di] = s[si]; dst[di + 1] = s[si + 1]; dst[di + 2] = s[si + 2]; dst[di + 3] = 255
                    } else {
                        dst[di] = UInt8(min(255, (Int(s[si]) * 255 + a / 2) / a))
                        dst[di + 1] = UInt8(min(255, (Int(s[si + 1]) * 255 + a / 2) / a))
                        dst[di + 2] = UInt8(min(255, (Int(s[si + 2]) * 255 + a / 2) / a))
                        dst[di + 3] = UInt8(a)
                    }
                }
            }
        }
        return out
    }

    /// `putImageData` (HTML §4.12.5.1.15): writes pixels directly — no transform, clip,
    /// alpha, shadow or compositing.
    private func putImageData(_ bytes: [UInt8], width iw: Int, height ih: Int, dx: Int, dy: Int,
                              dirty: (Int, Int, Int, Int)) {
        guard let cg, let data = cg.data, iw > 0, ih > 0, bytes.count >= iw * ih * 4 else { return }
        var (dirtyX, dirtyY, dirtyW, dirtyH) = dirty
        if dirtyW < 0 { dirtyX += dirtyW; dirtyW = -dirtyW }
        if dirtyH < 0 { dirtyY += dirtyH; dirtyH = -dirtyH }
        if dirtyX < 0 { dirtyW += dirtyX; dirtyX = 0 }
        if dirtyY < 0 { dirtyH += dirtyY; dirtyY = 0 }
        if dirtyX + dirtyW > iw { dirtyW = iw - dirtyX }
        if dirtyY + dirtyH > ih { dirtyH = ih - dirtyY }
        guard dirtyW > 0, dirtyH > 0 else { return }
        let dst = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let rowBytes = cg.bytesPerRow
        for sy in dirtyY..<(dirtyY + dirtyH) {
            let ty = dy + sy
            guard ty >= 0, ty < height else { continue }
            for sx in dirtyX..<(dirtyX + dirtyW) {
                let tx = dx + sx
                guard tx >= 0, tx < width else { continue }
                let si = (sy * iw + sx) * 4
                let di = ty * rowBytes + tx * 4
                let a = Int(bytes[si + 3])
                dst[di] = UInt8((Int(bytes[si]) * a + 127) / 255)
                dst[di + 1] = UInt8((Int(bytes[si + 1]) * a + 127) / 255)
                dst[di + 2] = UInt8((Int(bytes[si + 2]) * a + 127) / 255)
                dst[di + 3] = UInt8(a)
            }
        }
        touched()
    }

    func dataURL(type: String, quality: Double?) -> String {
        guard let image = snapshot(), let encoded = Self.encode(image, type: type, quality: quality) else { return "data:," }
        return "data:\(encoded.type);base64," + encoded.data.base64EncodedString()
    }

    /// The immutable snapshot can be encoded off main while the canvas keeps drawing.
    nonisolated static func encode(_ image: CGImage, type: String, quality: Double?) -> (data: Data, type: String)? {
        let ui = UIImage(cgImage: image)
        if type.lowercased() == "image/jpeg" {
            let q = quality.flatMap { $0 >= 0 && $0 <= 1 ? $0 : nil } ?? 0.92
            // Formats without alpha are composited onto black (the premultiplied bytes).
            if let data = ui.jpegData(compressionQuality: CGFloat(q)) { return (data, "image/jpeg") }
        }
        return ui.pngData().map { ($0, "image/png") }
    }

    // MARK: Hit testing

    func hitTest(x: Double, y: Double, rule: String, pathTokens: String, stroke: Bool, store: CanvasBitmapStore) -> Bool {
        guard x.isFinite, y.isFinite else { return false }
        var devicePath: CGPath = path
        if !pathTokens.isEmpty {
            let saved = (tempPath, pathMatrices)
            tempPath = CGMutablePath()
            pathMatrices = []
            var r = CanvasTokenReader(pathTokens)
            while let op = r.next() { execute(op, &r, objs: [], store: store) }
            devicePath = tempPath ?? CGMutablePath()
            (tempPath, pathMatrices) = saved
        }
        let point = CGPoint(x: x, y: y)
        if stroke {
            guard state.ctm.determinant != 0 else { return false }
            var inverse = state.ctm.inverted()
            guard let user = devicePath.copy(using: &inverse) else { return false }
            var outline = user.copy(strokingWithWidth: state.lineWidth, lineCap: state.lineCap,
                                    lineJoin: state.lineJoin, miterLimit: state.miterLimit)
            if !state.dash.isEmpty, state.dash.contains(where: { $0 > 0 }) {
                outline = user.copy(dashingWithPhase: state.dashOffset, lengths: state.dash)
                    .copy(strokingWithWidth: state.lineWidth, lineCap: state.lineCap,
                          lineJoin: state.lineJoin, miterLimit: state.miterLimit)
            }
            return outline.contains(point.applying(inverse), using: .winding)
        }
        return devicePath.contains(point, using: rule == "evenodd" ? .evenOdd : .winding)
    }
}

// MARK: - View

/// A rendered `<canvas>`: the element's bitmap in its content box (border + padding
/// inset), scaled like any replaced content by `object-fit` (initial `fill`) and
/// `object-position`. (The watch has no UIView: its stand-in is in `WatchRendererStandIns.swift`;
/// the watch paints canvases from `CanvasBitmapStore.image(for:)` through the display list.)

// MARK: - Network policy per document (HydraStreamPage, 2026-12-26)

extension CanvasBitmapStore {
    /// A HydraDOM page's `HydraNetworkPolicy` (`HydraStreamPage(network:)` other than `.all`), by its document: the
    /// pixels a canvas fetches for an element it draws (`drawImage(img)` of an image not decoded yet, `new Image()`
    /// handed to `drawImage` / `createImageBitmap`) obey it as `<img>` does (HydraPageImages.refusedByPolicy). Keyed
    /// by the element's document, as `MediaElementCenter.setNetworkPolicy`: the store is shared, a page never gets
    /// another page's policy. A refused http(s) image is a broken image: no request, `drawImage` draws nothing and
    /// does not throw (Safari for an image that is not loaded or broken). data: / blob: / file: are not network. No
    /// policy registered (the browser, `.all`, the UIKit renderer) = unchanged, and no tree read.
    /// `HYDRADOM_CANVAS_POLICY_LEGACY=1`: canvas image loads ignore the page's policy (old).
    /// `HYDRADOM_CANVAS_POLICY_DEBUG=1`: a `[CanvasPolicy]` line per refusal.
    nonisolated static let networkPolicyLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_POLICY_LEGACY"] == "1"
        if on { print("[CanvasPolicy] canvas image loads ignore the page's network policy (HYDRADOM_CANVAS_POLICY_LEGACY=1)") }
        return on
    }()
    nonisolated static let networkPolicyDebug = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_POLICY_DEBUG"] == "1"
    private static var networkPolicies: [UUID: @Sendable (URL) -> Bool] = [:]

    func setNetworkPolicy(_ allows: (@Sendable (URL) -> Bool)?, document: HNode) {
        guard !Self.networkPolicyLegacy else { return }
        Self.networkPolicies[document.id] = allows
    }

    /// True when the page of `node` may not request `url`.
    func refusesNetwork(_ url: URL, for node: HNode?) -> Bool {
        guard !Self.networkPolicyLegacy, !Self.networkPolicies.isEmpty, let node,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        guard let document = Self.policyDocument(of: node), let allows = Self.networkPolicies[document.id],
              !allows(url) else { return false }
        if Self.networkPolicyDebug { print("[CanvasPolicy] refused canvas image \(url.host ?? "?")") }
        return true
    }

    private static func policyDocument(of node: HNode) -> HNode? {
        if node.nodeType == .document { return node }
        return node.justOwnerDocument
    }
}

#endif
