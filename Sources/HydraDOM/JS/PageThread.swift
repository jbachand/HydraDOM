import Foundation
import Synchronization

// The page thread.
//
// JeffJS page JavaScript and the DOM work it drives run on ONE persistent thread, `hydradom.page` (32 MB stack,
// userInitiated), so the main thread only paints, scrolls and handles input. Everything isolated to `JeffJSHostActor`
// (ScriptEngine, the engine's DOM/fetch/WebSocket bridges, the animation-frame clock, the geometry mirror) runs here;
// `PageThreadExecutor` is that actor's serial executor, installed with `JeffJSHost.install` before the first runtime
// exists.
//
//   HYDRADOM_PAGE_THREAD=1   page JS on the page thread (the watch default once proven)
//   HYDRADOM_PAGE_THREAD=0   nothing is installed: the host actor runs on the main actor's executor and every
//                      hop helper below runs its closure inline, exactly as before
//
// Rules: main never waits on this thread (post, or completion callbacks); this thread waits on main only
// through `HostHop.mainSync` (a geometry flush, a hit test), which a navigation abort wakes.
// A new page is started only after the previous page's runtime has been aborted (`PageAbort`).

nonisolated final class PageThreadExecutor: SerialExecutor, @unchecked Sendable {
    static let shared = PageThreadExecutor()

    private let lock = NSLock()
    private var jobs: [UnownedJob] = []
    private var runLoop: CFRunLoop?
    private var source: CFRunLoopSource?
    private(set) var thread: Thread?

    private init() {
        let ready = DispatchSemaphore(value: 0)
        let t = Thread { [unowned self] in
            PageThreadExecutor.pthread = pthread_self()
            var ctx = CFRunLoopSourceContext()
            ctx.info = Unmanaged.passUnretained(self).toOpaque()
            ctx.perform = { info in
                Unmanaged<PageThreadExecutor>.fromOpaque(info!).takeUnretainedValue().drain()
            }
            let src = CFRunLoopSourceCreate(nil, 0, &ctx)
            self.runLoop = CFRunLoopGetCurrent()
            self.source = src
            CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
            ready.signal()
            while true { CFRunLoopRunInMode(.defaultMode, 1_000_000, false) }
        }
        // Deep page recursion: a social site's renderer recurses past 10 000 JS frames on a comments page ("Maximum
        // call stack size exceeded" → black page). JS depth is bounded by this stack (`stack.maxCallDepth` is set far
        // above it); the reservation is virtual, pages touch what they use.
        #if os(watchOS)
        t.stackSize = 32 << 20
        #else
        t.stackSize = 512 << 20
        #endif
        t.qualityOfService = .userInitiated
        t.name = "hydradom.page"
        thread = t
        t.start()
        ready.wait()
    }

    /// The page thread, for `dumpStack()`.
    nonisolated(unsafe) static var pthread: pthread_t?

    /// Debugging a stuck page thread (device runs, `DeviceScript`): its native stack is printed to stdout
    /// (`[PageThread] stack:` + `backtrace_symbols_fd`) from a SIGUSR2 handler running on that thread.
    static func dumpStack() {
        guard let t = pthread else { return }
        signal(SIGUSR2) { _ in
            let msg = "[PageThread] stack:\n"
            _ = msg.withCString { write(1, $0, strlen($0)) }
            var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 128)
            let n = backtrace(&frames, 128)
            backtrace_symbols_fd(&frames, n, 1)
        }
        pthread_kill(t, SIGUSR2)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let u = UnownedJob(job)
        lock.lock(); jobs.append(u); lock.unlock()
        CFRunLoopSourceSignal(source)
        CFRunLoopWakeUp(runLoop)
    }

    private func drain() {
        while true {
            lock.lock()
            if jobs.isEmpty { lock.unlock(); return }
            let batch = jobs
            jobs.removeAll(keepingCapacity: true)
            lock.unlock()
            for j in batch {
                TaskClock.shared.enter()
                j.runSynchronously(on: asUnownedSerialExecutor())
                CanvasPresentGate.taskEnded()
                TaskClock.shared.leave()
            }
        }
    }

    func checkIsolated() {
        precondition(Thread.current === thread, "not on the page thread")
    }

    var isCurrent: Bool { Thread.current === thread }

    /// Gives back the dirty part of this thread's stack below the current frame (page thread only). A long, deep script
    /// (a retail site's recursive module code) dirties tens of MB of the 32 MB stack; the pages stay resident — and
    /// counted in the footprint — for the life of the process unless returned. Called at navigation, after a page's
    /// teardown.
    func trimStack() {
        guard isCurrent else { return }
        let t = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(t))
        let size = UInt(pthread_get_stacksize_np(t))
        var marker: UInt8 = 0
        let sp = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        let page = UInt(getpagesize())
        let low = ((top - size) + 4 * page + page - 1) & ~(page - 1)   // keep the guard end
        let high = (sp - 64 * 1024) & ~(page - 1)                      // keep the live frames and a margin
        guard high > low else { return }
        madvise(UnsafeMutableRawPointer(bitPattern: low), Int(high - low), MADV_FREE_REUSABLE)
    }
}

