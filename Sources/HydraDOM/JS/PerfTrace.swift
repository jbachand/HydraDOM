import Foundation
import os.log
#if canImport(UIKit)
import UIKit
#endif

/// Load-timeline instrument for the performance sweep.
///
/// **Off by default.** `HYDRADOM_PERF_TRACE=1` in the process environment turns it on
/// (simulator: `SIMCTL_CHILD_RN_PERF_TRACE=1`; device: `devicectl … process launch
/// --environment-variables '{"HYDRADOM_PERF_TRACE":"1"}'` or `xctrace record --env`).
/// Every call below is a single `guard enabled` when it is off.
///
/// Prints one greppable line per event to stdout (events are mirrored to os_log, subsystem `HydraDOM`):
///
///     [PerfTrace] +<ms since load start> @<uptime ms> <event>
///
/// and, at +2/5/10/20/30/60/90 s after each load start (and on demand), a
/// `[PerfTrace] summary` block: per-phase counters (count, total ms, max ms),
/// main-thread hangs, process memory (phys_footprint + peak) and whatever the
/// registered providers report (cache sizes, JeffJS heap, view counts).
///
/// Main-thread hangs: a `CFRunLoopObserver` on the main run loop measures every
/// busy stretch (after-waiting → before-waiting, i.e. between two chances for Core
/// Animation to commit a frame). A stretch over `HYDRADOM_PERF_HANG_MS` (default 250)
/// prints `[PerfTrace] hang <ms> from +a to +b` — map it onto a Time Profiler trace
/// by the `@uptime` stamps. Lives in `JS/` so the boot harness compiles it too.
nonisolated enum PerfTrace {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_PERF_TRACE"] == "1"
    static let hangThresholdMs: Double = {
        Double(ProcessInfo.processInfo.environment["HYDRADOM_PERF_HANG_MS"] ?? "") ?? 250
    }()

    private static let lock = NSLock()
    nonisolated(unsafe) private static var t0: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    nonisolated(unsafe) private static var generation = 0
    nonisolated(unsafe) private static var counters: [String: (count: Int, totalMs: Double, maxMs: Double)] = [:]
    nonisolated(unsafe) private static var hangs: [(startMs: Double, ms: Double)] = []
    nonisolated(unsafe) private static var providers: [String: () -> String] = [:]
    nonisolated(unsafe) private static var hangMonitorInstalled = false
    /// External stylesheets in the style map most recently published (so a paint
    /// can say whether it showed the page with or without its CSS).
    nonisolated(unsafe) static var publishedExternalSheets = 0
    nonisolated(unsafe) static var firstPaintMs: Double?

    static var sinceLoadMs: Double { (CFAbsoluteTimeGetCurrent() - t0) * 1000 }

    /// A new navigation: resets the counters, arms the summaries.
    static func markLoadStart(_ label: String) {
        guard enabled else { return }
        lock.lock()
        t0 = CFAbsoluteTimeGetCurrent()
        generation += 1
        counters.removeAll()
        hangs.removeAll()
        publishedExternalSheets = 0
        firstPaintMs = nil
        let gen = generation
        lock.unlock()
        installHangMonitorIfNeeded()
        event("load-start \(label)")
        lock.lock(); mainBusyMs = 0; lock.unlock()
        for s in [2, 5, 10, 20, 30, 40, 50, 60, 90] {
            scheduleSummary("t+\(s)s", generation: gen, after: Double(s))
        }
    }

    /// A summary block costs the main thread 40–180 ms (its providers walk the model); one that fell inside a
    /// `smoothScroll` session was counted as dropped frames (perf fix, scroll flushes) — it waits for the session to
    /// end.
    private static func scheduleSummary(_ label: String, generation gen: Int, after seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            lock.lock(); let same = generation == gen; lock.unlock()
            guard same else { return }
            #if canImport(UIKit)
            if MainActor.assumeIsolated({ ScrollFrameMonitor.shared.isActive }) {
                scheduleSummary(label, generation: gen, after: 0.25)
                return
            }
            #endif
            summary(label)
        }
    }

    static func event(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        let line = String(format: "[PerfTrace] +%.1f @%.1f %@%@",
                          sinceLoadMs, ProcessInfo.processInfo.systemUptime * 1000,
                          Thread.isMainThread ? "" : "(bg) ", message())
        print(line)
        fflush(stdout)
        // Mirrored to os_log so an Instruments trace (`--instrument os_log`) carries
        // the same timeline as the stdout of a `devicectl --console` run.
        os_log(.default, log: osLog, "%{public}@", line)
    }
    private static let osLog = OSLog(subsystem: "HydraDOM", category: "PerfTrace")

    /// Accumulates one sample of a phase (`cascade.full`, `layout`, `paint.full` …).
    static func count(_ key: String, ms: Double) {
        guard enabled else { return }
        lock.lock()
        var c = counters[key] ?? (0, 0, 0)
        c.count += 1
        c.totalMs += ms
        c.maxMs = max(c.maxMs, ms)
        counters[key] = c
        lock.unlock()
    }

    /// A copy of every phase counter (scroll sessions diff two of them).
    static func counterSnapshot() -> [String: (count: Int, totalMs: Double, maxMs: Double)] {
        guard enabled else { return [:] }
        lock.lock(); defer { lock.unlock() }
        return counters
    }

    /// Times `body` into `key` (and returns its value).
    @inline(__always)
    static func measure<T>(_ key: String, _ body: () throws -> T) rethrows -> T {
        guard enabled else { return try body() }
        let s = CFAbsoluteTimeGetCurrent()
        defer { count(key, ms: (CFAbsoluteTimeGetCurrent() - s) * 1000) }
        return try body()
    }

    /// A named line of extra state for the summary (cache sizes, heap stats).
    static func registerProvider(_ name: String, _ provider: @escaping () -> String) {
        guard enabled else { return }
        lock.lock(); providers[name] = provider; lock.unlock()
    }

    static func summary(_ label: String) {
        guard enabled else { return }
        lock.lock()
        let snapshot = counters.sorted { $0.value.totalMs > $1.value.totalMs }
        let hangList = hangs
        let provs = providers.sorted { $0.key < $1.key }
        lock.unlock()
        event("summary \(label) BEGIN")
        for (k, v) in snapshot {
            print(String(format: "[PerfTrace]   phase %@ n=%d total=%.1fms max=%.1fms", k, v.count, v.totalMs, v.maxMs))
        }
        // Main-thread busy time since the load started (every run-loop wake
        // until the next sleep): busy % over a window = delta busy / delta t.
        lock.lock(); let busy = mainBusyMs; lock.unlock()
        print(String(format: "[PerfTrace]   mainBusy total=%.1fms of %.1fms (%.1f%%)", busy, sinceLoadMs, 100 * busy / max(1, sinceLoadMs)))
        let hangTotal = hangList.reduce(0) { $0 + $1.ms }
        print(String(format: "[PerfTrace]   hangs n=%d total=%.0fms (>%.0fms): %@", hangList.count, hangTotal, hangThresholdMs,
                     hangList.map { String(format: "%.0f@+%.0f", $0.ms, $0.startMs) }.joined(separator: " ")))
        let mem = memoryFootprint()
        print(String(format: "[PerfTrace]   memory footprint=%.1fMB peak=%.1fMB resident=%.1fMB",
                     mem.footprint / 1_048_576, mem.peak / 1_048_576, mem.resident / 1_048_576))
        print("[PerfTrace]   device \(deviceState())")
        for (name, p) in provs {
            print("[PerfTrace]   \(name) \(p())")
        }
        if let fp = firstPaintMs { print(String(format: "[PerfTrace]   firstPaint=+%.1fms", fp)) }
        event("summary \(label) END")
    }

    /// Thermal state + battery (the sweep records them per run).
    static func deviceState() -> String {
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        var battery = "n/a"
        #if canImport(UIKit) && !os(watchOS)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UIDevice.current.isBatteryMonitoringEnabled = true
                let level = UIDevice.current.batteryLevel
                let st = UIDevice.current.batteryState
                battery = String(format: "%.0f%% %@", level * 100,
                                 st == .charging ? "charging" : st == .full ? "full" : st == .unplugged ? "unplugged" : "unknown")
            }
        }
        #endif
        return "thermal=\(thermal) battery=\(battery) lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled)"
    }

    // MARK: Memory

    static func memoryFootprint() -> (footprint: Double, peak: Double, resident: Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, 0, 0) }
        return (Double(info.phys_footprint), Double(info.ledger_phys_footprint_peak), Double(info.resident_size))
    }

    // MARK: View / layer counts

    #if canImport(UIKit) && !os(watchOS)
    /// (views, layers) under `root`, iteratively.
    @MainActor static func viewAndLayerCount(_ root: UIView) -> (views: Int, layers: Int) {
        var views = 0
        var stack: [UIView] = [root]
        while let v = stack.popLast() { views += 1; stack.append(contentsOf: v.subviews) }
        var layers = 0
        var lstack: [CALayer] = [root.layer]
        while let l = lstack.popLast() { layers += 1; if let s = l.sublayers { lstack.append(contentsOf: s) } }
        return (views, layers)
    }

    /// Paint inventory of a view tree (perf fix "viewport-scoped views"): how many
    /// views draw their own content (`draw(_:)` overridden: text runs, borders,
    /// markers), how many of those are `InlineTextRunView`s, and an estimate of the
    /// backing-store bytes they need once Core Animation displays them
    /// (bounds x screen scale^2 x 4 bytes; hidden subtrees skipped).
    @MainActor static func paintInventory(_ root: UIView) -> String {
        let base = class_getMethodImplementation(UIView.self, #selector(UIView.draw(_:)))
        var drawsCache: [ObjectIdentifier: Bool] = [:]
        let scale = Double(UIScreen.main.scale)
        var drawing = 0, textRuns = 0, multiRunParents = 0, extraRuns = 0
        var biggest: [(String, CGSize)] = []
        var firstRunFormat = ""
        var bytes = 0.0
        var stack: [UIView] = [root]
        while let v = stack.popLast() {
            if v.isHidden { continue }
            let cls: AnyClass = type(of: v)
            let key = ObjectIdentifier(cls)
            let draws: Bool
            if let c = drawsCache[key] { draws = c } else {
                draws = class_getMethodImplementation(cls, #selector(UIView.draw(_:))) != base
                drawsCache[key] = draws
            }
            if draws {
                drawing += 1
                if String(describing: cls) == "InlineTextRunView" {
                    textRuns += 1
                    if firstRunFormat.isEmpty { firstRunFormat = v.layer.contentsFormat.rawValue }
                }
                if v.bounds.width * v.bounds.height > (biggest.last?.1).map({ $0.width * $0.height }) ?? 0 || biggest.count < 3 {
                    biggest.append((String(describing: cls), v.bounds.size))
                    biggest.sort { $0.1.width * $0.1.height > $1.1.width * $1.1.height }
                    if biggest.count > 3 { biggest.removeLast() }
                }
                let b = v.bounds
                let w = b.width.isFinite ? min(max(0, Double(b.width)), 100_000) : 0
                let h = b.height.isFinite ? min(max(0, Double(b.height)), 100_000) : 0
                // A tiled text run (perf fix "tall units split into bands") holds
                // only the bands near the viewport.
                if let tiled = v.layer.value(forKey: "rnTiledBackingBytes") as? NSNumber {
                    bytes += tiled.doubleValue
                } else {
                    bytes += w * h * scale * scale * 4
                }
            }
            let runKids = v.subviews.reduce(0) { $0 + (String(describing: type(of: $1)) == "InlineTextRunView" ? 1 : 0) }
            if runKids > 1 { multiRunParents += 1; extraRuns += runKids - 1 }
            stack.append(contentsOf: v.subviews)
        }
        return "drawingViews=\(drawing) textRuns=\(textRuns) \(biggest.map { "big=\($0.0)@\(String(format: "%.0f", Double($0.1.width)))x\(String(format: "%.0f", Double($0.1.height)))" }.joined(separator: ",")) fmt=\(firstRunFormat) multiRunParents=\(multiRunParents) extraRuns=\(extraRuns) backingEstMB=\(Int(bytes / 1_048_576))"
    }
    #endif

    // MARK: Hang monitor

    nonisolated(unsafe) private static var busySince: CFAbsoluteTime = 0
    /// Sum of every main-thread busy stretch since the load start.
    nonisolated(unsafe) private static var mainBusyMs: Double = 0

    private static func installHangMonitorIfNeeded() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { installHangMonitorIfNeeded() }
            return
        }
        guard !hangMonitorInstalled else { return }
        hangMonitorInstalled = true
        busySince = CFAbsoluteTimeGetCurrent()
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeWaiting]
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activities.rawValue, true, Int.max) { _, activity in
            let now = CFAbsoluteTimeGetCurrent()
            if activity == .afterWaiting {
                busySince = now
            } else if activity == .beforeWaiting {
                let ms = (now - busySince) * 1000
                lock.lock(); mainBusyMs += ms; lock.unlock()
                if ms >= hangThresholdMs {
                    lock.lock()
                    let startMs = (busySince - t0) * 1000
                    hangs.append((startMs, ms))
                    lock.unlock()
                    print(String(format: "[PerfTrace] +%.1f @%.1f hang %.0fms from +%.1f to +%.1f",
                                 (now - t0) * 1000, ProcessInfo.processInfo.systemUptime * 1000,
                                 ms, startMs, (now - t0) * 1000))
                    fflush(stdout)
                    os_log(.default, log: osLog, "hang %{public}@ms from +%{public}@", String(format: "%.0f", ms), String(format: "%.1f", startMs))
                }
                busySince = now
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        installMainHeartbeatIfRequested()
    }

    /// `HYDRADOM_PROBE_MAIN=1`: an 8 ms main-queue heartbeat. Once a second it prints `[Probe] main heartbeat: n ticks, max
    /// gap X ms, over 50 ms: k` — how late the main thread ran a tick that should take 8 ms: the responsiveness the
    /// page thread is meant to keep while a long script runs. The run-loop hang list above says how long main was busy;
    /// this says how late input would have been served.
    private static func installMainHeartbeatIfRequested() {
        guard ProcessInfo.processInfo.environment["HYDRADOM_PROBE_MAIN"] == "1" else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        nonisolated(unsafe) var last = CFAbsoluteTimeGetCurrent()
        nonisolated(unsafe) var windowStart = last
        nonisolated(unsafe) var ticks = 0, maxGap = 0.0, late = 0
        timer.schedule(deadline: .now() + .milliseconds(8), repeating: .milliseconds(8), leeway: .milliseconds(1))
        timer.setEventHandler {
            let now = CFAbsoluteTimeGetCurrent()
            let gap = (now - last) * 1000
            last = now
            ticks += 1
            maxGap = max(maxGap, gap)
            if gap > 50 { late += 1 }
            if now - windowStart >= 1 {
                print(String(format: "[Probe] +%.1f main heartbeat: %d ticks, max gap %.0f ms, over 50 ms: %d",
                             (now - t0) * 1000, ticks, maxGap, late))
                fflush(stdout)
                windowStart = now; ticks = 0; maxGap = 0; late = 0
            }
        }
        timer.resume()
        heartbeat = timer
    }
    nonisolated(unsafe) private static var heartbeat: DispatchSourceTimer?
}

