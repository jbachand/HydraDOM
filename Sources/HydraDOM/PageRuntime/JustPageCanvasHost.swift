import Foundation
import Just

/// Runs Just's 2D canvas commands on the renderer's existing CoreGraphics bitmap store.
nonisolated final class JustPageCanvasHost: JustCanvasHost {
    private let abortToken: AbortToken
    // Just calls this host on its serial page executor. Unpainted path segments can
    // stay there until a command changes the drawing state or needs the bitmap.
    @HWeakRef private var pathCanvas: HNode?
    private var pathBatch: [String] = []
    private static let pathBatchLimit = 256  // Tokens, not segments.

    // Drawing answers nothing, so it does not wait for the main thread: commands queue up here and run there in
    // order, before any call that reads the bitmap. A page that draws faster than main paints waits at the cap.
    // HYDRADOM_JUST_CANVAS_BATCH_LEGACY=1: one synchronous hop per command, as before.
    private final class Queue: @unchecked Sendable {
        private let lock = NSLock()
        private var work: [(op: String, node: HNode?, args: [CanvasBridgeValue])] = []
        private var scheduled = false

        /// The queue's length, and whether the caller must schedule a drain.
        func append(_ op: String, _ node: HNode?, _ args: [CanvasBridgeValue]) -> (count: Int, schedule: Bool) {
            lock.withLock {
                work.append((op, node, args))
                defer { scheduled = true }
                return (work.count, !scheduled)
            }
        }

        @MainActor func drain() {
            let pending = lock.withLock {
                defer { work.removeAll(keepingCapacity: true); scheduled = false }
                return work
            }
            for item in pending {
                if item.op == Self.commitOp { CanvasBitmapStore.shared.commitFrames(); continue }
                _ = CanvasBitmapStore.shared.perform(item.op, node: item.node, args: item.args)
            }
        }

        /// Atomic canvas frames (2026-12-23): the end of a page task goes through the queue, so the commit runs after
        /// that task's commands and before the next task's (a drain takes everything queued, the next frame's first
        /// commands included: a commit posted beside the queue snapshotted them, half a frame). False: nothing is
        /// queued or waiting for a drain, so the caller posts the commit itself.
        func appendCommit() -> Bool {
            let schedule: Bool? = lock.withLock {
                guard !work.isEmpty || scheduled else { return nil }
                work.append((Self.commitOp, nil, []))
                defer { scheduled = true }
                return !scheduled
            }
            guard let schedule else { return false }
            if schedule { DispatchQueue.main.async { MainActor.assumeIsolated { self.drain() } } }
            return true
        }
        static let commitOp = "\u{1}commit"
        /// One queue for every page's canvas host: a task end orders after all of them (pages share the page thread).
        static let shared = Queue()
    }
    private let queue = Queue.shared
    private static let queueLimit = 4096
    private static let batching = ProcessInfo.processInfo.environment["HYDRADOM_JUST_CANVAS_BATCH_LEGACY"] != "1"

    // Answers that depend only on the string. Page thread.
    private var colors: [String: String?] = [:]
    private var fonts: [String: String?] = [:]

    init(abortToken: AbortToken) {
        self.abortToken = abortToken
        if Self.batching { CanvasPresentGate.commitRoute = { Queue.shared.appendCommit() } }
    }

    private func cached(_ value: String, in cache: ReferenceWritableKeyPath<JustPageCanvasHost, [String: String?]>,
                        _ compute: (String) -> String?) -> String? {
        if let hit = self[keyPath: cache][value] { return hit }
        let answer = compute(value)
        if self[keyPath: cache].count > 1024 { self[keyPath: cache].removeAll() }
        if !abortToken.isAborted { self[keyPath: cache][value] = answer }
        return answer
    }

    func canvasColor(_ value: String) -> String? { cached(value, in: \.colors, computeColor) }

    private func computeColor(_ value: String) -> String? {
        HostHop.mainSync(abortToken, fallback: nil) {
            if case .string(let color) = CanvasBitmapStore.shared.perform("color", node: nil, args: [.string(value)]),
               !color.isEmpty { return color }
            return nil
        }
    }

    func canvasDraw(_ canvas: JustHostNode, _ command: JustCanvasCommand) {
        guard let node = hnode(host: canvas) else { return }
        let args: [CanvasBridgeValue]
        switch command {
        case .path(let command, let coordinates):
            let tokens = pathTokens(command, coordinates)
            switch command {
            case .begin, .close, .moveTo, .lineTo, .quadraticCurveTo, .bezierCurveTo, .rect, .roundRect, .arc, .arcTo, .ellipse:
                if pathCanvas != node || pathBatch.count + tokens.count > Self.pathBatchLimit {
                    if let pending = takePathBatch() { flush(pending) }
                    pathCanvas = node
                }
                pathBatch.append(contentsOf: tokens)
                return
            case .fill, .fillEvenOdd, .stroke, .clip, .clipEvenOdd:
                let prefix = pathCanvas == node ? pathBatch : []
                if pathCanvas == node { clearPathBatch() }
                args = batch(prefix + tokens, node)
            }
        case .reset:
            if pathCanvas == node { clearPathBatch() }
            enqueue("reset", node, [])
            return
        case .save: args = batch(["sv"], node)
        case .restore: args = batch(["rs"], node)
        case .fillStyle(let color): args = batch(["fs", color], node)
        case .strokeStyle(let color): args = batch(["ss", color], node)
        case .fillStyleGradient(let gradient): args = batch(gradientTokens("fg", gradient), node)
        case .strokeStyleGradient(let gradient): args = batch(gradientTokens("sg", gradient), node)
        case .alpha(let value): args = batch(["ga", String(value)], node)
        case .lineWidth(let value): args = batch(["lw", String(value)], node)
        case .lineDash(let segments):
            let pattern = segments.contains { $0 > 0 } ? segments : []
            args = batch(["ld", String(pattern.count)] + pattern.map { String($0) }, node)
        case .lineDashOffset(let value): args = batch(["lo", String(value)], node)
        case .clearRect(let rect): args = rectangle("cr", rect, node)
        case .fillRect(let rect): args = rectangle("fr", rect, node)
        case .strokeRect(let rect): args = rectangle("sr", rect, node)
        case .putImageData(let bytes, let width, let height, let x, let y,
                           let dirtyX, let dirtyY, let dirtyWidth, let dirtyHeight):
            let dimensions = [width, height, x, y, dirtyX, dirtyY, dirtyWidth, dirtyHeight].map(String.init)
            args = batch(["pi", "1"] + dimensions, node, objects: [.bytes(bytes)])
        case .translate(let x, let y): args = transform([1, 0, 0, 1, x, y], node)
        case .scale(let x, let y): args = transform([x, 0, 0, y, 0, 0], node)
        case .rotate(let angle):
            let cosine = cos(angle), sine = sin(angle)
            args = transform([cosine, sine, -sine, cosine, 0, 0], node)
        case .transform(let matrix):
            args = transform([matrix.a, matrix.b, matrix.c, matrix.d, matrix.e, matrix.f], node)
        case .setTransform(let matrix):
            args = transform([matrix.a, matrix.b, matrix.c, matrix.d, matrix.e, matrix.f], node, op: "st")
        case .textFont(let font): args = batch(["ft", font], node)
        case .textAlign(let align): args = batch(["ta", align], node)
        case .textBaseline(let baseline): args = batch(["tb", baseline], node)
        case .textDirection(let direction): args = batch(["dr", direction], node)
        case .paintText(let text, let x, let y, let maxWidth, let stroke):
            enqueue(stroke ? "strokeText" : "fillText", node,
                    [.string(text), .number(x), .number(y), maxWidth.map(CanvasBridgeValue.number) ?? .none])
            return
        case .pathObject(let segments, let command):
            args = batch(["p("] + segments.flatMap(pathObjectTokens) + ["p)"] + paintTokens(command), node)
        case .lineCap(let cap): args = batch(["lc", cap], node)
        case .lineJoin(let join): args = batch(["lj", join], node)
        case .miterLimit(let value): args = batch(["ml", String(value)], node)
        case .composite(let operation): args = batch(["gc", operation], node)
        case .imageSmoothing(let on): args = batch(["is", on ? "1" : "0"], node)
        case .shadowColor(let color): args = batch(["sc", color], node)
        case .shadowBlur(let value): args = batch(["sb", String(value)], node)
        case .shadowOffsetX(let value): args = batch(["sx", String(value)], node)
        case .shadowOffsetY(let value): args = batch(["sy", String(value)], node)
        case .fillStylePattern(let id, let matrix): args = batch(["fP", String(id)] + matrixTokens(matrix), node)
        case .strokeStylePattern(let id, let matrix): args = batch(["sP", String(id)] + matrixTokens(matrix), node)
        }
        flush(args)
    }

    func canvasPixels(_ canvas: JustHostNode, x: Int, y: Int, width: Int, height: Int) -> [UInt8]? {
        guard let node = hnode(host: canvas) else { return nil }
        // The renderer's bridge validates coordinates before converting them to Int. Values beyond this
        // range are outside every bitmap the renderer can allocate.
        let boundedX = min(max(x, -100_000_000), 100_000_000)
        let boundedY = min(max(y, -100_000_000), 100_000_000)
        let args = [boundedX, boundedY, width, height].map { CanvasBridgeValue.number(Double($0)) }
        return withCanvasOnMain(fallback: nil) {
            guard case .bytes(let bytes) = CanvasBitmapStore.shared.perform("getImageData", node: node, args: args) else { return nil }
            return bytes
        }
    }

    func canvasDataURL(_ canvas: JustHostNode, type: String, quality: Double?) -> String? {
        guard let node = hnode(host: canvas) else { return nil }
        return withCanvasOnMain(fallback: nil) {
            let args: [CanvasBridgeValue] = [.string(type), quality.map(CanvasBridgeValue.number) ?? .none]
            guard case .string(let data) = CanvasBitmapStore.shared.perform("toDataURL", node: node, args: args) else { return nil }
            return data
        }
    }

    func canvasBlobEncoding(_ canvas: JustHostNode, type: String, quality: Double?) -> JustCanvasImageEncoding? {
        guard let node = hnode(host: canvas),
              let snapshot = withCanvasOnMain(fallback: nil, {
                  CanvasBitmapStore.shared.surface(for: node).snapshot()
              }) else { return nil }
        return {
            guard let encoded = CanvasSurface.encode(snapshot, type: type, quality: quality) else { return nil }
            return JustCanvasEncodedImage(bytes: Array(encoded.data), type: encoded.type)
        }
    }

    func canvasFont(_ value: String) -> String? { cached(value, in: \.fonts, computeFont) }

    private func computeFont(_ value: String) -> String? {
        HostHop.mainSync(abortToken, fallback: nil) {
            if case .string(let font) = CanvasBitmapStore.shared.perform("font", node: nil, args: [.string(value)]),
               !font.isEmpty, !font.contains("\u{1f}") { return font }
            return nil
        }
    }

    func canvasMeasureText(_ text: String, style: JustCanvasTextStyle) -> [Double]? {
        HostHop.mainSync(abortToken, fallback: nil) {
            let args = [text, style.font, style.alignment, style.baseline, style.direction].map(CanvasBridgeValue.string)
            guard case .string(let values) = CanvasBitmapStore.shared.perform("measureText", node: nil, args: args) else { return nil }
            return values.split(separator: ",").map { Double($0) ?? 0 }
        }
    }

    func canvasDrawImage(_ canvas: JustHostNode, source: JustHostNode, coordinates: [Double]) -> JustCanvasImageResult {
        guard let destination = hnode(host: canvas), let image = hnode(host: source) else { return .unavailable }
        return withCanvasOnMain(fallback: JustCanvasImageResult.unavailable) {
            guard let (base, clean) = Self.imageAccess(image),
                  CanvasBitmapStore.shared.drawImage(image, in: destination, coordinates: coordinates, base: base) else { return .unavailable }
            return .drawn(originClean: clean)
        }
    }

    func canvasCreatePattern(source: JustHostNode, repetition: String) -> JustCanvasPatternSource? {
        guard let image = hnode(host: source) else { return nil }
        return withCanvasOnMain(fallback: nil) {
            let store = CanvasBitmapStore.shared
            guard let (base, clean) = Self.imageAccess(image), let pixels = store.sourceImage(image, base: base) else { return nil }
            let id = store.registerPattern(CanvasPatternImage(image: pixels.image, size: pixels.size, repetition: repetition))
            return JustCanvasPatternSource(id: id, originClean: clean)
        }
    }

    /// The source's base URL and whether its pixels keep a canvas readable; nil: this document may not use it.
    @MainActor private static func imageAccess(_ image: HNode) -> (base: URL?, originClean: Bool)? {
        let owner = image.host.justOwnerDocument
        let base = owner.flatMap { URL(string: $0.justBaseURL) }
        let url = CanvasBitmapStore.shared.imageSourceURL(image, base: base)
        if let url, url.isFileURL {
            guard let owner, let document = URL(string: owner.justURL), document.isFileURL else { return nil }
            let directory = document.deletingLastPathComponent().resolvingSymlinksInPath().path
            guard url.resolvingSymlinksInPath().path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/") else { return nil }
        }
        // The decoded renderer cache omits response-origin and CORS metadata. Raster data URLs
        // carry their bytes directly, while canvas sources propagate their own engine taint.
        let isEmbeddedRaster = url.map { url in
            guard url.scheme?.lowercased() == "data" else { return false }
            let mimeType = url.absoluteString.dropFirst(5).prefix { $0 != ";" && $0 != "," }.lowercased()
            return ["image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp", "image/x-icon"].contains(mimeType)
        } ?? false
        return (base, image.tagName == "canvas" || isEmbeddedRaster)
    }

    private func clearPathBatch() {
        pathCanvas = nil
        pathBatch.removeAll(keepingCapacity: true)
    }

    private func takePathBatch() -> [CanvasBridgeValue]? {
        defer { clearPathBatch() }
        guard let node = pathCanvas else { return nil }
        return batch(pathBatch, node)
    }

    private func withCanvasOnMain<T>(fallback: T, _ body: @escaping @MainActor () -> T) -> T {
        // Drawing (and drawImage) is shown at the end of this page task (`CanvasPresentGate`).
        CanvasPresentGate.noteDraw()
        if let pending = takePathBatch() { _ = queue.append("flush", nil, pending) }
        return HostHop.mainSync(abortToken, fallback: fallback) { [queue] in
            queue.drain()
            return body()
        }
    }

    private func flush(_ args: [CanvasBridgeValue]) { enqueue("flush", nil, args) }

    private func enqueue(_ op: String, _ node: HNode?, _ args: [CanvasBridgeValue]) {
        CanvasPresentGate.noteDraw()
        let first = takePathBatch().map { queue.append("flush", nil, $0).schedule } ?? false
        let state = queue.append(op, node, args)
        if !Self.batching || state.count >= Self.queueLimit || Thread.isMainThread {
            withCanvasOnMain(fallback: ()) {}
        } else if first || state.schedule {
            // The queue is shared by every page: drain it even for a page that left (its items only touch its own
            // detached canvases), or a skipped drain would leave `scheduled` set and strand the other pages' items.
            DispatchQueue.main.async { [queue] in MainActor.assumeIsolated { queue.drain() } }
        }
    }

    private func matrixTokens(_ m: JustCanvasTransform) -> [String] { [m.a, m.b, m.c, m.d, m.e, m.f].map { String($0) } }

    private func pathObjectTokens(_ segment: JustCanvasPathSegment) -> [String] {
        switch segment {
        case .command(let command, let coordinates): pathTokens(command, coordinates)
        case .svg(let data): ["pd", data]
        case .pushTransform(let matrix): ["pm"] + matrixTokens(matrix)
        case .popTransform: ["pM"]
        }
    }

    /// Painting the Path2D built between `p(` and `p)`.
    private func paintTokens(_ command: JustCanvasPathCommand) -> [String] {
        switch command {
        case .fillEvenOdd: ["Fi", "evenodd"]
        case .stroke: ["Sk"]
        case .clip: ["Cl", "nonzero"]
        case .clipEvenOdd: ["Cl", "evenodd"]
        default: ["Fi", "nonzero"]
        }
    }

    private func batch(_ operation: [String], _ node: HNode, objects: [CanvasBridgeValue] = []) -> [CanvasBridgeValue] {
        [.string((["@", "0"] + operation).joined(separator: "\u{1f}")), .list([.node(node)] + objects)]
    }

    private func pathTokens(_ command: JustCanvasPathCommand, _ coordinates: [Double]) -> [String] {
        let name: String
        switch command {
        case .begin: name = "bp"
        case .close: name = "cp"
        case .moveTo: name = "mt"
        case .lineTo: name = "lt"
        case .quadraticCurveTo: name = "qt"
        case .bezierCurveTo: name = "bt"
        case .rect: name = "re"
        case .roundRect: name = "rR"
        case .arc: name = "ar"
        case .arcTo: name = "at"
        case .ellipse: name = "el"
        case .stroke: name = "sk"
        case .fill: return ["fi", "nonzero"]
        case .fillEvenOdd: return ["fi", "evenodd"]
        case .clip: return ["cl", "nonzero"]
        case .clipEvenOdd: return ["cl", "evenodd"]
        }
        return [name] + coordinates.map { String($0) }
    }

    private func rectangle(_ name: String, _ rect: JustLayoutRect, _ node: HNode) -> [CanvasBridgeValue] {
        batch([name, String(rect.x), String(rect.y), String(rect.width), String(rect.height)], node)
    }

    private func gradientTokens(_ operation: String, _ gradient: JustCanvasGradient) -> [String] {
        let kind: String
        let coordinates: [Double]
        switch gradient.kind {
        case let .linear(x0, y0, x1, y1):
            kind = "L"
            coordinates = [x0, y0, x1, y1]
        case let .radial(x0, y0, r0, x1, y1, r1):
            kind = "R"
            coordinates = [x0, y0, r0, x1, y1, r1]
        case let .conic(angle, x, y):
            kind = "C"
            coordinates = [angle, x, y]
        }
        var tokens = [operation, kind] + coordinates.map { String($0) }
        tokens.append(String(gradient.stops.count))
        for stop in gradient.stops {
            tokens.append(String(stop.offset))
            tokens.append(stop.color)
        }
        return tokens
    }

    private func transform(_ values: [Double], _ node: HNode, op: String = "tf") -> [CanvasBridgeValue] {
        batch([op] + values.map { String($0) }, node)
    }
}