// MARK: - Engine selector (HOST-13, JeffJS docs/JUST_PORT.md)
//
// The app's JS engine choice, three-way: JeffJS / Just / JavaScriptCore. Persisted as `hydradom.jsEngine`
// ("JeffJS" | "Just" | "JSC", the drawer picker); the launch argument `-render.engine just|jeffjs|jsc` overrides it
// for one run without persisting (it is copied into the volatile argument domain at launch, so every reader of the
// setting sees it). Unset, the picker's stored default ("JSC") applies, as before.
//
// Choosing Just routes each call site that JustCompat covers to a Just runtime; every other site runs on JeffJS and
// logs why once per process (`[Engine] Just: <site> on JeffJS: <reason>`). `JSEngineSite` is the exact list.
// Old behaviour (lazy click / input engines always JavaScriptCore, the boot scene always JeffJS):
// `HYDRADOM_ENGINE_SELECTOR_LEGACY=1`.

nonisolated enum JSEngineKind: String, CaseIterable, Sendable {
    case jeffjs = "JeffJS"
    case just = "Just"
    case jsc = "JSC"

    /// The persisted choice (the drawer's engine picker).
    static let settingKey = "hydradom.jsEngine"
    /// `-render.engine just|jeffjs|jsc`: this launch only.
    static let launchKey = "render.engine"
    /// The engine when nothing is stored (the picker's AppStorage default).
    static let unsetDefault: JSEngineKind = .jsc
    /// `HYDRADOM_ENGINE_SELECTOR_LEGACY=1`: the pre-HOST-13 routing.
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_ENGINE_SELECTOR_LEGACY"] == "1"

    /// "JeffJS" / "jeffjs", "Just" / "just", "JSC" / "jsc" / "JavaScriptCore".
    init?(token: String) {
        switch token.trimmingCharacters(in: .whitespaces).lowercased() {
        case "jeffjs": self = .jeffjs
        case "just": self = .just
        case "jsc", "javascriptcore": self = .jsc
        default: return nil
        }
    }

    /// A stored picker value (unknown or empty = the unset default).
    static func resolve(_ stored: String?) -> JSEngineKind { stored.flatMap { JSEngineKind(token: $0) } ?? unsetDefault }

    /// The engine selected for this run: the launch argument if given, else the setting.
    static var selected: JSEngineKind { resolve(UserDefaults.standard.string(forKey: settingKey)) }

    /// Call once at launch, before anything reads the setting: `-render.engine <kind>` becomes this run's
    /// `hydradom.jsEngine` (argument domain: not written to disk; the picker's own writes are shadowed for
    /// this run, as with `-hydradom.jsEngine`).
    static func applyLaunchArgument() {
        let d = UserDefaults.standard
        let args = d.volatileDomain(forName: UserDefaults.argumentDomain)
        guard let raw = args[launchKey] as? String else { return }
        guard let kind = JSEngineKind(token: raw) else {
            print("[Engine] -\(launchKey) \(raw): unknown engine (just | jeffjs | jsc); using the setting")
            return
        }
        var merged = args
        merged[settingKey] = kind.rawValue
        d.setVolatileDomain(merged, forName: UserDefaults.argumentDomain)
        print("[Engine] -\(launchKey) \(raw): \(kind.label) for this launch")
    }

    var label: String {
        switch self {
        case .jeffjs: return "JeffJS"
        case .just: return "Just"
        case .jsc: return "JavaScriptCore"
        }
    }

    /// Page JS for this choice may run on the page thread (JeffJS's host actor): not JavaScriptCore.
    var allowsPageThread: Bool { self != .jsc }

    /// The engine `site` runs on for this choice. Just: the site's engine when JustCompat covers it, JeffJS
    /// otherwise (logged once per site with the reason). JeffJS and JavaScriptCore pass through.
    func engine(for site: JSEngineSite) -> JSEngineKind {
        guard self == .just else { return self }
        if site.runsOnJust { return .just }
        JSEngineSite.logFallback(site)
        return .jeffjs
    }

    /// What ScriptEngine (page scripts and everything it hosts) runs on for this choice.
    var pageEngine: JSEngineKind { engine(for: .pageScripts) }

    /// The drawer / build-info text: "Just (pages on JeffJS)" while page scripts fall back.
    var displayName: String {
        self == .just && pageEngine != .just ? "Just (pages on \(pageEngine.label))" : label
    }
}