// MARK: Scroll frame pacing (perf fix: async style/layout with a double-buffered snapshot)

extension PerfTrace {
    /// Main-thread busy time since the load start, including the busy stretch
    /// in progress (the caller runs inside one). Main thread only.
    static func mainBusyNowMs() -> Double {
        lock.lock(); let busy = mainBusyMs; lock.unlock()
        guard hangMonitorInstalled else { return busy }
        return busy + max(0, (CFAbsoluteTimeGetCurrent() - busySince) * 1000)
    }

    /// Set while the renderer dispatches a native `scroll` event into JS (`ScriptEngine.dispatchScroll`): a forced
    /// style/layout flush that does real work inside it is logged (`scroll handler forced flush`).
    nonisolated(unsafe) static var inScrollDispatch = false
}

#if canImport(UIKit)
/// `HYDRADOM_PERF_TRACE=1`: frame pacing while a scripted scroll runs (the
/// `smoothScroll` auto action). A `CADisplayLink` on the main run loop measures
/// every frame interval; an interval > 20 ms is a dropped frame (the main
/// thread missed a 60 Hz vsync). Per frame it also takes the main thread's busy
/// time (the run-loop observer's busy stretches) — the occupancy. At the end it
/// prints one `[PerfTrace] scroll-frames` line plus the phase counters that moved
/// during the session (forced flushes, background passes, materialisation, the
/// JS `scroll` dispatch).
@MainActor final class ScrollFrameMonitor: NSObject {
    static let shared = ScrollFrameMonitor()
    private var link: CADisplayLink?
    private var label = ""
    private var startTime: CFTimeInterval = 0
    private var lastTimestamp: CFTimeInterval = 0
    private var lastBusy: Double = 0
    private var busyAtStart: Double = 0
    private var deltas: [Double] = []
    private var busyPerFrame: [Double] = []
    private var countersAtStart: [String: (count: Int, totalMs: Double, maxMs: Double)] = [:]
    /// The counters at the previous tick, and what moved during each dropped frame (perf fix, scroll flushes, per-frame
    /// attribution).
    private var countersAtTick: [String: (count: Int, totalMs: Double, maxMs: Double)] = [:]
    private var dropNotes: [String] = []

