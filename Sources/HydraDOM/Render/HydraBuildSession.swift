#if canImport(UIKit)
import UIKit
import CoreText

// MARK: - HydraDOM v2 phase 3: off-main, incremental display-list builds (2026-10-01)
//
// `HydraRenderView` used to run `HydraDisplayListBuilder` on the main thread after every published render (~50 ms
// Release on a product site, ~55 times in a 10 s scroll whose scroll handlers mutate the DOM: 64–107 dropped frames vs
// UIKit's 19–20). Now:
//
// * `HydraBuildWorker` runs every build on its own thread (16 MB stack), one at a
//   time; a newer input replaces a queued one (latest wins). The inputs are the
//   committed snapshot — styles / rects / hints are immutable values, the DOM is
//   read through its reader-safe accessors and never written (async-pipeline rule:
//   no JS, no model state, no DOM writes off main). `HNode.selectorEpoch` is
//   sampled before and after: a build during which the DOM moved is discarded and
//   re-run once (the second result is taken: the next commit repaints anyway).
// * `HydraBuildSession` (one per page view) keeps what makes builds incremental:
//   the font / image tables (ids stable across builds, so spliced commands stay
//   valid), the previous build's inputs (for the change set) and its **layer
//   ranges** — the command range of every layer (stacking context / positioned
//   box) with the nodes it depends on. A layer none of whose nodes changed (style
//   bytes, border box, inline geometry, VDOM render token, fixed membership) is
//   copied from the previous list instead of re-walked; only the layers on the
//   path to a change are walked again.

/// One `<canvas>` draw whose bitmap lives in `CanvasBitmapStore` (main actor):
/// the host fills it in before presenting.
nonisolated struct HydraCanvasPatch {
    var commandIndex: Int
    @HWeakRef var node: HNode?
    let content: CGRect
    let fit: CSSObjectFit
    let position: CSSBackgroundPosition
}

/// A draw of an image that was not decoded at build time. `make` returns the real
/// command for the decoded natural size (CSS px); the placeholder at
/// `commandIndex` draws nothing until then.
nonisolated struct HydraImagePatch {
    var commandIndex: Int
    /// Element box before paint transforms. The placeholder command has no geometry yet.
    var visibilityRect: CGRect? = nil
    let make: (CGSize) -> HydraCommand?
}

/// What a build asks the host to do besides painting: image loads, natural-size
/// stamps of `<img>`s decoded at build time, DOM writes (`__currentsrc`).
nonisolated struct HydraBuildEffects {
    var requests: [HydraImageRequest] = []
    var decoded: [(node: HNode, loaded: RenderImagePipeline.LoadedImage, density: Double, source: RenderImagePipeline.Source)] = []
    var writes: [(node: HNode, name: String, value: String)] = []
    mutating func append(_ o: HydraBuildEffects) {
        requests += o.requests; decoded += o.decoded; writes += o.writes
    }
}

nonisolated struct HydraBuildStats {
    var full = true
    var layersReused = 0
    var layersBuilt = 0
    var commandsReused = 0
    var changedNodes = 0
    var diffMs = 0.0
    var textMs = 0.0
    var textRuns = 0
    var discarded = 0
    /// `HNode.selectorEpoch` the build started at.
    var epoch: UInt64 = 0
    /// `HYDRADOM_DEBUG=1`: ms per task kind.
    var profile: [String: Double] = [:]
}