/// Every place the app starts or names a JS engine, and whether the Just choice runs it on Just.
nonisolated enum JSEngineSite: String, CaseIterable, Sendable {
    /// HydraDOM v2's launch scene (`HydraBootHost`, boot.js): JustCompat eval / host function / timers.
    case hydraBoot = "HydraDOM boot scene"
    /// `ScriptEngine` for a page (renderengine.swift: the load, and the lazy engines of a click / input change).
    case pageScripts = "page scripts"
    /// Page JS on the page thread (`HostHop.configure`): the executor is JeffJS's host actor.
    case pageThread = "page thread (HostHop)"
    /// Dedicated workers (WebWorkers.swift: a JeffJSRuntime per worker).
    case workers = "dedicated workers"
    /// Service workers (ServiceWorkers.swift / ServiceWorkersGlue.swift).
    case serviceWorkers = "service workers"
    /// Same- and cross-origin iframe realms (JeffJSFrameRealms.swift, CrossOriginWindows.swift).
    case frames = "iframe realms"
    /// Back/forward cache (frozen JeffJS runtimes).
    case bfcache = "back/forward cache"
    /// The UA product token (` JeffJS/<hash>`; BrowserRequestHeaders.swift).
    case userAgentToken = "User-Agent product token"

    /// Covered by Just today: the boot scene (JustCompat); page scripts (HOST-08 `initializeJust`, only in builds
    /// with `HYDRADOM_ENGINE_JUST`: the load and the lazy click / input-change engines).
    var runsOnJust: Bool {
        switch self {
        case .hydraBoot: return !JSEngineKind.legacy
        case .pageScripts: return !JSEngineKind.legacy
        default: return false
        }
    }

    /// Why the Just choice runs this site on JeffJS.
    var fallbackReason: String {
        switch self {
        case .hydraBoot:
            return "HYDRADOM_ENGINE_SELECTOR_LEGACY=1"
        case .pageScripts:
            return "HYDRADOM_ENGINE_SELECTOR_LEGACY=1"
        case .pageThread:
            return "the page thread is JeffJSHostActor's executor (a JeffJS type); a Just page (initializeJust) runs on it too"
        case .workers:
            return "WebWorkers.swift makes a JeffJSRuntime per worker (HOST-10)"
        case .serviceWorkers:
            return "service workers run on JeffJS runtimes (HOST-10)"
        case .frames:
            return "frame realms are JeffJS realms of the page runtime (HOST-10)"
        case .bfcache:
            return "the cache freezes JeffJS runtimes; a Just page is not cached"
        case .userAgentToken:
            return "the UA keeps the ` JeffJS/<hash>` product token; Just has no token of its own yet"
        }
    }

    private static let logged = Mutex<Set<String>>([])

    /// Prints `[Engine] Just: <site> on JeffJS: <reason>` once per site per process.
    static func logFallback(_ site: JSEngineSite) {
        let first = logged.withLock { $0.insert(site.rawValue).inserted }
        if first { print("[Engine] Just: \(site.rawValue) on JeffJS: \(site.fallbackReason)") }
    }

    /// Logs the routing of every site for `kind` (launch): which run on Just, which fall back and why.
    static func logRouting(_ kind: JSEngineKind) {
        guard kind == .just else { print("[Engine] \(kind.label) selected"); return }
        let onJust = allCases.filter(\.runsOnJust).map(\.rawValue)
        print("[Engine] Just selected; on Just: \(onJust.isEmpty ? "none" : onJust.joined(separator: ", "))")
        for site in allCases where !site.runsOnJust { logFallback(site) }
    }
}