    var isActive: Bool { link != nil }

    func begin(_ label: String) {
        guard PerfTrace.enabled else { return }
        if link != nil { _ = end() }
        self.label = label
        deltas.removeAll(keepingCapacity: true)
        busyPerFrame.removeAll(keepingCapacity: true)
        startTime = CACurrentMediaTime()
        lastTimestamp = 0
        busyAtStart = PerfTrace.mainBusyNowMs()
        lastBusy = busyAtStart
        countersAtStart = PerfTrace.counterSnapshot()
        countersAtTick = countersAtStart
        dropNotes.removeAll()
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        if #available(iOS 15.0, tvOS 15.0, *) {
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        } else {
            l.preferredFramesPerSecond = 60
        }
        l.add(to: .main, forMode: .common)
        link = l
        PerfTrace.event("scroll-frames begin \(label)")
    }

    @objc private func tick(_ l: CADisplayLink) {
        let busy = PerfTrace.mainBusyNowMs()
        let now = PerfTrace.counterSnapshot()
        if lastTimestamp > 0 {
            let delta = (l.timestamp - lastTimestamp) * 1000
            deltas.append(delta)
            busyPerFrame.append(max(0, busy - lastBusy))
            if delta > 20, dropNotes.count < 60 {
                // What ran during this dropped frame (counters nest: a refresh
                // includes its flush), largest first.
                var parts: [(String, Double)] = []
                for (k, v) in now {
                    let before = countersAtTick[k]
                    let dt = v.totalMs - (before?.totalMs ?? 0)
                    if v.count > (before?.count ?? 0), dt >= 0.5 { parts.append((k, dt)) }
                }
                parts.sort { $0.1 > $1.1 }
                dropNotes.append(String(format: "@%.0f %.0fms busy=%.0f: ", (l.timestamp - startTime) * 1000, delta, max(0, busy - lastBusy))
                    + parts.prefix(7).map { $0.0 + "=" + String(format: "%.1f", $0.1) }.joined(separator: " "))
            }
        }
        countersAtTick = now
        lastTimestamp = l.timestamp
        lastBusy = busy
    }

    /// Stops the session and prints its summary line; returns it.
    @discardableResult
    func end() -> String {
        guard let l = link else { return "" }
        l.invalidate()
        link = nil
        let wallMs = (CACurrentMediaTime() - startTime) * 1000
        let busyMs = PerfTrace.mainBusyNowMs() - busyAtStart
        let dropped = deltas.filter { $0 > 20 }
        // Frames the display could have shown but the main thread missed:
        // an interval of n vsyncs drops n - 1.
        let missedVsyncs = deltas.reduce(0) { $0 + max(0, Int(($1 / 16.667).rounded()) - 1) }
        func pct(_ xs: [Double], _ p: Double) -> Double {
            guard !xs.isEmpty else { return 0 }
            let s = xs.sorted()
            return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
        }
        let occupancy = busyPerFrame.isEmpty ? 0 : 100 * busyPerFrame.reduce(0, +) / max(1, deltas.reduce(0, +))
        let line = String(format: "scroll-frames %@ frames=%d dropped=%d (>20ms) missedVsyncs=%d maxFrame=%.1fms p95Frame=%.1fms wall=%.0fms mainBusy=%.0fms (%.1f%%) occupancy/frame mean=%.1f%% p50=%.1fms p95=%.1fms max=%.1fms",
                          label, deltas.count, dropped.count, missedVsyncs, deltas.max() ?? 0, pct(deltas, 0.95),
                          wallMs, busyMs, 100 * busyMs / max(1, wallMs), occupancy,
                          pct(busyPerFrame, 0.5), pct(busyPerFrame, 0.95), busyPerFrame.max() ?? 0)
        PerfTrace.event(line)
        if !dropped.isEmpty {
            PerfTrace.event("scroll-frames dropped intervals ms: " + dropped.prefix(40).map { String(format: "%.0f", $0) }.joined(separator: " "))
        }
        // What ran on the main thread during the session.
        let now = PerfTrace.counterSnapshot()
        var moved: [String] = []
        for (k, v) in now.sorted(by: { $0.key < $1.key }) {
            let before = countersAtStart[k] ?? (0, 0, 0)
            guard v.count > before.count else { continue }
            moved.append(String(format: "%@ n=%d total=%.1fms", k, v.count - before.count, v.totalMs - before.totalMs))
        }
        if !moved.isEmpty { PerfTrace.event("scroll-frames phases: " + moved.joined(separator: " | ")) }
        for note in dropNotes { PerfTrace.event("scroll-frames drop " + note) }
        return line
    }
}
#endif

