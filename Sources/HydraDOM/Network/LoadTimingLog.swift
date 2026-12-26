import Foundation

/// Where a navigation's time goes, one greppable line per milestone (TTFB / first-paint work, 2026-10-16).
///
/// **Off by default.** `HYDRADOM_LOAD_TIMING=1` (or `HYDRADOM_PERF_TRACE=1`). Every line is relative to the moment the
/// navigation was *requested* (the tap / submit that bumped the session, else `load()`'s entry):
///
///     [LoadTiming] +<ms> <milestone> <detail>
///     [LoadTiming] breakdown request=<ms> dns=<ms> connect=<ms> tls=<ms> wait=<ms> download=<ms> parse=<ms> …
///
/// `request` = requested → the document request left (debounce, teardown, …: our side), `wait` = request sent →
/// first byte (the server), `download` = first → last byte, then our parse / sheets / paint.
nonisolated enum LoadTimingLog {
    static let enabled: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["HYDRADOM_LOAD_TIMING"] == "1" || env["HYDRADOM_LOAD_TIMING"] == "2" || env["HYDRADOM_PERF_TRACE"] == "1"
    }()

    private static let lock = NSLock()
    nonisolated(unsafe) private static var t0: CFAbsoluteTime = 0
    nonisolated(unsafe) private static var requestedAt: CFAbsoluteTime?
    nonisolated(unsafe) private static var seen: Set<String> = []

    /// The navigation was asked for (before SwiftUI, debounce and teardown).
    static func requested() {
        guard enabled else { return }
        lock.lock(); requestedAt = CFAbsoluteTimeGetCurrent(); lock.unlock()
    }

    /// `load()` started: the origin is the request moment when one was noted in the last 5 s.
    static func begin(_ url: String) {
        guard enabled else { return }
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if let r = requestedAt, now - r < 5 { t0 = r } else { t0 = now }
        requestedAt = nil
        seen.removeAll()
        lock.unlock()
        mark("load()", url)
        if stallLog { watchMainStalls(until: now + 5) }
    }

    /// `HYDRADOM_LOAD_TIMING=2`: also every main-thread stall ≥ 30 ms in the first 5 s of a load
    /// (`[LoadTiming] +<end ms> main busy <ms>`), from a 4 ms main-queue heartbeat.
    static let stallLog = ProcessInfo.processInfo.environment["HYDRADOM_LOAD_TIMING"] == "2"
    nonisolated(unsafe) private static var heartbeat: DispatchSourceTimer?

    private static func watchMainStalls(until end: CFAbsoluteTime) {
        heartbeat?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        nonisolated(unsafe) var last = CFAbsoluteTimeGetCurrent()
        timer.schedule(deadline: .now() + .milliseconds(4), repeating: .milliseconds(4), leeway: .milliseconds(1))
        timer.setEventHandler {
            let now = CFAbsoluteTimeGetCurrent()
            let gap = (now - last) * 1000
            last = now
            if gap >= 30 { mark("main busy", String(format: "%.0fms", gap), at: now) }
            if now > end { heartbeat?.cancel(); heartbeat = nil }
        }
        timer.resume()
        heartbeat = timer
    }

    /// Milliseconds since the origin (the pending request moment before `begin`).
    static func ms(_ t: CFAbsoluteTime) -> Double {
        lock.lock(); defer { lock.unlock() }
        let origin = t0 > 0 && requestedAt == nil ? t0 : (requestedAt ?? t)
        return (t - origin) * 1000
    }

    /// One milestone line. `once`: only its first occurrence per navigation is printed.
    static func mark(_ name: String, _ detail: @autoclosure () -> String = "", once: Bool = false, at: CFAbsoluteTime? = nil) {
        guard enabled else { return }
        let t = at ?? CFAbsoluteTimeGetCurrent()
        if once {
            lock.lock(); let fresh = seen.insert(name).inserted; lock.unlock()
            guard fresh else { return }
        }
        let d = detail()
        print(String(format: "[LoadTiming] +%.0f %@%@", ms(t), name, d.isEmpty ? "" : " " + d))
        fflush(stdout)
    }

    static func line(_ text: String) {
        guard enabled else { return }
        print("[LoadTiming] " + text)
        fflush(stdout)
    }
}
