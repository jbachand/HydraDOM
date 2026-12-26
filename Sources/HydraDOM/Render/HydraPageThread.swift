#if canImport(UIKit) && !os(watchOS)
import Foundation
import Just
import QuartzCore
import Synchronization
import UIKit

// MARK: - HydraPageThread: the package's page JS on the browser's page thread (2026-12-23, stage 1)
//
// The browser's model, carried over: page JavaScript (Just: script evaluation, timers, fetch completions, the event
// loop pump, input events) runs on `hydradom.page` (`PageThreadExecutor`, installed as `JeffJSHostActor`'s executor);
// parsing, style and layout stay on main (`HydraPage.render`, `HydraStreamPage.render`), which publishes each layout to
// the page thread. A layout-dependent read on a clean document answers on the page thread from the published
// `CSSOMViewGeometry`; a read after a script changed the DOM parks the page thread in `HostHop.mainSync` while main
// lays out (main never waits on the page thread). Page -> main: the console and DOM-mutation notices through
// `MainBatch`, everything else `HostHop.toMain`.
//
// Only the package on Just's tree (`HYDRADOM_PACKAGE` + `HYDRADOM_JUST_TREE`: that tree is locked, so page-thread
// writes and main's reads are safe; JeffJS's DOMNode tree is not). Everywhere else `configure()` installs nothing and
// every hop below runs inline on main (today's behaviour). The browser app installs its own executor at launch
// (`the app.swift`); this file never touches it there.
//   HYDRADOM_PAGE_THREAD_LEGACY=1   page JS on main (the A/B)
//   HYDRADOM_MAIN_STALL_DEBUG=1     the main-thread hang meter below (`[HydraMainStall]` lines, about once a second)
// Startup prints one `[HydraPageThread]` line with the mode.
//
// Stage 2 (2026-12-23, `HydraRenderThread`): with page JS on the page thread, style, layout and the stream's parser
// run there too, serialized with JS (the page's render pass: `HydraPageRenderer`, `HydraStreamPipeline`). A forced
// flush is the render pass run inline on the page thread (`HydraScriptCore.flushOnPage`; no `mainSync`), so a read
// after a DOM change still sees fresh layout, and main's read batches no longer meet page writes. Main only receives
// finished frames (styles, layout, the published geometry is the page thread's own) and hands them to the display
// list worker; the renderer's tree writes (build attribute writes, image stamps) hop to the page thread
// (`HydraPageHost.treeWriter`).
//   HYDRADOM_RENDER_OFF_MAIN_LEGACY=1   style + layout (+ the stream's parse) on main again (stage 1)

public enum HydraPageThread {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_THREAD_LEGACY"] == "1"

    /// Installs the page thread once (package on Just's tree; a no-op elsewhere). Call on main before the first
    /// page exists; `HydraPage` and `HydraStreamPage` call it too.
    @MainActor public static func configure() { _ = once }

    @MainActor private static let once: Bool = {
        let why = legacy ? "main thread (HYDRADOM_PAGE_THREAD_LEGACY=1)" : nil
        if why == nil, JeffJSHost.usesMainExecutor { JeffJSHost.install(PageThreadExecutor.shared) }
        HydraConsole.banner(why != nil || !HostHop.threaded,
                            "[HydraPageThread] page JS on the \(why ?? (HostHop.threaded ? "page thread (hydradom.page)" : "main thread (executor busy)"))")
        HydraMainStall.startIfEnabled()
        return true
    }()
}

// MARK: - Where the render pass runs (stage 2)