#if canImport(UIKit) && !os(watchOS)
/// `HYDRADOM_PERF_TRACE=1 HYDRADOM_PERF_CENSUS=1` (per-frame repaint fix): one `[FrameCensus]` line per second of wall time from
/// the load start — display frames seen by a 60 Hz `CADisplayLink`, dropped ones (> 20 ms), the main thread's busy
/// share, every PerfTrace counter that moved in that second (`js.rAF`, `js.timer`, `refresh(total)`,
/// `render.commit(*)`, `paint.patch`, `paint.full`, `patch.refused(*)`, `flushLayout.*`, `canvas.*`, …) and what the
/// page's DOM mutation batches touched (`mut.<tag>[attr,…]`, `mut.<tag>(children)`, `mut.#text`), so a per-frame
/// repaint shows its feeder. Measurement only.
@MainActor final class FrameCensus: NSObject {
    static let shared = FrameCensus()
    static let enabled = PerfTrace.enabled && ProcessInfo.processInfo.environment["HYDRADOM_PERF_CENSUS"] == "1"
    private var link: CADisplayLink?
    private var windowStart: CFTimeInterval = 0
    private var lastTimestamp: CFTimeInterval = 0
    private var frames = 0, dropped = 0, missed = 0
    private var maxFrame: Double = 0
    private var busyAtWindow: Double = 0
    private var countersAtWindow: [String: (count: Int, totalMs: Double, maxMs: Double)] = [:]
    private var second = 0
    /// Attributes / child counts as the census last saw them (diagnostic copy).
    private var seenAttributes: [UUID: [String: String]] = [:]
    private var seenChildren: [UUID: Int] = [:]

