import Foundation
import CoreGraphics

/// Eager image requests warm the shared byte cache and read the natural size. The renderer
/// decodes at its chosen display size. Each page keeps its own subscribers and request queue.
nonisolated enum ImageEarlyFetch {
    static let maxInFlight = 16
    private static let lock = NSLock()
    nonisolated(unsafe) private static var viewport = CSSViewport(width: 400, height: 800, devicePixelRatio: 3)
    nonisolated(unsafe) private static var installed = false
    nonisolated(unsafe) private static var requests = Requests()

    static func install(viewport: CSSViewport?) {
        lock.lock()
        if let viewport { self.viewport = viewport }
        let first = !installed
        installed = true
        lock.unlock()
        guard first else { return }
        PageRules.onImageCandidates = candidates
    }

    static func reset() {
        lock.lock()
        requests = Requests()
        lock.unlock()
    }

    static func selection(for img: HNode, baseURL: URL?) -> ImageSourceResolver.Selection? {
        lock.lock(); let vp = viewport; lock.unlock()
        return ImageSourceResolver.selectImageSource(for: img, viewport: vp,
            baseURL: baseURL.map { DocumentBaseURL.of(img, fallback: $0) })
    }

    private static func candidates(_ nodes: [HNode], _ baseURL: URL?,
                                   _ report: @escaping @Sendable (HNode, CGSize?, String) -> Void) {
        lock.lock(); let queue = requests; lock.unlock()
        for img in nodes {
            guard let sel = selection(for: img, baseURL: baseURL),
                  let scheme = sel.url.scheme?.lowercased(), (["http", "https", "data"].contains(scheme) || (scheme == "blob" && !RenderImagePipeline.blobImagesLegacy)) else { continue }
            let density = sel.density > 0 ? sel.density : 1
            let key = PageRules.imageSourceKey(img)
            let weakImg = HWeakRef(wrappedValue: img)
            queue.fetch(RenderImagePipeline.Source(sel.url, node: img)) { pixels in
                guard let img = weakImg.wrappedValue else { return }
                report(img, pixels.map { CGSize(width: $0.width / density, height: $0.height / density) }, key)
            }
        }
    }

    nonisolated final class Requests: @unchecked Sendable {
        typealias Completion = @Sendable (CGSize?) -> Void
        private let lock = NSLock()
        private var waiting: [RenderImagePipeline.Source] = []
        private var inFlight = 0
        private var waiters: [RenderImagePipeline.Source: [Completion]] = [:]
        private var results: [RenderImagePipeline.Source: CGSize?] = [:]

        func fetch(_ source: RenderImagePipeline.Source, completion: @escaping Completion) {
            lock.lock()
            if let result = results[source] {
                lock.unlock()
                completion(result)
                return
            }
            if waiters[source] != nil {
                waiters[source, default: []].append(completion)
                lock.unlock()
                return
            }
            waiters[source] = [completion]
            waiting.append(source)
            lock.unlock()
            ImageTrace.mark(source.url.absoluteString, "early")
            pump()
        }

        private func pump() {
            while true {
                lock.lock()
                guard inFlight < ImageEarlyFetch.maxInFlight, !waiting.isEmpty else { lock.unlock(); return }
                let source = waiting.removeFirst()
                inFlight += 1
                lock.unlock()
                Task.detached(priority: .userInitiated) { [weak self] in
                    let pixels = await RenderImagePipeline.shared.prefetchNaturalPixels(source: source)
                    ImageTrace.mark(source.url.absoluteString, pixels != nil ? "earlyDone" : "earlyFailed")
                    self?.finished(source, pixels: pixels)
                }
            }
        }

        private func finished(_ source: RenderImagePipeline.Source, pixels: CGSize?) {
            lock.lock()
            inFlight -= 1
            if results.count >= 4000 { results.removeAll(keepingCapacity: true) }
            results[source] = .some(pixels)
            let subscribers = waiters.removeValue(forKey: source) ?? []
            lock.unlock()
            for notify in subscribers { notify(pixels) }
            pump()
        }
    }
}