nonisolated enum HydraRenderThread {
    /// `HYDRADOM_RENDER_OFF_MAIN_LEGACY=1`: style and layout on main (stage 1).
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_RENDER_OFF_MAIN_LEGACY"] == "1"
    /// Style, layout (and the stream's parse) run on the page thread: page JS is there and the switch is off.
    /// False on DOMNode builds and with `HYDRADOM_PAGE_THREAD_LEGACY=1` (no page thread), so those are unchanged.
    static var offMain: Bool { !legacy && HostHop.threaded }

    /// Main, once per process: names the mode (after `HydraPageThread.configure`).
    @MainActor static func announce() { _ = announced }
    @MainActor private static let announced: Bool = {
        HydraConsole.banner(!offMain, "[HydraRenderThread] style + layout on the \(offMain ? "page thread (render pass serialized with page JS)" : legacy ? "main thread (HYDRADOM_RENDER_OFF_MAIN_LEGACY=1)" : "main thread (no page thread)")")
        return true
    }()

    /// Runs `body` where the render pass lives: inline when already there, else posted to the page thread
    /// (fire and forget; main never waits). Stage 1 / unthreaded: inline on the caller, which is main.
    static func run(_ body: @escaping @Sendable () -> Void) {
        if !offMain || HostHop.onHostThread { body() } else { HostHop.toHost { body() } }
    }
}

// MARK: - Main-thread hang meter (debug)