/// Persistent per-page build state (see the header). Touched by one build at a time
/// (the worker's thread); the host only creates and drops it.
nonisolated final class HydraBuildSession: @unchecked Sendable {
    /// The last accessibility snapshot (HydraAccessibility.swift): reused while the layout is the same.
    var accessibility: HydraAccessibilitySnapshot?
    // Tables (ids stable for the page).
    var fonts: [HydraFontFace] = []
    var fontIDs: [String: Int] = [:]
    var images: [HydraImageEntry] = []
    var imageIDs: [String: Int] = [:]
    var imageSources: [Int: RenderImagePipeline.Source] = [:]
    var fontRefs: [Int: CTFont] = [:]
    var imageRefs: [Int: CGImage] = [:]

    /// An image a range asked for that was not decoded then.
    struct PendingImage { let source: RenderImagePipeline.Source; let target: CGSize? }
    /// The previous build: its inputs and output, for the change set and splicing.
    struct LayerRange {
        var start: Int
        var end: Int
        /// Every node the range's commands depend on (its box subtree + `extraNodeIDs`).
        var nodeIDs: [UUID]
        /// Nodes read outside the subtree (`<a href>` owner, transform chain, parent …).
        var extraNodeIDs: [UUID]
        /// Images requested inside it that were not decoded then: one landing since
        /// makes the range stale (its placeholder was patched in the host's copy only).
        var pendingImages: [PendingImage]
        /// Layers nested in it, transitively (their ranges move with it when spliced).
        var nested: [UUID]
        /// The host-side effects of building it, re-reported when it is spliced (the
        /// output that carried them may have been superseded before the host saw it;
        /// all three are idempotent on the host).
        var effects = HydraBuildEffects()
    }
    struct Previous {
        var styles: [UUID: ResolvedStyle]
        var rects: [UUID: CGRect]
        var hints: RendererLayoutHints
        var tokens: [UUID: Int]
        var viewport: CSSViewport
        var scale: CGFloat
        var baseURL: URL?
        var fontGeneration: Int
        var canvasOwner: UUID?
        var commands: [HydraCommand]
        var ranges: [UUID: LayerRange]
        var nodes: [String: HNode]
        var imagePatches: [String: [HydraImagePatch]]
        var canvasPatches: [HydraCanvasPatch]
        /// Each painted frame's element ids (`<iframe>` container → the frame document's styled nodes).
        var frameNodes: [UUID: Set<UUID>] = [:]
        /// Text nodes of the glyph runs' `HydraGlyphText` (text selection), by id string.
        var textNodes: [String: HNode] = [:]

        /// The image patches whose placeholder lies in `range`, by key.
        func imagePatchesByKey(in range: Range<Int>) -> [String: [HydraImagePatch]] {
            var out: [String: [HydraImagePatch]] = [:]
            for (key, list) in imagePatches {
                for p in list where range.contains(p.commandIndex) { out[key, default: []].append(p) }
            }
            return out
        }
    }
    var previous: Previous?

    /// The coherent build cache. Array and dictionary storage is shared until a builder mutates it.
    struct Checkpoint {
        let fonts: [HydraFontFace]
        let fontIDs: [String: Int]
        let images: [HydraImageEntry]
        let imageIDs: [String: Int]
        let imageSources: [Int: RenderImagePipeline.Source]
        let fontRefs: [Int: CTFont]
        let imageRefs: [Int: CGImage]
        let previous: Previous?
    }

    func checkpoint() -> Checkpoint {
        Checkpoint(fonts: fonts, fontIDs: fontIDs, images: images, imageIDs: imageIDs, imageSources: imageSources,
                   fontRefs: fontRefs, imageRefs: imageRefs, previous: previous)
    }

    func restore(_ checkpoint: Checkpoint) {
        fonts = checkpoint.fonts
        fontIDs = checkpoint.fontIDs
        images = checkpoint.images
        imageIDs = checkpoint.imageIDs
        imageSources = checkpoint.imageSources
        fontRefs = checkpoint.fontRefs
        imageRefs = checkpoint.imageRefs
        previous = checkpoint.previous
    }

    /// `HYDRADOM_INCREMENTAL=0`: every build walks the whole document (A/B).
    static let incrementalEnabled = ProcessInfo.processInfo.environment["HYDRADOM_INCREMENTAL"] != "0"
    /// `HYDRADOM_VERIFY=1`: every incremental build is checked against a full one
    /// (logs the first differing command).
    static let verify = ProcessInfo.processInfo.environment["HYDRADOM_VERIFY"] == "1"
    /// `HYDRADOM_DEBUG=1`: the change set's sources per build (`[HydraChange]`).
    static let debugChanges = ProcessInfo.processInfo.environment["HYDRADOM_DEBUG"] == "1"
    static let frameSpliceLegacy = ProcessInfo.processInfo.environment["HYDRADOM_FRAME_SPLICE_LEGACY"] == "1"

    init() {}

    /// The nodes whose paint inputs differ between `prev` and the new input
    /// (nil = a global input changed: nothing can be reused).
    static func changeSet(prev: Previous, input: HydraDisplayListBuilder.Input, fontGeneration: Int) -> Set<UUID>? {
        guard prev.viewport.width == input.viewport.width, prev.viewport.height == input.viewport.height,
              prev.viewport.colorScheme == input.viewport.colorScheme,
              prev.scale == input.scale, prev.baseURL == input.baseURL, prev.fontGeneration == fontGeneration
        else { return nil }
        var changed = Set<UUID>()
        // A style is one copy-on-write block (`Style/ResolvedStyleStorage.swift`): the same block,
        // or equal content field by field (the interned cascade gives an unchanged element its
        // previous block, so this is mostly an identity check).
        for (id, st) in input.styles {
            guard let old = prev.styles[id] else { changed.insert(id); continue }
            if !ResolvedStyle.sameContent(old, st) { changed.insert(id) }
        }
        for id in prev.styles.keys where input.styles[id] == nil { changed.insert(id) }
        var counts: [String: Int] = ["style": changed.count]
        var n = changed.count
        diff(prev.rects, input.rects, into: &changed); counts["rect"] = changed.count - n; n = changed.count
        diff(prev.tokens, input.renderTokens, into: &changed); counts["token"] = changed.count - n; n = changed.count
        // A frame whose token moved (its document restyled, relaid out, animated): every element of it, old and new, is
        // changed. The frame's own layers depend on its elements, which the page's style/rect maps never hold, so they
        // were spliced from the last build (a third-party widget's tick stayed at its first keyframe). Legacy:
        // `HYDRADOM_FRAME_SPLICE_LEGACY=1`.
        if !Self.frameSpliceLegacy {
            var containers = Set(input.frames.keys).union(prev.frameNodes.keys)
            containers = containers.filter { changed.contains($0) }
            for c in containers {
                if let f = input.frames[c] { changed.formUnion(f.styles.keys) }
                if let old = prev.frameNodes[c] { changed.formUnion(old) }
            }
            counts["frame"] = changed.count - n; n = changed.count
        }
        let a = prev.hints, b = input.hints
        diff(a.fragmentRects, b.fragmentRects, into: &changed)
        diff(a.inlinePaintBoxes, b.inlinePaintBoxes, into: &changed)
        diff(a.runFrames, b.runFrames, into: &changed)
        diff(a.stickyConstraints, b.stickyConstraints, into: &changed); counts["hints"] = changed.count - n
        if debugChanges { print("[HydraChange] \(counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")) styles=\(input.styles.count)") }
        if a.collapsedBorders.count != b.collapsedBorders.count || !a.collapsedBorders.isEmpty {
            let bc = NormalizedComparator<CSSBorder>()
            for (id, v) in b.collapsedBorders where a.collapsedBorders[id].map({ !bc.equal($0, v) }) ?? true { changed.insert(id) }
            for id in a.collapsedBorders.keys where b.collapsedBorders[id] == nil { changed.insert(id) }
        }
        changed.formUnion(a.fixedNodeIDs.symmetricDifference(b.fixedNodeIDs))
        return changed
    }

    private static func diff<V: Equatable>(_ a: [UUID: V], _ b: [UUID: V], into out: inout Set<UUID>) {
        for (id, v) in b where a[id] != v { out.insert(id) }
        for id in a.keys where b[id] == nil { out.insert(id) }
    }
}