/// Process-wide page-thread switch and the hop helpers between main and the host actor.
nonisolated enum HostHop {
    /// `HYDRADOM_PAGE_THREAD` ("1" on, "0" off); `defaultOn` is the per-platform default.
    /// Settings drawer toggle "Run page scripts off the main thread" (default on). The executor is installed once at
    /// launch, so a change applies after a relaunch.
    static let settingKey = "HydraHostPageThread"
    static var settingEnabled: Bool {
        UserDefaults.standard.object(forKey: settingKey) == nil ? true : UserDefaults.standard.bool(forKey: settingKey)
    }

    /// `only` false (the phone running JavaScriptCore) keeps page JS on main whatever the switch says.
    static func configure(defaultOn: Bool, only: Bool = true) {
        configure(defaultOn: defaultOn, only: only, reason: only ? " (setting HydraHostPageThread / default)" : " (JavaScriptCore stays on main)")
    }

    /// HOST-13: the page thread for an engine choice (Just: its page engine; JavaScriptCore stays on main).
    static func configure(defaultOn: Bool, engine: JSEngineKind) {
        let page = engine.pageEngine
        if engine == .just, page != .just { _ = engine.engine(for: .pageThread) }   // logs the fallback
        configure(defaultOn: defaultOn, only: page.allowsPageThread,
                  reason: page.allowsPageThread ? " (setting HydraHostPageThread / default; engine \(engine.displayName))" : " (JavaScriptCore stays on main)")
    }

    private static func configure(defaultOn: Bool, only: Bool, reason: String) {
        let env = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_THREAD"]
        let on = only && (env.map { $0 == "1" } ?? defaultOn)
        print("[PageThread] page scripts run \(on ? "on the page thread (hydradom.page)" : "on the main thread")\(env != nil ? " (HYDRADOM_PAGE_THREAD=\(env!))" : reason)")
        guard on, JeffJSHost.usesMainExecutor else { return }
        JeffJSHost.install(PageThreadExecutor.shared)
    }

    /// Page JS runs off the main thread.
    static var threaded: Bool { !JeffJSHost.usesMainExecutor }

    /// The current thread is the one that runs host-actor code.
    static var onHostThread: Bool { threaded ? PageThreadExecutor.shared.isCurrent : Thread.isMainThread }

    /// A plain block on the host queue: main's queue unthreaded, the page thread otherwise
    /// (the replacement for `DispatchQueue.main.async` in engine code that schedules page JS).
    static func hostAsync(_ body: @escaping @Sendable () -> Void) {
        if threaded { Task { @JeffJSHostActor in body() } } else { DispatchQueue.main.async(execute: body) }
    }

    /// `DispatchQueue.main.async(execute: workItem)` for a work item that runs page JS.
    static func hostAsync(execute item: DispatchWorkItem) {
        if threaded { Task { @JeffJSHostActor in item.perform() } } else { DispatchQueue.main.async(execute: item) }
    }

    /// `HYDRADOM_STRICT_TIMERS=1` (experiment, off: no clear frame-rate gain on a social site Reels): page timers on strict 1
    /// ms-leeway sources instead of `asyncAfter` (GCD may fire those late by ~10 %).
    static let strictTimers = ProcessInfo.processInfo.environment["HYDRADOM_STRICT_TIMERS"] == "1"

    /// `DispatchQueue.main.asyncAfter(deadline:execute:)` for page JS. Cancelling `item` cancels it.
    static func hostAfter(_ deadline: DispatchTime, execute item: DispatchWorkItem) {
        if threaded {
            if strictTimers {
                // A one-shot strict source with 1 ms leeway: `asyncAfter` lets GCD coalesce by ~10 % of the delay, and
                // a social site's scheduler loop (setTimeout 50 → rAF) ran 8–15 ms late every turn.
                let t = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInitiated))
                t.schedule(deadline: deadline, leeway: .milliseconds(1))
                t.setEventHandler {
                    t.cancel()
                    Task { @JeffJSHostActor in item.perform() }
                }
                t.resume()
                return
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline) {
                Task { @JeffJSHostActor in item.perform() }
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: deadline, execute: item)
        }
    }

    /// A repeating timer whose handler runs page JS (`DispatchSource.makeTimerSource(queue: .main)`).
    static func hostTimer(_ handler: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
        if threaded {
            let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
            t.setEventHandler { Task { @JeffJSHostActor in handler() } }
            return t
        }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.setEventHandler(handler: handler)
        return t
    }

    /// Main -> page, fire and forget. Inline (as before) when the host actor is the main actor and we are on main.
    static func toHost(_ body: @escaping @JeffJSHostActor @Sendable () -> Void) {
        if !threaded && Thread.isMainThread {
            JeffJSHostActor.assumeIsolated { body() }
        } else {
            Task { @JeffJSHostActor in body() }
        }
    }

    /// Page -> main, fire and forget. Inline when already on main (unthreaded mode).
    static func toMain(_ body: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { body() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
        }
    }

    /// Main -> host with an immediate answer; only valid unthreaded (callers on main in thread mode must
    /// post and continue instead — main never waits on the page thread).
    static func hostNow<T>(_ body: @JeffJSHostActor () -> T) -> T {
        precondition(!threaded || onHostThread, "main may not wait on the page thread")
        return JeffJSHostActor.assumeIsolated { body() }
    }

    /// Page -> main with an answer: the page thread parks until main has run `body`; an aborted page
    /// (`token`) gets `fallback` and main skips the body. Inline when already on main.
    static func mainSync<T>(_ token: AbortToken?, fallback: @autoclosure () -> T, _ body: @escaping @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated { body() } }
        if token?.isAborted == true { return fallback() }
        let box = SyncBox<T>()
        token?.register(box)
        nonisolated(unsafe) let w = body
        DispatchQueue.main.async {
            if token?.isAborted == true { box.fulfil(nil) } else { box.fulfil(MainActor.assumeIsolated { w() }) }
        }
        let r = box.wait()
        token?.unregister(box)
        return r ?? fallback()
    }

    /// Page -> main, parked until main calls `done` (possibly much later, from another run-loop turn): main never
    /// blocks while it waits for helper threads. An aborted page wakes the wait; `done` is then a no-op.
    static func mainSyncDeferred(_ token: AbortToken?,
                                 _ body: @escaping @MainActor (_ done: @escaping @Sendable () -> Void) -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated { body({}) }; return }
        if token?.isAborted == true { return }
        let box = SyncBox<Bool>()
        token?.register(box)
        // An abort between the check above and `register` would never wake this box.
        if token?.isAborted == true { token?.unregister(box); return }
        nonisolated(unsafe) let w = body
        DispatchQueue.main.async {
            if token?.isAborted == true || token?.isRetired == true { box.fulfil(nil); return }
            MainActor.assumeIsolated { w { box.fulfil(true) } }
        }
        // Gives up once the page is retired (left): a `done` that never comes (a flush handed to a background pass the
        // navigation abandoned) parked the one page thread for good — every later page sat in js-init and no tap was
        // ever answered.
        _ = box.wait(until: { token?.isRetired == true })
        token?.unregister(box)
    }

    fileprivate final class SyncBox<T>: Wakeable, @unchecked Sendable {
        private let sem = DispatchSemaphore(value: 0)
        private var value: T?
        private var done = false
        private let lock = NSLock()
        func fulfil(_ v: T?) {
            lock.lock()
            if !done { value = v; done = true; lock.unlock(); sem.signal() } else { lock.unlock() }
        }
        func wake() { fulfil(nil) }
        /// A page thread parked on main for long is a hang worth naming (a social site's comments page sat in one): at
        /// 5 s, 20 s, 60 s… the waiting stack is printed (`[PageThread] parked …`), then the wait goes on.
        func wait(until giveUp: (() -> Bool)? = nil) -> T? {
            var waited: TimeInterval = 0, next: TimeInterval = 5
            while true {
                // With a give-up condition the wait is sliced (0.25 s) so the condition is seen without a wake.
                let slice = giveUp == nil ? next - waited : min(0.25, next - waited)
                if sem.wait(timeout: .now() + slice) == .success { break }
                waited += slice
                if let giveUp, giveUp() {
                    print("[PageThread] gave up a main-thread wait after \(String(format: "%.1f", waited)) s: the page was left")
                    fflush(stdout)
                    fulfil(nil)
                    _ = sem.wait(timeout: .now())
                    break
                }
                if waited >= next - 0.001 {
                    print("[PageThread] parked on main for \(Int(waited)) s\n" + Thread.callStackSymbols.prefix(24).joined(separator: "\n"))
                    fflush(stdout)
                    next = waited * 3
                }
            }
            return value
        }
    }
}

