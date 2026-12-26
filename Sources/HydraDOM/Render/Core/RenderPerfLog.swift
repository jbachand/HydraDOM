import Foundation
import os.log

// Moved from the top of renderengine.swift (2026-12-22, HydraDOM package split); the watch's
// copy in WatchPlatformShims.swift is gone, so both targets use this one (the watch now also
// mirrors [RenderPerf] lines to os_log and honours the HYDRADOM_FLUSH_* switches, both off by default).

// MARK: - Render Performance Logger

/// Centralized performance logger that prints timing info to the Xcode console.
/// All messages are prefixed with `[RenderPerf]` for easy filtering.
/// `nonisolated`: callable from the style/layout threads without a main-actor hop.
nonisolated enum RenderPerfLog {
    private static let log = OSLog(subsystem: "HydraDOM", category: "Performance")

    /// `HYDRADOM_RAF_DEBUG=1`: every `[RenderPerf]` line and every `[RAF]` frame line
    /// carries `@<ms>` (system uptime), so a run log is a main-thread timeline:
    /// which refresh / flush / patch sat between two animation frames.
    static let frameTrace = ProcessInfo.processInfo.environment["HYDRADOM_RAF_DEBUG"] == "1"
    static var stamp: String {
        (frameTrace || PerfTrace.enabled) ? "@" + fixed1(ProcessInfo.processInfo.systemUptime * 1000) + " " : ""
    }

    /// `String(format: "%.1f", v)` without Foundation's formatter (perf fix:
    /// the flush profile formats several numbers per forced flush, 50+ a second
    /// at idle on threes).
    static func fixed1(_ v: Double) -> String {
        guard v.isFinite, abs(v) < 1e15 else { return String(format: "%.1f", v) }
        let tenths = Int((abs(v) * 10).rounded())
        return (v < 0 && tenths > 0 ? "-" : "") + String(tenths / 10) + "." + String(tenths % 10)
    }

    /// perf fix (keyed refresh on the frame clock): `[RenderPerf]` lines are
    /// off unless `HYDRADOM_RENDER_PERF_LOG=1` (or `HYDRADOM_RAF_DEBUG=1`). They used to be
    /// formatted, printed and sent to os_log on every refresh / flush / patch
    /// in Release (threes at idle: ~7 % of the main thread with the trace on).
    /// Every argument is an autoclosure, so a disabled call interpolates nothing.
    static let enabled = frameTrace || ProcessInfo.processInfo.environment["HYDRADOM_RENDER_PERF_LOG"] == "1"
    /// `[FlushLayout]` per forced flush: on with any diagnostic flag
    /// (`HYDRADOM_FLUSH_LOG`, `HYDRADOM_FLUSH_PROFILE`, `HYDRADOM_FLUSH_VERIFY`, `HYDRADOM_PERF_TRACE`,
    /// `HYDRADOM_RAF_DEBUG`, `HYDRADOM_RENDER_PERF_LOG`), off otherwise.
    static let flushLogEnabled: Bool = {
        let env = ProcessInfo.processInfo.environment
        return enabled || PerfTrace.enabled || env["HYDRADOM_FLUSH_LOG"] == "1" || env["HYDRADOM_FLUSH_PROFILE"] != nil
            || env["HYDRADOM_FLUSH_VERIFY"] != nil
    }()

    @discardableResult
    static func begin(_ label: @autoclosure () -> String) -> CFAbsoluteTime {
        let start = CFAbsoluteTimeGetCurrent()
        guard enabled else { return start }
        let text = label()
        os_log(.info, log: log, "[RenderPerf] BEGIN: %{public}@", text)
        print("[RenderPerf] \(stamp)BEGIN: \(text)")
        return start
    }

    static func end(_ label: @autoclosure () -> String, start: CFAbsoluteTime,
                    detail: @autoclosure () -> String? = nil) {
        guard enabled else { return }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        let formatted = formatDuration(elapsed)
        let text = label()
        let msg = detail().map { "[RenderPerf] \(stamp)END: \(text) — \(formatted) (\($0))" }
            ?? "[RenderPerf] \(stamp)END: \(text) — \(formatted)"
        os_log(.info, log: log, "%{public}@", msg)
        print(msg)
    }

    static func event(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        let text = message()
        os_log(.info, log: log, "[RenderPerf] %{public}@", text)
        print("[RenderPerf] \(stamp)\(text)")
    }

    /// Machine-readable line for scripted runs (`[RenderReady]`, `[VisualCompare]`,
    /// `[JSConsole …]`, `[RenderError]`, `[ElementDiff]`). Printed verbatim to stdout
    /// (captured by `simctl launch --console-pty`) and mirrored to os_log.
    static func sentinel(_ line: String) {
        os_log(.info, log: log, "%{public}@", line)
        print(line)
        fflush(stdout)
    }

    private static func formatDuration(_ seconds: CFAbsoluteTime) -> String {
        if seconds < 0.001 { return "<1ms" }
        if seconds < 1.0 { return String(format: "%.1fms", seconds * 1000) }
        return String(format: "%.2fs", seconds)
    }
}