/// Equality of two values of a type that is not `Equatable` (`ResolvedStyle`, ~1.7 KB): each is copied field by field
/// into a zeroed buffer and the buffers are compared. Raw bytes do not work — a struct copy does not copy padding, so
/// two copies of one style differ (measured: every one of a product site's 1 300 entries "changed" on every commit;
/// normalised: 0–400, the restyled ones). An entry the cascade did not touch shares every buffer with its previous
/// copy; a re-resolved one with equal content has new buffers and counts as changed (a re-walk only).
nonisolated final class NormalizedComparator<T> {
    private let n = MemoryLayout<T>.stride
    private let a: UnsafeMutableRawPointer
    private let b: UnsafeMutableRawPointer
    init() {
        a = .allocate(byteCount: max(1, n), alignment: 16)
        b = .allocate(byteCount: max(1, n), alignment: 16)
    }
    deinit { a.deallocate(); b.deallocate() }
    func equal(_ x: T, _ y: T) -> Bool {
        memset(a, 0, n); memset(b, 0, n)
        let px = a.initializeMemory(as: T.self, repeating: x, count: 1)
        let py = b.initializeMemory(as: T.self, repeating: y, count: 1)
        defer { px.deinitialize(count: 1); py.deinitialize(count: 1) }
        return memcmp(a, b, n) == 0
    }
}