nonisolated protocol Wakeable: AnyObject { func wake() }

/// Per-engine navigation abort. Main sets it when the page is going away (Back, Stop, a new navigation):
/// the runtime's interrupt handler then ends the running task (the engine's uncatchable interrupt, not a
/// JS exception a `try/catch` could swallow) and any page-thread `mainSync` wait is woken.
nonisolated final class AbortToken: @unchecked Sendable {
    private let lock = NSLock()
    private var aborted = false
    private var waiters: [ObjectIdentifier: any Wakeable] = [:]

    var isAborted: Bool { lock.lock(); defer { lock.unlock() }; return aborted }

    /// The page was left (set by `ScriptEngine.shutdown` on main, at once; `abort()` may follow up to 150 ms later,
    /// after the unload steps). Work that would touch process-wide state belonging to the *current* page (the nested
    /// browsing-context store, canvas base URL, load-event gates) checks it, so a deferred callback of the old page
    /// that runs after the next page's reset cannot install the old page's frames and callbacks into the new one.
    var isRetired: Bool { lock.lock(); defer { lock.unlock() }; return retired || aborted }
    func retire() { lock.lock(); retired = true; lock.unlock() }
    private var retired = false

    func register(_ w: some Wakeable) { lock.lock(); waiters[ObjectIdentifier(w)] = w; lock.unlock() }
    func unregister(_ w: some Wakeable) { lock.lock(); waiters.removeValue(forKey: ObjectIdentifier(w)); lock.unlock() }

    func abort() {
        lock.lock(); aborted = true; let ws = Array(waiters.values); lock.unlock()
        for w in ws { w.wake() }
    }
}

