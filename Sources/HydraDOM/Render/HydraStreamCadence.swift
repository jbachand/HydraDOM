// HydraStreamCadence.swift — how often a stream page's display-link render may take the page thread.
//
// Stage 2 runs the stream's style + layout on the page thread, serialized with page JS (HydraPageThread.swift,
// `HydraRenderThread`). Main sends one tick per vsync (one in flight), so a page that mutates the DOM in every task got
// a render after every task: on a media site React's hydration ran in ~5 ms scheduler slices with a 120-390 ms render
// between each, about 800 ms of the 1 050 ms between the first frame and React error #421 (an update reached a Suspense
// boundary that had not finished hydrating). the browser app never had this: its mutation-driven passes run beside the
// page (the background style + layout pass), and only a script's geometry read (the forced flush) holds page JS.
//
// Port of `HydraPageRenderer.scheduleRender`'s rule (HydraPage.swift, `HYDRADOM_RENDER_GAP_FACTOR`): a tick render
// waits a display frame after the last render (tick or forced flush) and at least `factor` times that render's
// cost, so rendering keeps to about 1 / (1 + factor) of the page thread while it is expensive; cheap incremental
// renders (a few ms) still run every frame. The first frame, a resize and a colour-scheme change never wait;
// forced flushes never wait (they are the page's own reads).
//
// Resizes (HydraStreamPipeline.resize): floating-point noise between main's size sources (382.00000000000006 vs
// 382.0) is no resize (it restyled, dropped the layout memo and made the next layout `full(viewport)`), and a change
// under 1 pt does not jump the gap.
//
// `HYDRADOM_STREAM_RENDER_GAP_LEGACY=1` = a render on every tick with something dirty, every resize call restyles (old).
// `HYDRADOM_STREAM_RENDER_GAP_FACTOR` (default 2; 0 = a frame apart). `HYDRADOM_STREAM_RENDER_GAP_DEBUG=1` prints
// `[HydraStreamCadence]` lines (each held stretch when it ends: ticks held and how long).

import Foundation
import QuartzCore

nonisolated struct HydraStreamRenderGap {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_RENDER_GAP_LEGACY"] == "1"
        if on { print("[HydraStreamCadence] a render on every dirty tick (HYDRADOM_STREAM_RENDER_GAP_LEGACY=1)") }
        return on
    }()
    static let factor: Double = max(0, Double(ProcessInfo.processInfo.environment["HYDRADOM_STREAM_RENDER_GAP_FACTOR"] ?? "") ?? 2)
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_RENDER_GAP_DEBUG"] == "1"
    static let frame: CFTimeInterval = 1.0 / 60

    private var lastEnd: CFTimeInterval = 0
    private var lastCost: CFTimeInterval = 0
    /// The next render must not wait (first frame, resize, colour scheme).
    var urgent = true
    private var heldSince: CFTimeInterval?
    private var heldTicks = 0
    private(set) var totalHeld = 0

    /// Page thread, at a tick with something dirty: true = skip this tick (the link asks again next vsync).
    mutating func holdTick(now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        guard !Self.legacy, !urgent, lastEnd > 0 else { return false }
        let gap = max(Self.frame, lastCost * Self.factor)
        guard now < lastEnd + gap else { return false }
        if heldSince == nil { heldSince = now }
        heldTicks += 1
        totalHeld += 1
        return true
    }

    /// Page thread: a render (tick or forced flush) ran from `start` to `end`.
    mutating func noteRender(start: CFTimeInterval, end: CFTimeInterval, forced: Bool) {
        if Self.debug, let since = heldSince {
            print(String(format: "[HydraStreamCadence] held %d tick(s) for %.0f ms after a %.0f ms render; now %@",
                         heldTicks, (start - since) * 1000, lastCost * 1000, forced ? "a forced flush" : "rendering"))
        }
        heldSince = nil
        heldTicks = 0
        lastEnd = end
        lastCost = end - start
        urgent = false
    }
}
