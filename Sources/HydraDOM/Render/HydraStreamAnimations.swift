import Foundation

// MARK: - CSS animations on stream pages
//
// Port of `PageEngine.scheduleAnimationTick` / `runAnimationRestyle` (renderengine.swift) for the stream pipeline. The
// style layer already samples `@keyframes` (`CSSAnimationTimeline`, the cascade's animation origin), but nothing on a
// stream page restyled an animated element after its first sample, so every CSS animation stayed at its first frame: a
// `fade-in` (opacity 0 → 1, `forwards`) left its text invisible for good (a page's `npx create-next-app` command; any
// page with an entrance animation).
//
// Each display-link tick, the pipeline asks `take`: when a record's phase changed or a running one is active, the stale
// elements are restyled like script-mutated ones. Unlike the UIKit renderer there is no Core Animation layer track
// between samples, so opacity / transform fades are resampled every frame (`staleNodesForRepaint`). A wake in the
// future (an `animation-delay`) keeps the paused link's page awake through `scheduleWake`. Not ported: `animationstart`
// / `animationend` events (PageEngine.dispatchDueAnimationEvents). `HYDRADOM_STREAM_ANIMATIONS_LEGACY=1` = no ticking
// (old); `HYDRADOM_STREAM_ANIMATIONS_DEBUG=1` logs each restyle.
nonisolated final class HydraStreamAnimations {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_ANIMATIONS_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_ANIMATIONS_DEBUG"] == "1"
    /// `HYDRADOM_STREAM_ANIMATIONS_THROTTLE_LEGACY=1`: resample every frame whatever a pass costs.
    static let throttleLegacy = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_ANIMATIONS_THROTTLE_LEGACY"] == "1"

    /// Cost control (pipeline thread only). A resample is a render pass, whose fixed cost on a large page (sheet
    /// signature, affected-node walk, relayout try: 30-50 ms on a social site) dwarfs the few animated elements;
    /// resampling a spinner every frame held the page thread. The gap between two resamples (≈ one pass) is measured,
    /// and a slow pass spaces the next resample out to 3x that gap (at most 250 ms; a fade still ends on time, the
    /// phase-boundary wake is never skipped).
    private var lastRestyle: Double = 0
    private var minInterval: Double = 0

    /// The elements to restyle this frame, and the next timeline time worth waking for (nil = none).
    func take(document: HNode) -> (stale: [HNode], wake: Double?) {
        guard !Self.legacy, CSSAnimationTimeline.enabled, CSSAnimationTimeline.shared.hasAnyRecords else { return ([], nil) }
        let now = CSSAnimationTimeline.now()
        guard let wake = CSSAnimationTimeline.shared.nextRepaintWake(now: now) else { return ([], nil) }
        // Due within this display frame: restyle now (the link ticks at the display's rate).
        guard wake <= now + CSSAnimationTimeline.frameInterval + 0.001 else { return ([], wake) }
        if !Self.throttleLegacy, now - lastRestyle < minInterval { return ([], lastRestyle + minInterval) }
        let stale = CSSAnimationTimeline.shared.staleNodesForRepaint(now: now, document: document)
        if !stale.isEmpty {
            let gap = now - lastRestyle
            // Consecutive resamples: the gap is about one pass. Slow passes (over two frames) space resamples out.
            if gap < 0.5 { minInterval = gap > 2 * CSSAnimationTimeline.frameInterval ? min(0.25, 3 * gap) : 0 }
            lastRestyle = now
            if Self.debug { print("[HydraStreamAnimations] restyle \(stale.count) animated element(s), gap \(Int(gap * 1000)) ms, next >= \(Int(minInterval * 1000)) ms") }
        }
        return (stale, wake)
    }
}
