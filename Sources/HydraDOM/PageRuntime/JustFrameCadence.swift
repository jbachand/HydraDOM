// JustFrameCadence.swift — when a Just page's next animation frame runs.
//
// Port of the browser's rAF rule (`renderengine/JS/AnimationFrameClock.swift`): a frame belongs to the first display
// vsync after it was requested; a frame whose callbacks ran long simply takes the next vsync (missed vsyncs are
// dropped, not queued). The browser drives it with a demand-driven `CADisplayLink` on the page thread's run loop (60 Hz
// pinned, as WebKit's rAF on iPhone).
//
// Before: `JustPageHost.scheduleAnimationFrame` set the frame `16 ms after the request`. A page that asks for the next
// frame from inside its rAF callback (every animation loop) therefore waited 16 ms after its own callback ended: with
// three.js spending ~6 ms per frame that is 22+ ms per frame, ~44 fps.
//
// Now: with a run loop on the host's thread (the page thread in the app) a `CADisplayLink` there marks the frame due
// at its tick; elsewhere (watch, Just Lab's blocking loop) the frame is due on a 60 Hz grid anchored at the previous
// frame's due time (the next grid point after the request, never the same one).
//   HYDRADOM_JUST_RAF_VSYNC_LEGACY=1   the old rule (request + 16 ms)
//   HYDRADOM_JUST_RAF_VSYNC_LINK=0     no display link: the 60 Hz grid only
//   HYDRADOM_JUST_RAF_DEBUG=1          one `[JustRAF]` line per second: frames, mean / max interval, source

import Foundation
#if canImport(UIKit) && !os(watchOS)
import QuartzCore
#endif

nonisolated final class JustFrameCadence {
    nonisolated static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_RAF_VSYNC_LEGACY"] == "1"
    nonisolated static let useLink = ProcessInfo.processInfo.environment["HYDRADOM_JUST_RAF_VSYNC_LINK"] != "0"
    nonisolated static let debug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_RAF_DEBUG"] == "1"
    /// WebKit's rAF rate on iPhone (ProMotion included): 60 Hz.
    static let periodMs = 1000.0 / 60.0

    /// Called on the host's thread at a vsync while a frame is wanted (the host marks it due and pumps).
    var onVsync: (() -> Void)?

    private var lastDue: Double?
    private var wanted = false
    #if canImport(UIKit) && !os(watchOS)
    private var link: CADisplayLink?
    #endif

    // Debug meter.
    private var statFrames = 0, statSince = 0.0, statLast = 0.0, statMax = 0.0, statSum = 0.0

    /// The frame's due time on the 60 Hz grid (`now` and the result in the host clock's ms) — the fallback, and the
    /// value the legacy rule replaces.
    func gridDue(now: Double) -> Double {
        if Self.legacy { return now + 16 }
        let p = Self.periodMs
        guard let last = lastDue, now - last < 4 * p else { return now + p }
        return last + max(1, ceil((now - last) / p - 1e-6)) * p
    }

    /// Asks for a frame at the next vsync. Returns false when there is no display link here (the caller uses
    /// `gridDue`).
    func requestVsync() -> Bool {
        #if canImport(UIKit) && !os(watchOS)
        guard !Self.legacy, Self.useLink else { return false }
        wanted = true
        if link == nil {
            let proxy = Proxy()
            proxy.cadence = self
            let l = CADisplayLink(target: proxy, selector: #selector(Proxy.tick(_:)))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
            l.add(to: .current, forMode: .common)
            link = l
        }
        link?.isPaused = false
        return true
        #else
        return false
        #endif
    }

    /// The page is hidden / unloading: no frame is wanted.
    func cancel() {
        wanted = false
        #if canImport(UIKit) && !os(watchOS)
        link?.isPaused = true
        #endif
    }

    /// A frame ran with this due time (host clock ms).
    func frameRan(due: Double, now: Double, viaLink: Bool) {
        lastDue = due
        guard Self.debug else { return }
        if statSince == 0 { statSince = now }
        if statLast > 0 { let d = now - statLast; statSum += d; statMax = max(statMax, d) }
        statLast = now
        statFrames += 1
        if now - statSince >= 1000 {
            let n = max(1, statFrames - 1)
            print(String(format: "[JustRAF] %d frames in %.0f ms (%.1f fps), interval mean %.1f max %.1f ms, %@", statFrames,
                         now - statSince, Double(statFrames) * 1000 / (now - statSince), statSum / Double(n), statMax,
                         Self.legacy ? "legacy request+16" : viaLink ? "display link" : "60 Hz grid"))
            statFrames = 0; statSince = now; statSum = 0; statMax = 0
        }
    }

    func invalidate() {
        wanted = false
        #if canImport(UIKit) && !os(watchOS)
        link?.invalidate()
        link = nil
        #endif
    }

    #if canImport(UIKit) && !os(watchOS)
    private func tick(_ l: CADisplayLink) {
        guard wanted else { l.isPaused = true; return }
        wanted = false
        onVsync?()
        if !wanted { l.isPaused = true }
    }

    /// The display link retains its target: forwards weakly so the cadence (and its page host) can go away.
    private final class Proxy: NSObject {
        weak var cadence: JustFrameCadence?
        @objc func tick(_ l: CADisplayLink) { cadence?.tick(l) }
    }
    #endif

    deinit {
        #if canImport(UIKit) && !os(watchOS)
        link?.invalidate()
        #endif
    }
}