/// Page -> main delivery that coalesces: items accumulate under a lock and one main-queue hop drains them
/// in order, so a hot loop on the page thread (DOM mutations, console output) never floods main with tasks.
/// Unthreaded (page JS on main) it behaves as before: `inlineWhenMain` runs the flush straight away,
/// otherwise it defers one main task per item (`Task { @MainActor }`).
nonisolated final class MainBatch<Item: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Item] = []
    private var scheduled = false
    private let inlineWhenMain: Bool
    private let flush: @MainActor @Sendable ([Item]) -> Void

    init(inlineWhenMain: Bool, flush: @escaping @MainActor @Sendable ([Item]) -> Void) {
        self.inlineWhenMain = inlineWhenMain
        self.flush = flush
    }

    func add(_ item: Item) {
        if !HostHop.threaded {
            let flush = self.flush
            if inlineWhenMain && Thread.isMainThread {
                MainActor.assumeIsolated { flush([item]) }
            } else {
                Task { @MainActor in flush([item]) }
            }
            return
        }
        lock.lock()
        pending.append(item)
        let needsHop = !scheduled
        scheduled = true
        lock.unlock()
        guard needsHop else { return }
        DispatchQueue.main.async { [self] in
            lock.lock()
            let items = pending
            pending.removeAll(keepingCapacity: true)
            scheduled = false
            lock.unlock()
            MainActor.assumeIsolated { flush(items) }
        }
    }

    /// Drops what has not been delivered (the page is gone).
    func discard() { lock.lock(); pending.removeAll(); lock.unlock() }
}