    func start() {
        guard Self.enabled else { return }
        link?.invalidate()
        seenAttributes.removeAll(); seenChildren.removeAll()
        second = 0; frames = 0; dropped = 0; missed = 0; maxFrame = 0
        windowStart = CACurrentMediaTime(); lastTimestamp = 0
        busyAtWindow = PerfTrace.mainBusyNowMs()
        countersAtWindow = PerfTrace.counterSnapshot()
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
    }

    /// A DOM mutation batch from page script (diagnostic: names what changed).
    func noteMutations(_ ids: Set<UUID>, document: HNode?) {
        guard Self.enabled, let document, !ids.isEmpty else { return }
        PerfTrace.count("mut.batch", ms: 0)
        var found: [HNode] = []
        var stack: [HNode] = [document]
        var remaining = ids.count
        while remaining > 0, let n = stack.popLast() {
            if ids.contains(n.id) { found.append(n); remaining -= 1 }
            stack.append(contentsOf: n.children)
        }
        PerfTrace.count("mut.nodes", ms: Double(ids.count))
        if remaining > 0 { PerfTrace.count("mut.detached", ms: Double(remaining)) }
        for n in found {
            if n.nodeType != .element { PerfTrace.count("mut.#text", ms: 0); continue }
            let tag = n.tagName ?? "?"
            let attrs = n.attributes
            let old = seenAttributes[n.id]
            seenAttributes[n.id] = attrs
            let kids = n.children.count
            let oldKids = seenChildren[n.id]
            seenChildren[n.id] = kids
            var parts: [String] = []
            if let old {
                var keys = Set(attrs.keys); keys.formUnion(old.keys)
                for k in keys.sorted() where attrs[k] != old[k] { parts.append(k) }
            } else { parts.append("first-seen") }
            if let oldKids, oldKids != kids { parts.append("(children)") }
            PerfTrace.count("mut.\(tag)[\(parts.isEmpty ? "same" : parts.joined(separator: ","))]", ms: 0)
        }
    }