/// `HYDRADOM_MAIN_STALL_DEBUG=1`: a display link on main records frame intervals (over 17.5 ms, over 33.4 ms, over
/// 50 ms, the longest), the time page JS ran on main (`js`), and the forced layouts the page thread asked main for
/// (`flush`, count and main time). Prints a cumulative `[HydraMainStall]` line about once a second while it changes.
nonisolated enum HydraMainStall {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_MAIN_STALL_DEBUG"] == "1"
    private static let jsMainNs = Atomic<UInt64>(0)
    private static let jsPageNs = Atomic<UInt64>(0)
    private static let flushCount = Atomic<Int>(0)
    private static let flushMainNs = Atomic<UInt64>(0)
    private static let flushPageNs = Atomic<UInt64>(0)
    private static let styleMainNs = Atomic<UInt64>(0)
    private static let layoutMainNs = Atomic<UInt64>(0)
    private static let stylePageNs = Atomic<UInt64>(0)
    private static let layoutPageNs = Atomic<UInt64>(0)

    /// Runs page JS, counting its time per thread when the meter is on.
    @inline(__always) static func js<T>(_ body: () throws -> T) rethrows -> T {
        HydraHostBridge.taskEpoch.wrappingAdd(1, ordering: .relaxed)   // each entry is a new task for the script time limit
        guard enabled else { return try body() }
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer {
            let ns = DispatchTime.now().uptimeNanoseconds &- t0
            if Thread.isMainThread { jsMainNs.wrappingAdd(ns, ordering: .relaxed) } else { jsPageNs.wrappingAdd(ns, ordering: .relaxed) }
        }
        return try body()
    }

    /// A forced layout a script read asked for: main's time (stage 1, the page thread waits) or the page thread's
    /// own (stage 2).
    static func noteFlush(ns: UInt64) {
        guard enabled else { return }
        flushCount.wrappingAdd(1, ordering: .relaxed)
        if Thread.isMainThread { flushMainNs.wrappingAdd(ns, ordering: .relaxed) } else { flushPageNs.wrappingAdd(ns, ordering: .relaxed) }
    }

    /// A render pass's style and layout time, counted for the thread it ran on.
    static func noteRender(styleNs: UInt64, layoutNs: UInt64) {
        guard enabled else { return }
        if Thread.isMainThread {
            styleMainNs.wrappingAdd(styleNs, ordering: .relaxed); layoutMainNs.wrappingAdd(layoutNs, ordering: .relaxed)
        } else {
            stylePageNs.wrappingAdd(styleNs, ordering: .relaxed); layoutPageNs.wrappingAdd(layoutNs, ordering: .relaxed)
        }
    }

    /// Main-thread work by kind: `apply` = a finished display list applied (`HydraRenderView.apply`), `update` = a page
    /// frame handed to the view (`update`), `tiles` = tile / overlay bitmaps landed or painted on main, `stamp` = image
    /// stamps' main half, `frame` = a page frame received (`HydraPage.receive`, hints), `land` = landed images patched
    /// into the shown list (`HydraRenderView.imageLanded` / its batch, 2026-12-25).
    enum MainWork: Int, CaseIterable { case apply, update, tiles, stamp, frame, land }
    // Main-only counters (plain statics: written and read on main).
    @MainActor private static var mainWorkNs = [UInt64](repeating: 0, count: MainWork.allCases.count)
    /// Times `body` as main work of kind `w` (meter on only).
    @MainActor @inline(__always) static func main<T>(_ w: MainWork, _ body: () throws -> T) rethrows -> T {
        guard enabled else { return try body() }
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer { mainWorkNs[w.rawValue] &+= DispatchTime.now().uptimeNanoseconds &- t0 }
        return try body()
    }
    @MainActor static func ms(_ w: MainWork) -> Double { Double(mainWorkNs[w.rawValue]) / 1e6 }

    enum Counter { case jsMain, jsPage, flushMain, flushPage, styleMain, layoutMain, stylePage, layoutPage }
    static func ms(_ c: Counter) -> Double {
        let ns: UInt64
        switch c {
        case .jsMain: ns = jsMainNs.load(ordering: .relaxed)
        case .jsPage: ns = jsPageNs.load(ordering: .relaxed)
        case .flushMain: ns = flushMainNs.load(ordering: .relaxed)
        case .flushPage: ns = flushPageNs.load(ordering: .relaxed)
        case .styleMain: ns = styleMainNs.load(ordering: .relaxed)
        case .layoutMain: ns = layoutMainNs.load(ordering: .relaxed)
        case .stylePage: ns = stylePageNs.load(ordering: .relaxed)
        case .layoutPage: ns = layoutPageNs.load(ordering: .relaxed)
        }
        return Double(ns) / 1e6
    }

    @MainActor private static var meter: Meter?

    /// Main: prints the meter's numbers now, labelled (`[HydraMainStall] <label> …`).
    @MainActor static func mark(_ label: String) { meter?.print(label) }

    @MainActor static func startIfEnabled() {
        guard enabled, meter == nil else { return }
        let m = Meter()
        meter = m
        m.start()
    }

    @MainActor private final class Meter: NSObject {
        private var link: CADisplayLink?
        private var last: CFTimeInterval = 0
        private var frames = 0, over17 = 0, over33 = 0, over50 = 0
        private var maxMs = 0.0
        private var stallMs = 0.0   // time beyond 16.7 ms in frames over 17.5 ms
        private var lastPrint: CFTimeInterval = 0
        private var printedFrames = -1
        private let start0 = CACurrentMediaTime()

        /// Main's busy time (run loop awake: after-waiting to before-waiting, as main's own CPU time, so a loaded Mac's
        /// preemption does not count), the longest stretch, and the stretches over 50 ms; `mainIn50` = main's CPU time
        /// inside the frames over 50 ms (a long display-link frame with main idle is the system's: the render server, a
        /// loaded Mac). `HYDRADOM_MAIN_STALL_FRAMES=1` prints each frame over 50 ms with main's CPU time in it.
        private static let perFrame = ProcessInfo.processInfo.environment["HYDRADOM_MAIN_STALL_FRAMES"] == "1"
        /// `HYDRADOM_MAIN_STALL_FRAMES_MS=<ms>`: with `HYDRADOM_MAIN_STALL_FRAMES=1`, also frames over this (default 50).
        private static let perFrameMs = ProcessInfo.processInfo.environment["HYDRADOM_MAIN_STALL_FRAMES_MS"].flatMap(Double.init) ?? 50
        private var mainIn50Ns: UInt64 = 0
        private var cpuAtTick: UInt64 = 0
        private static func cpuNow() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
        private var busyNs: UInt64 = 0
        private var maxBusyMs = 0.0
        private var busyOver50 = 0
        private var awakeAt: UInt64 = 0
        /// Wall time main's run loop was awake (not waiting for an event), total and at the last tick: a long frame
        /// with main awake but little CPU is main blocked (a lock, a sync hop); one with main asleep is the system's.
        private var awakeWallAt: UInt64 = 0
        private var awakeWallNs: UInt64 = 0
        private var awakeWallAtTick: UInt64 = 0
        private static func wallNow() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
        private var observer: CFRunLoopObserver?

        func start() {
            let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
            l.add(to: .main, forMode: .common)
            link = l
            let acts = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
            let o = CFRunLoopObserverCreateWithHandler(nil, acts, true, 0) { [weak self] _, act in
                MainActor.assumeIsolated { self?.runLoop(act) }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), o, .commonModes)
            observer = o
            awakeAt = Self.cpuNow()
        }

        private func runLoop(_ act: CFRunLoopActivity) {
            let cpu = Self.cpuNow()
            if act == .afterWaiting {
                awakeAt = cpu
                awakeWallAt = Self.wallNow()
            } else if awakeAt != 0 {
                if awakeWallAt != 0 { awakeWallNs &+= Self.wallNow() &- awakeWallAt; awakeWallAt = 0 }
                let ns = cpu &- awakeAt
                busyNs &+= ns
                let ms = Double(ns) / 1e6
                if ms > 50 { busyOver50 += 1 }
                maxBusyMs = max(maxBusyMs, ms)
                awakeAt = 0
            }
        }

        @objc private func tick(_ l: CADisplayLink) {
            let now = l.timestamp
            let cpu = Self.cpuNow()
            // Main is awake now (this tick): count the open stretch up to here.
            let wall = Self.wallNow()
            if awakeWallAt != 0 { awakeWallNs &+= wall &- awakeWallAt; awakeWallAt = wall }
            let awakeMs = Double(awakeWallNs &- awakeWallAtTick) / 1e6
            awakeWallAtTick = awakeWallNs
            if last > 0 {
                let ms = (now - last) * 1000
                frames += 1
                if ms > 17.5 { over17 += 1; stallMs += ms - 16.7 }
                if ms > 33.4 { over33 += 1 }
                if Self.perFrame, ms > Self.perFrameMs, ms <= 50 {
                    Swift.print(String(format: "[HydraMainStall] frame %.1f ms at t=%.2f, main cpu %.1f ms in it, awake %.1f ms", ms,
                                       CACurrentMediaTime() - start0, Double(cpu &- cpuAtTick) / 1e6, awakeMs))
                }
                if ms > 50 {
                    over50 += 1
                    mainIn50Ns &+= cpu &- cpuAtTick
                    if Self.perFrame {
                        Swift.print(String(format: "[HydraMainStall] frame %.1f ms at t=%.2f, main cpu %.1f ms in it, awake %.1f ms", ms,
                                           CACurrentMediaTime() - start0, Double(cpu &- cpuAtTick) / 1e6, awakeMs))
                    }
                }
                maxMs = max(maxMs, ms)
            }
            last = now
            cpuAtTick = cpu
            // On a new long frame (at most once a second), and every 5 s regardless (the busy / main-work totals).
            if now - lastPrint >= 1, over17 != printedFrames || now - lastPrint >= 5 {
                lastPrint = now
                printedFrames = over17
                print("")
            }
        }

        func print(_ label: String) {
            Swift.print(String(format: "[HydraMainStall] %@t=%.1f mode=%@ render=%@ frames=%d over17=%d over33=%d over50=%d max=%.1f stall=%.0f busy=%.0f maxBusy=%.1f busy50=%d mainIn50=%.0f applyMain=%.1f updateMain=%.1f tilesMain=%.1f stampMain=%.1f frameMain=%.1f landMain=%.1f jsMain=%.1f jsPage=%.1f flushes=%d flushMain=%.1f flushPage=%.1f styleMain=%.1f layoutMain=%.1f stylePage=%.1f layoutPage=%.1f",
                             label.isEmpty ? "" : label + " ", CACurrentMediaTime() - start0, HostHop.threaded ? "page" : "main",
                             HydraRenderThread.offMain ? "page" : "main", frames, over17, over33, over50, maxMs, stallMs,
                             Double(busyNs) / 1e6, maxBusyMs, busyOver50, Double(mainIn50Ns) / 1e6,
                             HydraMainStall.ms(MainWork.apply), HydraMainStall.ms(MainWork.update),
                             HydraMainStall.ms(MainWork.tiles), HydraMainStall.ms(MainWork.stamp),
                             HydraMainStall.ms(MainWork.frame), HydraMainStall.ms(MainWork.land),
                             HydraMainStall.ms(.jsMain), HydraMainStall.ms(.jsPage),
                             HydraMainStall.flushCount.load(ordering: .relaxed), HydraMainStall.ms(.flushMain),
                             HydraMainStall.ms(.flushPage), HydraMainStall.ms(.styleMain), HydraMainStall.ms(.layoutMain),
                             HydraMainStall.ms(.stylePage), HydraMainStall.ms(.layoutPage)))
            fflush(stdout)
        }
    }
}

