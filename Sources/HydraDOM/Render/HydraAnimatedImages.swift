#if canImport(UIKit) && !os(watchOS)
import UIKit

// MARK: - HydraDOM: animated images (GIF / APNG / animated WebP), 2026-10-29
//
// HTML §4.8.4.3.5 / WebKit `BitmapImage`: an animated image plays its frames at their delays, its loop count times
// (forever by default for APNG/WebP, a GIF without the NETSCAPE2.0 extension once). Every renderer showed the first
// frame only (a third-party widget's checkbox spinner, `pulse.gif`, sat still). When an image lands (or was decoded at
// build time), its bytes are probed once for more than one frame (`RenderImagePipeline.animationFrames`, decoded at the
// size the page drew it); an animated one plays on a display link, and each frame change swaps the bitmap of every list
// image entry with that request identity in place — like a canvas frame, no page build. `HYDRADOM_ANIMATED_IMAGES=0` = first
// frame only.

@MainActor
final class HydraAnimatedImages {
    private struct Playing {
        let frames: [CGImage]
        let delays: [Double]
        let loops: Int
        var index = 0
        var plays = 0
        var due: CFTimeInterval
    }

    private var playing: [String: Playing] = [:]
    private var probed: Set<String> = []
    private var link: CADisplayLink?
    private var generation = 0
    /// New frames by image request identity: the host patches them into the shown list.
    var onFrames: (([String: CGImage]) -> Void)?

    var isEmpty: Bool { playing.isEmpty }
    /// `HYDRADOM_ANIMATED_IMAGES_DEBUG=1`: `[AnimImage] …` lines (probes, starts, frame rate).
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_ANIMATED_IMAGES_DEBUG"] == "1"

    /// A new document: stop and forget everything.
    func reset() {
        generation += 1
        playing.removeAll()
        probed.removeAll()
        link?.invalidate()
        link = nil
    }

    /// The frame each playing image shows now (re-applied after a new list replaced the bitmaps).
    func currentFrames() -> [String: CGImage] {
        playing.mapValues { $0.frames[$0.index] }
    }

    /// An image was decoded at `pixelSize` device pixels. Start it if it is animated.
    func noteDecoded(source: RenderImagePipeline.Source, pixelSize: CGSize) {
        guard RenderImagePipeline.animatedImagesEnabled else { return }
        let key = source.cacheID
        let url = source.url.absoluteString
        guard probed.insert(key).inserted else { return }
        if Self.debug { print("[AnimImage] probe \(url.prefix(80)) at \(Int(pixelSize.width))x\(Int(pixelSize.height))") }
        let gen = generation
        let maxPixel = max(1, max(pixelSize.width, pixelSize.height))
        Task { [weak self] in
            guard let anim = await RenderImagePipeline.shared.animationFrames(source: source, maxPixel: maxPixel) else {
                if Self.debug { print("[AnimImage] still \(url.prefix(80))") }
                return
            }
            if Self.debug { print("[AnimImage] play \(url.prefix(80)) frames=\(anim.frames.count) loops=\(anim.loopCount)") }
            await MainActor.run {
                guard let self, self.generation == gen else { return }
                self.playing[key] = Playing(frames: anim.frames, delays: anim.delays, loops: anim.loopCount,
                                            due: CACurrentMediaTime() + anim.delays[0])
                self.startLink()
            }
        }
    }

    private func startLink() {
        guard link == nil, !playing.isEmpty else { return }
        let l = CADisplayLink(target: LinkTarget(self), selector: #selector(LinkTarget.tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
    }

    fileprivate func tick() {
        let now = CACurrentMediaTime()
        var changed: [String: CGImage] = [:]
        for (key, var p) in playing where now >= p.due {
            var steps = 0
            while now >= p.due, steps < p.frames.count {
                if p.index == p.frames.count - 1 {
                    p.plays += 1
                    if p.loops > 0, p.plays >= p.loops { p.due = .infinity; break }
                }
                p.index = (p.index + 1) % p.frames.count
                p.due += p.delays[p.index]
                steps += 1
            }
            // Far behind (the app was busy or in the background): resume from now, not by catching up.
            if p.due < now { p.due = now + p.delays[p.index] }
            playing[key] = p
            changed[key] = p.frames[p.index]
        }
        if playing.values.allSatisfy({ $0.due == .infinity }) {
            link?.invalidate()
            link = nil
        }
        if !changed.isEmpty { onFrames?(changed) }
    }

    /// CADisplayLink retains its target: a weak trampoline.
    private final class LinkTarget {
        weak var owner: HydraAnimatedImages?
        init(_ owner: HydraAnimatedImages) { self.owner = owner }
        @objc func tick(_ l: CADisplayLink) {
            MainActor.assumeIsolated {
                guard let owner else { l.invalidate(); return }
                owner.tick()
            }
        }
    }
}
#endif