    @objc private func tick(_ l: CADisplayLink) {
        if lastTimestamp > 0 {
            let delta = (l.timestamp - lastTimestamp) * 1000
            frames += 1
            maxFrame = max(maxFrame, delta)
            if delta > 20 { dropped += 1 }
            missed += max(0, Int((delta / 16.667).rounded()) - 1)
        }
        lastTimestamp = l.timestamp
        guard l.timestamp - windowStart >= 1 else { return }
        second += 1
        let busy = PerfTrace.mainBusyNowMs()
        let wall = (l.timestamp - windowStart) * 1000
        let now = PerfTrace.counterSnapshot()
        var moved: [String] = []
        for (k, v) in now.sorted(by: { $0.key < $1.key }) {
            let before = countersAtWindow[k] ?? (0, 0, 0)
            guard v.count > before.count, !k.hasPrefix("boot.") else { continue }
            let dt = v.totalMs - before.totalMs
            moved.append(dt >= 0.5 ? String(format: "%@=%d/%.0fms", k, v.count - before.count, dt) : "\(k)=\(v.count - before.count)")
        }
        print(String(format: "[FrameCensus] s=%d frames=%d dropped=%d missedVsyncs=%d maxFrame=%.0fms busy=%.0f%% | ",
                     second, frames, dropped, missed, maxFrame, 100 * (busy - busyAtWindow) / max(1, wall))
              + moved.joined(separator: " "))
        fflush(stdout)
        windowStart = l.timestamp
        frames = 0; dropped = 0; missed = 0; maxFrame = 0
        busyAtWindow = busy
        countersAtWindow = now
    }
}
#endif