/// A value moved between threads by contract (the page is parked, or ownership is handed over).
nonisolated struct UncheckedSend<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

/// "The renderer's committed layout is current": mirrored by the model from its own dirtiness gate
/// (`flushLayoutForGeometryRead`'s `jsLayoutDirty || sheetsStale`, a pass in flight), read by the page thread so
/// layout-dependent reads on a clean document need no hop to main.
nonisolated final class LayoutCleanFlag: @unchecked Sendable {
    private let value = Atomic<Bool>(false)
    var isClean: Bool { value.load(ordering: .acquiring) }
    func set(_ v: Bool) { value.store(v, ordering: .releasing) }
    /// Clean but for a read flush whose geometry is already published to the engine (its "early wake"): the page's
    /// clean-read path accepts that too.
    private let butEarlyRead = Atomic<Bool>(false)
    var isCleanButEarlyRead: Bool { butEarlyRead.load(ordering: .acquiring) }
    func setCleanBut(earlyRead v: Bool) { butEarlyRead.store(v, ordering: .releasing) }
}

/// What the header's upper-right stats and the JS console's stats line show, published by the page thread at task
/// boundaries (at most ~4 Hz) so the UI reads it with no hop and never waits on a long task.
nonisolated struct EngineStatsSnapshot: Sendable {
    var activePoolCount = 0
    var totalBytecodeSize = 0
    var bytecodeCacheHits = 0
    /// `perfHeapStats` (malloc, GC objects, bytecode cache counters): refreshed only under HYDRADOM_PERF_TRACE.
    var heap = ""
    /// `CFAbsoluteTime` of the last publish (0 = never).
    var publishedAt: CFAbsoluteTime = 0
}

nonisolated final class EngineStatsCell: @unchecked Sendable {
    private let lock = NSLock()
    private var value = EngineStatsSnapshot()
    var snapshot: EngineStatsSnapshot { lock.lock(); defer { lock.unlock() }; return value }
    func store(_ v: EngineStatsSnapshot) { lock.lock(); value = v; lock.unlock() }
}

/// Page-thread task boundaries for the rendering-update cadence. `seq` counts finished executor jobs (a timer callback,
/// a script job, a fetch continuation: the page's "tasks"), `busySince` is the monotonic time the running job started
/// (0 = idle). Main reads both; only the page thread writes.
nonisolated final class TaskClock: @unchecked Sendable {
    static let shared = TaskClock()
    private let seqA = Atomic<Int>(0)
    private let busyA = Atomic<UInt64>(0)
    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    func enter() {
        let t = Self.now()
        busyA.store(t, ordering: .releasing)
        if GeoProfile.enabled { GeoProfile.shared.taskEnter(t) }
    }
    func leave() {
        seqA.add(1, ordering: .releasing); busyA.store(0, ordering: .releasing)
        if GeoProfile.enabled { GeoProfile.shared.taskLeave(Self.now()) }
    }
    var seq: Int { seqA.load(ordering: .acquiring) }
    var busySince: UInt64 { busyA.load(ordering: .acquiring) }
}