// MARK: - The page-thread half of a page

/// One page's Just runtime and its geometry mirror, owned by the page thread (the host actor's thread; main when
/// unthreaded). Main owns the document's style and layout and publishes each layout here (`publish`); script reads
/// go through `prepareRead`. One core per load: a new load shuts the old one down.
nonisolated final class HydraScriptCore: @unchecked Sendable {
    let abort = AbortToken()
    /// The geometry the page's reads answer from (page thread).
    let geometry = CSSOMViewGeometry()
    /// The page's Just runtime (page thread).
    var page: JustPageHost?
    /// A browser stream page's frame host (page thread; HydraStreamFrames.swift).
    var frames: JustPageFrameHost?
    /// Dialogs, `app.send` and script limits (HydraHostBridge.swift; the stream page installs it).
    let bridge = HydraHostBridge()
    /// Image load / error events, naturalWidth / complete, decode(), new Image() (page thread; HydraPageImages.swift).
    var images: HydraPageImages?
    /// Main: lays out now if a script changed the DOM since the published layout (the forced flush; the page
    /// thread is parked meanwhile).
    nonisolated(unsafe) var flushOnMain: (@MainActor () -> Void)?
    /// Stage 2 (`HydraRenderThread.offMain`): the forced flush is the page's render pass, run inline on the page
    /// thread (set by the page before its scripts start; nil = `flushOnMain`).
    nonisolated(unsafe) var flushOnPage: (() -> Void)?
    /// Stage 2: true when the page's layout is not current for reasons other than script changes (parsed content,
    /// a resize, a restyle since the last frame); a read then lays out first (HydraStreamViewport.swift).
    nonisolated(unsafe) var readNeedsLayout: (() -> Bool)?
    /// Stage 2: told of every script DOM change on the page thread (the render pass schedules itself; no tree call).
    nonisolated(unsafe) var onMutation: (() -> Void)?

    /// `HYDRADOM_PAGE_THREAD_NOTICE_LEGACY=1`: every mutation notice schedules a render, even one a forced flush
    /// already covered (the first cut's behaviour on the page thread: a redundant full render after each flush).
    static let mutationNoticeLegacy = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_THREAD_NOTICE_LEGACY"] == "1"

    private let inbox = Inbox()
    /// Script DOM changes so far and the nodes they named since main last took them (page thread writes, under
    /// `lock`; taken before any tree call, never around one), and the count the published layout covers (main).
    private let lock = NSLock()
    private var mutationSeq = 0
    private var mutatedNodes: [UUID: HNode] = [:]
    /// Per-node count of the script changes that named it (attribute, characterData, childList target), never
    /// reset: the renderer's `renderTokens`, so an incremental display-list build re-walks a node whose style and
    /// box did not move (an `<img>` src swap in a fixed box, an SVG `fill`), as the browser's
    /// `virtualDOM.nodeRenderTokens` does. Page thread writes, under `lock`.
    private var renderTokenMap: [UUID: Int] = [:]
    private let publishedSeq = Atomic<Int>(-1)

    /// `HYDRADOM_RENDER_TOKENS_LEGACY=1`: no per-node tokens (HydraPage / HydraStreamPage frames carry none; an
    /// attribute-only change kept the previous build's layer: a swapped `<img>` src was never requested).
    static let renderTokensLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_RENDER_TOKENS_LEGACY"] == "1"
        if on { print("[HydraPage] no per-node render tokens (HYDRADOM_RENDER_TOKENS_LEGACY=1)") }
        return on
    }()
    /// `HYDRADOM_RENDER_TOKENS_DEBUG=1`: each render prints how many nodes carry a token.
    static let renderTokensDebug = ProcessInfo.processInfo.environment["HYDRADOM_RENDER_TOKENS_DEBUG"] == "1"

    init() { geometry.abortToken = abort }

    // MARK: Main

    /// Main: the mutation count a layout starting now covers.
    var mutationCount: Int { lock.lock(); defer { lock.unlock() }; return mutationSeq }
    /// Main, at a layout's start: the mutation count it covers and the nodes scripts changed since the last take
    /// (the stream's incremental restyle). A forced flush gets them here, before the page's notice reaches main.
    func takeMutations() -> (seq: Int, nodes: [UUID: HNode], tokens: [UUID: Int]) {
        let r = takeMutationsWithKinds()
        return (r.seq, r.nodes, r.tokens)
    }
    /// `takeMutations` plus which of the nodes had a child-list / text change (the rest changed attributes only).
    func takeMutationsWithKinds() -> (seq: Int, nodes: [UUID: HNode], tokens: [UUID: Int], structural: Set<UUID>,
                                      attributes: [UUID: Set<String>]) {
        lock.lock(); defer { lock.unlock() }
        let nodes = mutatedNodes
        mutatedNodes.removeAll(keepingCapacity: true)
        let structural = structuralNodes
        structuralNodes.removeAll(keepingCapacity: true)
        let names = attributeNames
        attributeNames.removeAll(keepingCapacity: true)
        return (mutationSeq, nodes, renderTokenMap, structural, names)
    }
    private var attributeNames: [UUID: Set<String>] = [:]
    /// Page thread: attribute `name` of `node` changed (before its `noteMutation`).
    func noteAttributeMutation(_ node: HNode, _ name: String) {
        let id = node.id
        lock.lock(); attributeNames[id, default: []].insert(name.lowercased()); lock.unlock()
    }
    private var structuralNodes = Set<UUID>()
    /// Page thread: a child-list / text change at `node` (before its `noteMutation`).
    func noteStructuralMutation(_ node: HNode) {
        let id = node.id
        lock.lock(); structuralNodes.insert(id); lock.unlock()
    }
    /// The mutation count a layout starting now covers and the per-node render tokens at that count (one read).
    func mutationState() -> (seq: Int, tokens: [UUID: Int]) {
        lock.lock(); defer { lock.unlock() }
        if Self.renderTokensDebug { print("[HydraRenderTokens] seq=\(mutationSeq) nodes=\(renderTokenMap.count)") }
        return (mutationSeq, renderTokenMap)
    }
    /// Main: a script changed the DOM since the published layout (or nothing was published yet). A mutation notice
    /// that arrives after a forced flush already laid it out finds this false (no second render).
    var needsLayout: Bool { publishedSeq.load(ordering: .acquiring) != mutationCount }

    /// Main: a layout that read the tree after `seq` mutations is done. The page thread adopts it at once when idle,
    /// at its next read otherwise (a read never sees the previous one), then runs the page's layout steps.
    func publish(_ snapshot: CSSOMViewGeometry.Snapshot, seq: Int) {
        inbox.store(snapshot)
        publishedSeq.store(seq, ordering: .releasing)
        HostHop.toHost { [self] in
            adopt()
            HydraMainStall.js { page?.layoutDidChange() }
        }
    }

    /// Main -> page, fire and forget (inline unthreaded).
    func onPage(_ work: @escaping @Sendable (JustPageHost) -> Void) {
        HostHop.toHost { [self] in
            guard let page, page.isOpen, !abort.isRetired else { return }
            HydraMainStall.js { work(page) }
        }
    }

    /// Main: the page is going away (a new load, close, deinit).
    func shutdown() {
        abort.retire(); abort.abort()
        HostHop.toHost { [self] in page?.close(); page = nil }
    }

    // MARK: Page thread

    /// A script changed the DOM (the mutation hook). `node` is kept for main's next layout when given and `keep`
    /// (HydraPage restyles in full and never takes them); its render token moves either way.
    func noteMutation(_ node: HNode? = nil, keep: Bool = true) {
        let id = node?.id   // before the lock: an id may read the tree
        lock.lock()
        mutationSeq &+= 1
        if let node, let id {
            if keep { mutatedNodes[id] = node }
            if !Self.renderTokensLegacy { renderTokenMap[id, default: 0] &+= 1 }
        }
        lock.unlock()
        onMutation?()
    }

    /// Page thread (stage 2): the render pass that read the tree after `seq` mutations is done here. The geometry
    /// is this thread's own, so it is adopted at once; the page's layout steps (observers) run as a later task, as
    /// they did after a main-thread publish.
    func publishHere(_ snapshot: CSSOMViewGeometry.Snapshot, seq: Int) {
        _ = inbox.take()   // an older main-thread publish (none in this mode) must not replace it
        JeffJSHostActor.assumeIsolated { geometry.update(snapshot) }
        publishedSeq.store(seq, ordering: .releasing)
        HostHop.toHost { [self] in
            guard !abort.isRetired else { return }
            HydraMainStall.js { page?.layoutDidChange() }
        }
    }

    /// Page thread: the published layout covers every script change.
    var isLayoutClean: Bool { publishedSeq.load(ordering: .acquiring) == mutationCount }

    func adopt() {
        guard let s = inbox.take() else { return }
        JeffJSHostActor.assumeIsolated { geometry.update(s) }
    }

    /// Before a layout-dependent read: answers from the published layout when it covers every script change (the
    /// browser's clean-read path), otherwise main lays out first while this thread waits (`HostHop.mainSync`).
    func prepareRead() {
        if publishedSeq.load(ordering: .acquiring) == mutationCount, !(readNeedsLayout?() ?? false) { adopt(); return }
        if let here = flushOnPage {   // stage 2: lay out on this thread now (the browser's forced flush, no hop)
            let t0 = DispatchTime.now().uptimeNanoseconds
            here()
            HydraMainStall.noteFlush(ns: DispatchTime.now().uptimeNanoseconds &- t0)
            return
        }
        let flush = flushOnMain
        HostHop.mainSync(abort, fallback: ()) {
            let t0 = DispatchTime.now().uptimeNanoseconds
            flush?()
            HydraMainStall.noteFlush(ns: DispatchTime.now().uptimeNanoseconds &- t0)
        }
        adopt()
    }

    /// The JustPageHost `schedule` hook: the page's timers, loop wakes and fetch answers on the page thread.
    /// Unthreaded: the main queue, as before.
    static func schedule(_ token: AbortToken) -> @Sendable (Double, @escaping @Sendable () -> Void) -> Void {
        { delayMs, work in
            if HostHop.threaded {
                let run: @Sendable () -> Void = { if !token.isRetired { HydraMainStall.js(work) } }
                if delayMs <= 0 { HostHop.hostAsync(run) }
                else { HostHop.hostAfter(.now() + delayMs / 1000, execute: DispatchWorkItem(block: run)) }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delayMs) / 1000) { HydraMainStall.js(work) }
            }
        }
    }

    /// The geometry hooks (page thread). `transformFromRects`: getComputedStyle(transform) from the border box
    /// when the style has no serialised value (HydraPage); `metricChecksOp`: an element metric flushes only when its
    /// op needs layout (HydraPage; the stream flushes for every metric, as before); `full`: also clipped bounds,
    /// scrollable body axes and offsetParent (HydraPage).
    func installGeometryHooks(_ hooks: inout JustPageHost.Hooks, full: Bool, metricChecksOp: Bool, transformFromRects: Bool) {
        HydraPressables.installTextControlMeasure()   // textarea scrollHeight (HydraPressables.swift)
        hooks.layout = { [weak self] node, query in
            guard let self else { return [] }
            self.prepareRead()
            return JeffJSHostActor.assumeIsolated {
                switch query {
                case .bounds: return self.geometry.boundingClientRectIfPresent(node).map { [$0] } ?? []
                case .fragments: return self.geometry.clientRects(node)
                }
            }
        }
        // Observations read the published layout and never force one: JustPageHost.observationsWaitForLayout runs them
        // once `layoutCurrent` says it is current (or after HYDRADOM_JUST_OBSERVER_WAIT_MS). Forced, a retail site's
        // ResizeObservers re-rendered the page for every observed box, held the page thread for seconds per frame, and
        // scroll / IntersectionObserver work queued behind it (lazy images never loaded). The browser's rule
        // (ScriptEngine, 2026-12-24). `HYDRADOM_JUST_OBSERVER_WAIT_LEGACY=1` = force a layout per read (old).
        let observerReadsPublished = HostHop.threaded && !JustPageHost.observerWaitLegacy
        hooks.observationBox = { [weak self] node in
            guard let self else { return nil }
            if observerReadsPublished { self.adopt() } else { self.prepareRead() }
            return JeffJSHostActor.assumeIsolated { self.geometry.justObservationBox(node) }
        }
        if observerReadsPublished {
            hooks.layoutCurrent = { [weak self] in self?.isLayoutClean ?? true }
        }
        hooks.elementMetric = { [weak self] node, metric in
            guard let self else { return 0 }
            let op = Self.op(metric)
            if metricChecksOp {
                self.adopt()
                if JeffJSHostActor.assumeIsolated({ CSSOMViewGeometry.opNeedsLayout(op.rawValue, node: node) }) { self.prepareRead() }
            } else {
                self.prepareRead()
            }
            return JeffJSHostActor.assumeIsolated {
                guard case .number(let v) = self.geometry.perform(op.rawValue, node: node, a: 0, b: 0, s1: nil, s2: nil) else { return 0 }
                return v
            }
        }
        hooks.computedStyle = { [weak self] id, property in
            guard let self else { return nil }
            self.prepareRead()
            return JeffJSHostActor.assumeIsolated {
                guard let style = self.geometry.snapshot.styles[id] else { return nil }
                if let value = style.cssValue(for: property) { return value }
                if transformFromRects, property == "transform" {
                    return style.computedTransformCSS(borderBox: self.geometry.snapshot.rects[id]?.size ?? .zero)
                }
                return nil
            }
        }
        guard full else { return }
        hooks.clippedBounds = { [weak self] node, root in
            guard let self else { return nil }
            if observerReadsPublished { self.adopt() } else { self.prepareRead() }
            return JeffJSHostActor.assumeIsolated { self.geometry.justClippedBounds(node, root: root) }
        }
        hooks.potentiallyScrollableBodyAxes = { [weak self] node in
            guard let self else { return [] }
            self.prepareRead()
            return JeffJSHostActor.assumeIsolated { self.geometry.justPotentiallyScrollableBodyAxes(node) }
        }
        hooks.offsetParent = { [weak self] node in
            guard let self else { return nil }
            self.prepareRead()
            return JeffJSHostActor.assumeIsolated { self.geometry.offsetParent(node) }
        }
    }

    private static func op(_ metric: JustElementMetric) -> CSSOMViewGeometry.Op {
        switch metric {
        case .offsetTop: return .offsetTop
        case .offsetLeft: return .offsetLeft
        case .offsetWidth: return .offsetWidth
        case .offsetHeight: return .offsetHeight
        case .clientTop: return .clientTop
        case .clientLeft: return .clientLeft
        case .clientWidth: return .clientWidth
        case .clientHeight: return .clientHeight
        case .scrollTop: return .scrollTop
        case .scrollLeft: return .scrollLeft
        case .scrollWidth: return .scrollWidth
        case .scrollHeight: return .scrollHeight
        }
    }

    /// The latest published layout, handed over under a lock (the browser's `LayoutInbox`, which lives in
    /// ScriptEngine.swift and is not in the package).
    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var snapshot: CSSOMViewGeometry.Snapshot?
        func store(_ s: CSSOMViewGeometry.Snapshot) { lock.lock(); snapshot = s; lock.unlock() }
        func take() -> CSSOMViewGeometry.Snapshot? {
            lock.lock(); defer { lock.unlock() }
            let s = snapshot; snapshot = nil
            return s
        }
    }
}
#endif