/// Per-page JS boot timing (JS boot regression fix): `HYDRADOM_BOOT_TRACE=1` (or `HYDRADOM_PERF_TRACE=1`) prints `[Boot] <engine>
/// <phase> <ms>` for every phase of a page's JS engine start (engine.create, bridges, cookieJar, yield,
/// dynamic.build/eval, bundle.read/eval, surface.source/eval + `surface.<step>` from the pass's own marks,
/// poly.threadStart, poly.resumeWait, polyfills.wall, glue.main, surface.light, engine.ready, first.script) and feeds
/// the PerfTrace counter `boot.<phase>`. Kept here (not its own file) so the watch target, which lists JS/ files
/// explicitly, needs no project change.
nonisolated enum BootTrace {
    static let enabled: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["HYDRADOM_BOOT_TRACE"] == "1" || env["HYDRADOM_PERF_TRACE"] == "1"
    }()

    static func phase(_ engine: String, _ name: String, ms: Double) {
        guard enabled else { return }
        print("[Boot] \(engine) \(name) \(String(format: "%.1f", ms))")
        PerfTrace.count("boot.\(name)", ms: ms)
    }

    /// `phase(engine, name, since: start)`: the time since `start` (CFAbsoluteTime).
    static func phase(_ engine: String, _ name: String, since start: CFAbsoluteTime) {
        guard enabled else { return }
        phase(engine, name, ms: (CFAbsoluteTimeGetCurrent() - start) * 1000)
    }

    /// Splits `__rnBootMark(label)` calls of a JS pass into phases: each label's time is
    /// the time since the previous mark (the first since `begin`).
    final class Marks: @unchecked Sendable {
        private let lock = NSLock()
        private var last: CFAbsoluteTime
        private(set) var phases: [(String, Double)] = []
        init() { last = CFAbsoluteTimeGetCurrent() }
        func begin() { lock.lock(); last = CFAbsoluteTimeGetCurrent(); phases.removeAll(); lock.unlock() }
        func mark(_ label: String) {
            let now = CFAbsoluteTimeGetCurrent()
            lock.lock(); phases.append((label, (now - last) * 1000)); last = now; lock.unlock()
        }
        func flush(_ engine: String, prefix: String) {
            lock.lock(); let p = phases; phases.removeAll(); lock.unlock()
            for (label, ms) in p { BootTrace.phase(engine, "\(prefix).\(label)", ms: ms) }
        }
    }
}