/// Atomic canvas presentation (2026-12-23; `CanvasBitmapStore.commitFrames`, HydraDOM/Core/CanvasSurface.swift).
/// The page-side canvas bridges (JeffJS `__rnCanvas`, Just's `JustPageCanvasHost`) call `noteDraw()`; at the end of
/// each page-thread job that drew, `taskEnded()` posts the store's commit to main, behind that job's draw hops, so
/// a canvas is shown only as a finished task left it. Off (draws push at once, as before) with the page thread off
/// or `HYDRADOM_CANVAS_ATOMIC_PRESENT_LEGACY=1`.
nonisolated enum CanvasPresentGate {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_ATOMIC_PRESENT_LEGACY"] == "1"
    /// `HYDRADOM_CANVAS_PRESENT_DEBUG=1`: `[CanvasPresent]` lines from the store.
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_PRESENT_DEBUG"] == "1"
    private static let drew = Atomic<Bool>(false)
    private static let drawSeqA = Atomic<Int>(0)
    /// Moves with every `noteDraw()` (the store's watchdog: no drawing for a while = the drawing task is over).
    static var drawSeq: Int { drawSeqA.load(ordering: .relaxed) }
    /// The store's commit (set when the store is made, on main).
    nonisolated(unsafe) static var commit: (@MainActor () -> Void)?
    /// A bridge that queues its commands (Just's `JustPageCanvasHost`) puts the task end in its queue instead
    /// (true = taken), so the commit runs after that task's queued commands and before the next task's.
    nonisolated(unsafe) static var commitRoute: (() -> Bool)?

    /// Canvases present at task ends (page JS off main and not legacy).
    static var active: Bool { !legacy && HostHop.threaded }

    /// A page-side bridge sent drawing (any thread; one relaxed store).
    static func noteDraw() { drew.store(true, ordering: .relaxed); drawSeqA.add(1, ordering: .relaxed) }

    /// Page thread, after each job, and after each animation frame (the frame clock's display link fires on the
    /// page thread's run loop, outside any executor job).
    static func taskEnded() {
        guard drew.load(ordering: .relaxed), drew.exchange(false, ordering: .acquiringAndReleasing) else { return }
        guard active, let commit else { return }
        if let route = commitRoute, route() { return }
        nonisolated(unsafe) let c = commit
        HostHop.toMain { c() }
    }
}

/// "Rendering opportunity" gate (HTML "update the rendering": style, layout and paint run after a task, not in
/// the middle of one). Main asks it at each display frame before a mutation-driven refresh. Open when the page
/// thread is idle, when a job finished since the last update and the running one has just started (a boundary),
/// or when `progressMs` passed since the last update (long tasks still show progress).
/// `HYDRADOM_RENDER_CADENCE=0` = always open (A/B); `HYDRADOM_RENDER_PROGRESS_MS` (default 1500: each progress update during a long task costs a background full-layout pass).
nonisolated struct RenderCadenceGate {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_RENDER_CADENCE"] != "0"
    static let progressNs: UInt64 = (UInt64(ProcessInfo.processInfo.environment["HYDRADOM_RENDER_PROGRESS_MS"] ?? "") ?? 1500) * 1_000_000
    static let boundaryWindowNs: UInt64 = 8_000_000
    private var lastUpdate: UInt64 = 0
    private var lastSeq = -1
    private(set) var deferred = 0

    /// True = run the update now (and note it).
    mutating func open() -> Bool {
        let clock = TaskClock.shared
        let now = TaskClock.now()
        let busy = clock.busySince
        let seq = clock.seq
        let go = busy == 0
            || now &- lastUpdate >= Self.progressNs
            || (seq != lastSeq && now &- busy < Self.boundaryWindowNs)
        if go { lastUpdate = now; lastSeq = seq } else { deferred += 1 }
        return go
    }
}
