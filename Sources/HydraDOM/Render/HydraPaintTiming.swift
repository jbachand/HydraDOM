import Foundation
import Just

/// Paint Timing for Just pages: the first frame of a stream page that reached the screen with text in the body
/// (`HydraStreamPage.didPaint`, the `contentful` flag the host's `onPaint` already gets) records
/// `first-contentful-paint` in the page's realm (`JustContext.recordPaintTiming`, engine DOM/PaintTiming.swift).
/// `performance.getEntriesByType('paint')` then lists it and PerformanceObservers of "paint" receive it, as in Mobile
/// Safari, which reports only first-contentful-paint (no "first-paint"; checked on the simulator). The time is the wall
/// clock when main applied the frame. Once per page. `HYDRADOM_PAINT_TIMING_LEGACY=1` = nothing recorded (the list stays
/// empty, as before); `HYDRADOM_PAINT_TIMING_DEBUG=1` logs `[PaintTiming]`. Package builds only (`HYDRADOM_PACKAGE`): the
/// browser app's Just checkout has no recordPaintTiming.
enum HydraPaintTiming {
    nonisolated static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_PAINT_TIMING_LEGACY"] == "1"
        if on { print("[PaintTiming] off (HYDRADOM_PAINT_TIMING_LEGACY=1)") }
        return on
    }()
    nonisolated static let debug = ProcessInfo.processInfo.environment["HYDRADOM_PAINT_TIMING_DEBUG"] == "1"

    /// Main, after a frame of `core`'s page reached the screen. Returns true once the entry was posted.
    static func didPaint(core: HydraScriptCore, contentful: Bool) -> Bool {
        guard !legacy, contentful else { return false }
        let at = Date().timeIntervalSince1970 * 1000
        if debug { print(String(format: "[PaintTiming] first-contentful-paint at %.1f", at)) }
        core.onPage { p in
            p.context?.recordPaintTiming(name: "first-contentful-paint", epochMilliseconds: at)
            p.wakeSoon()
        }
        return true
    }
}