/// Runs builds on one background thread, one at a time; the latest submitted
/// input wins over a queued one. Each finished build is parked in a slot and the
/// host is told on the main thread (`onOutput`), which takes it with `takeOutput`
/// — or, in a capture, `waitIdle` blocks the main thread until the build is done.
nonisolated final class HydraBuildWorker: @unchecked Sendable {
    private let cond = NSCondition()
    private var queued: HydraDisplayListBuilder.Input?
    private var running = false
    private var output: HydraDisplayListBuilder.Output?
    /// Called on the main thread after a build parked its output.
    var onOutput: (@MainActor () -> Void)?

    /// `HYDRADOM_SYNC_BUILD=1`: build on the caller (main) as in phase 1 (A/B).
    static let synchronous = ProcessInfo.processInfo.environment["HYDRADOM_SYNC_BUILD"] == "1"

    init() {}

    /// A build is queued or running.
    var isBusy: Bool { cond.lock(); defer { cond.unlock() }; return running || queued != nil }

    func submit(_ input: HydraDisplayListBuilder.Input) {
        cond.lock()
        queued = input
        let start = !running
        if start { running = true }
        cond.unlock()
        if start { spawn() }
    }

    /// The newest finished output (nil = none since the last take).
    func takeOutput() -> HydraDisplayListBuilder.Output? {
        cond.lock(); defer { cond.unlock() }
        let o = output
        output = nil
        return o
    }

    /// Blocks until nothing is queued or running (or `timeout` seconds). Capture only.
    @discardableResult
    func waitIdle(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock(); defer { cond.unlock() }
        while running || queued != nil {
            if !cond.wait(until: deadline) { return false }
        }
        return true
    }

    private func spawn() {
        let thread = Thread { [self] in self.loop() }
        thread.stackSize = 16 << 20   // InlineTextPainter's run walk recurses per inline level
        thread.qualityOfService = .userInitiated
        thread.name = "Hydra.build"
        thread.start()
    }

    private func loop() {
        while true {
            cond.lock()
            guard let input = queued else {
                running = false
                cond.broadcast()
                cond.unlock()
                return
            }
            queued = nil
            cond.unlock()
            let out = Self.build(input) { [self] in
                cond.lock(); defer { cond.unlock() }
                return queued != nil
            }
            guard let out else { continue }   // superseded while it ran
            cond.lock()
            output = out
            cond.unlock()
            LoadTimingLog.mark("hydra build done (worker)", once: true)
            if Self.outputViaRunLoop {
                // TTFB / first-paint work: a finished list is shown at the main run loop's next turn, ahead of the main
                // dispatch queue's backlog (page-thread hops, task continuations: 230 ms on a product site right after
                // the first paint). `HYDRADOM_OUTPUT_RUNLOOP=0` = the main queue (A/B).
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { [self] in
                    MainActor.assumeIsolated { onOutput?() }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            } else {
                DispatchQueue.main.async { [self] in onOutput?() }
            }
        }
    }

    static let outputViaRunLoop = ProcessInfo.processInfo.environment["HYDRADOM_OUTPUT_RUNLOOP"] != "0"

    /// `HYDRADOM_VERIFY=1`: the incremental list must equal a full walk of the same
    /// input (same tables, so ids match). Logs `[HydraVerify]`.
    static func verifyIncremental(_ out: HydraDisplayListBuilder.Output, input: HydraDisplayListBuilder.Input,
                                  session: HydraBuildSession) {
        let scratch = HydraBuildSession()
        scratch.fonts = session.fonts; scratch.fontIDs = session.fontIDs
        scratch.images = session.images; scratch.imageIDs = session.imageIDs
        scratch.fontRefs = session.fontRefs; scratch.imageRefs = session.imageRefs
        var full = input
        full.session = scratch
        full.forceFull = true
        let epoch = HNode.selectorEpoch
        let ref = HydraDisplayListBuilder(full).build().list.commands
        let got = out.list.commands
        // An image that landed between the two builds: placeholder vs drawn.
        func same(_ a: HydraCommand, _ b: HydraCommand) -> Bool {
            if a == b { return true }
            if case .image(let x) = a, case .image(let y) = b, x.imageID == y.imageID, x.dest == .zero || y.dest == .zero { return true }
            return false
        }
        var i = 0
        while i < min(ref.count, got.count), same(ref[i], got[i]) { i += 1 }
        if i == ref.count, ref.count == got.count {
            print("[HydraVerify] gen=\(input.generation) ok cmds=\(got.count) reused=\(out.stats.commandsReused)")
            return
        }
        if HNode.selectorEpoch != epoch || epoch != out.stats.epoch {
            print("[HydraVerify] gen=\(input.generation) skipped (the DOM moved between the builds)")
            return
        }
        func show(_ c: [HydraCommand], _ k: Int) -> String {
            guard k < c.count, let d = try? JSONEncoder().encode(c[k]) else { return "-" }
            return String(decoding: d.prefix(300), as: UTF8.self)
        }
        print("[HydraVerify] gen=\(input.generation) MISMATCH at \(i) full=\(ref.count) incremental=\(got.count) changed=\(out.stats.changedNodes)\n  full: \(show(ref, i))\n  incr: \(show(got, i))")
    }

    nonisolated static let discardFullLegacy = ProcessInfo.processInfo.environment["HYDRADOM_DISCARD_FULL_LEGACY"] == "1"

    /// One build with the DOM-epoch check: a build during which the DOM moved is
    /// re-run once (unless a newer input is waiting: then nil, the newer one runs).
    static func build(_ input: HydraDisplayListBuilder.Input, superseded: () -> Bool) -> HydraDisplayListBuilder.Output? {
        var discarded = 0
        var input = input
        let committed = input.session?.checkpoint()
        while true {
            let epoch = HNode.selectorEpoch
            var out = HydraDisplayListBuilder(input).build()
            out.stats.epoch = epoch
            let coherent = HNode.selectorEpoch == epoch
            if !coherent {
                // An unpublished build must not leave its ranges or resource IDs in the cache.
                if superseded() {
                    if let committed { input.session?.restore(committed) }
                    return nil
                }
                if discarded == 0 {
                    if let committed { input.session?.restore(committed) }
                    discarded += 1
                    if Self.discardFullLegacy || input.session == nil { input.forceFull = true }
                    PerfTrace.count("hydra.build.discarded", ms: out.buildMs)
                    continue
                }
                // The fallback is published, so keep the IDs delivered to the host.
                // Its mixed-epoch command ranges must not be reused.
                input.session?.previous = nil
            }
            out.stats.discarded = discarded
            if coherent, HydraBuildSession.verify, !out.stats.full, let session = input.session {
                verifyIncremental(out, input: input, session: session)
            }
            return out
        }
    }
}
#endif
