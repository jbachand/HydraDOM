import Foundation
import CoreGraphics
import Metal
import QuartzCore

/// Textures of the HydraDOM v2 Metal painter (grown from simple's `ImageStore`).
///
/// * **Images** are keyed by the `CGImage` the display list's `HydraResources` hands over
///   (held strongly while cached, so the identity is stable) and a power-of-two
///   reduction level chosen from the largest size the page draws them at. Upload is
///   lazy and off the main thread (convert → texture → blit-generated mipmaps); until it
///   lands the image draws nothing, as WebKit paints nothing for a pending image, and
///   `onLoad` asks the view for a frame.
/// * **Masks** (SVG paths, dashed rounded borders, wavy decorations, oversized glyphs)
///   are CoreGraphics-rasterised R8 coverage, keyed by a content hash.
/// * Eviction is LRU by bytes (`HYDRA_METAL_TEXTURE_MB`, default 128 MB on iOS),
///   never touching what the frame being encoded uses. Only frames touch entries (what they
///   draw, plus a prefetch band around the viewport); at most `maxConcurrentUploads` uploads
///   run at once, and a memory warning trims everything the current frame does not use
///   (far images memory fix, 2026-10-20; `HYDRADOM_EAGER_UPLOADS_LEGACY=1` = every image of
///   the scene uploaded at compile, no upload cap).
final class HydraTextureCache {
    private final class ImageEntry {
        let image: CGImage
        var texture: MTLTexture?
        var bytes = 0
        var lastUse = 0
        var pending = false
        var failed = false
        var drawnOnce = false
        init(image: CGImage) { self.image = image }
    }
    private final class MaskEntry {
        let texture: MTLTexture
        let bytes: Int
        var lastUse = 0
        init(texture: MTLTexture, bytes: Int) { self.texture = texture; self.bytes = bytes }
    }
    private struct ImageKey: Hashable { let id: ObjectIdentifier; let level: Int }

    let device: MTLDevice
    let queue: MTLCommandQueue
    var onLoad: (() -> Void)?
    /// The owning painter's thread (phase 3): uploads land there.
    var callbackQueue: DispatchQueue = .main
    /// Capture runs: upload on first use (on the main thread) so a snapshot never misses one.
    var synchronousUploads = false
    private var images: [ImageKey: ImageEntry] = [:]
    private var masks: [Int: MaskEntry] = [:]
    private(set) var imageBytes = 0
    private(set) var maskBytes = 0
    /// Bumped whenever an upload lands (what was drawn without it is stale).
    private(set) var loadCount = 0
    private var tick = 0
    let budget: Int

    init(device: MTLDevice, queue: MTLCommandQueue) {
        self.device = device
        self.queue = queue
        let mb = ProcessInfo.processInfo.environment["HYDRA_METAL_TEXTURE_MB"].flatMap(Int.init) ?? 128
        budget = mb << 20
    }

    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_DEBUG"] == "1"
    nonisolated static let eagerUploadsLegacy = ProcessInfo.processInfo.environment["HYDRADOM_EAGER_UPLOADS_LEGACY"] == "1"
    /// Uploads in flight at most (each holds a converted bitmap and a texture being built).
    static let maxConcurrentUploads = 4
    private var uploadsInFlight = 0
    var uploadsInFlightCount: Int { uploadsInFlight }
    /// Texture uploads (page report): count, total and longest ms (convert + blit).
    private(set) var uploadMs = (n: 0, total: 0.0, max: 0.0)

    /// Called once per encoded frame: everything used after this is "in use".
    func beginFrame() { tick += 1 }

    var totalBytes: Int { imageBytes + maskBytes + canvasBytes }

    /// The reduction level for an image of `pixels` drawn at most `want` device px wide/high.
    static func level(pixels: CGSize, want: CGSize) -> Int {
        guard want.width > 0, want.height > 0 else { return 0 }
        var k = 0
        var w = pixels.width, h = pixels.height
        while w / 2 >= want.width && h / 2 >= want.height && k < 6 { w /= 2; h /= 2; k += 1 }
        // and never keep more than 4096 px on a side
        while (w > 4096 || h > 4096) && k < 8 { w /= 2; h /= 2; k += 1 }
        return k
    }

    // MARK: Canvas frames (per-frame repaint fix)
    //
    // A `<canvas>` presents a new `CGImage` per drawn frame. As an ordinary image each frame was a new key: an async,
    // mipmapped upload during which the canvas drew *nothing* — the court canvas on a page flickered blank/drawn with
    // every frame. A canvas is a stream (its element): a new frame is uploaded at once, without mipmaps (canvases are
    // drawn near 1:1), and until it is the stream's last texture is drawn. `HYDRADOM_CANVAS_STREAM_LEGACY=1` = canvases
    // as plain images (A/B).
    private final class CanvasStream {
        var image: CGImage?
        var noted: CGImage?
        var texture: MTLTexture?
        var bytes = 0
        var lastUse = 0
    }
    private var streams: [String: CanvasStream] = [:]
    /// Images that are a canvas stream's frame (held by the stream: identities stay valid).
    private var streamOfImage: [ObjectIdentifier: String] = [:]
    private(set) var canvasBytes = 0
    nonisolated static let canvasStreamLegacy = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_STREAM_LEGACY"] == "1"

    /// The compiler met `image` as the current frame of the canvas `stream` (its node id).
    func noteCanvasFrame(_ image: CGImage, stream key: String) {
        guard !Self.canvasStreamLegacy else { return }
        let s: CanvasStream
        if let found = streams[key] { s = found } else { s = CanvasStream(); streams[key] = s }
        if let old = s.noted, old !== image, old !== s.image { streamOfImage[ObjectIdentifier(old)] = nil }
        s.noted = image
        streamOfImage[ObjectIdentifier(image)] = key
    }

    private func streamTexture(_ image: CGImage, stream s: CanvasStream) -> MTLTexture? {
        s.lastUse = tick
        if s.image === image, let t = s.texture { return t }
        guard let (tex, bytes) = HydraTextureCache.makeCanvasTexture(device: device, image: image)
                ?? HydraTextureCache.makeImageTexture(device: device, queue: queue, image: image,
                                                      level: 0, mipmapped: false) else {
            return s.texture
        }
        if let old = s.image, old !== image, old !== s.noted { streamOfImage[ObjectIdentifier(old)] = nil }
        canvasBytes += bytes - s.bytes
        s.image = image
        s.texture = tex
        s.bytes = bytes
        return tex
    }

    private func dropStreams(where unused: (CanvasStream) -> Bool) {
        for (k, s) in streams where unused(s) {
            if let i = s.image { streamOfImage[ObjectIdentifier(i)] = nil }
            if let n = s.noted { streamOfImage[ObjectIdentifier(n)] = nil }
            canvasBytes -= s.bytes
            streams.removeValue(forKey: k)
        }
    }

    /// The texture for `image` at reduction `level`, or nil while it is being uploaded.
    func texture(for image: CGImage, level: Int) -> MTLTexture? {
        // A WebGL canvas frame is a Metal texture already (renderengine/WebGL/).
        if let gl = WebGLFrameRegistry.shared.texture(for: image) { return gl }
        if !streams.isEmpty, let stream = streamOfImage[ObjectIdentifier(image)], let s = streams[stream] {
            return streamTexture(image, stream: s)
        }
        let key = ImageKey(id: ObjectIdentifier(image), level: level)
        let e: ImageEntry
        if let found = images[key] {
            e = found
        } else {
            // Over the upload cap: try again at a later frame (an upload in flight lands and asks
            // for one). No entry meanwhile — an entry holds its CGImage.
            if !synchronousUploads, !Self.eagerUploadsLegacy, uploadsInFlight >= Self.maxConcurrentUploads { return nil }
            e = ImageEntry(image: image)
            images[key] = e
        }
        e.lastUse = tick
        if let t = e.texture {
            if !e.drawnOnce { e.drawnOnce = true; ImageTrace.mark(image: image, "drawn") }
            return t
        }
        if synchronousUploads && !e.pending && !e.failed {
            if let (tex, bytes) = HydraTextureCache.makeImageTexture(device: device, queue: queue, image: image, level: level) {
                e.texture = tex; e.bytes = bytes; imageBytes += bytes
                evictIfNeeded()
                return tex
            }
            e.failed = true
            return nil
        }
        if !e.pending && !e.failed {
            if !Self.eagerUploadsLegacy, uploadsInFlight >= Self.maxConcurrentUploads { return nil }
            e.pending = true
            uploadsInFlight += 1
            let device = self.device, queue = self.queue, owner = callbackQueue
            let asked = CACurrentMediaTime()
            DispatchQueue.global(qos: .userInitiated).async {
                let t0 = CACurrentMediaTime()
                let made = HydraTextureCache.makeImageTexture(device: device, queue: queue, image: image, level: level)
                let ms = (CACurrentMediaTime() - t0) * 1000, waited = (t0 - asked) * 1000
                owner.async { [weak self] in
                    e.pending = false
                    guard let self else { return }
                    self.uploadsInFlight -= 1
                    self.uploadMs.n += 1; self.uploadMs.total += ms; self.uploadMs.max = max(self.uploadMs.max, ms)
                    ImageTrace.mark(image: image, made != nil ? "upload" : "uploadFailed")
                    if Self.debug { print(String(format: "[HydraMetal] upload %dx%d L%d %.0fms (queued %.0fms) inFlight=%d", image.width, image.height, level, ms, waited, self.uploadsInFlight)) }
                    guard let (tex, bytes) = made else { e.failed = true; self.onLoad?(); return }   // a capped upload may wait for this
                    // dropped from the cache meanwhile (navigation): don't resurrect
                    guard self.images[key] === e else { return }
                    e.texture = tex
                    e.bytes = bytes
                    self.imageBytes += bytes
                    self.loadCount += 1
                    self.evictIfNeeded()
                    if Self.debug, self.loadCount % 10 == 0 {
                        print("[HydraMetal] textures uploads=\(self.loadCount) images=\(self.images.count) \(self.imageBytes >> 20)MB masks=\(self.maskBytes >> 20)MB inFlight=\(self.uploadsInFlight) budget=\(self.budget >> 20)MB footprint=\(Int(PerfTrace.memoryFootprint().footprint / 1_048_576))MB")
                    }
                    self.onLoad?()
                }
            }
        }
        return nil
    }

    /// True once `image` at `level` is resident (snapshot: wait until everything is).
    func isResident(_ image: CGImage, level: Int) -> Bool {
        if WebGLFrameRegistry.shared.texture(for: image) != nil { return true }
        return images[ImageKey(id: ObjectIdentifier(image), level: level)]?.texture != nil
    }

    var pendingUploads: Int { images.values.filter { $0.pending }.count }

    /// An R8 coverage mask, built by `make` (width, height, bytes) the first time `key` is seen.
    func mask(key: Int, make: () -> (Int, Int, [UInt8])?) -> MTLTexture? {
        if let m = masks[key] { m.lastUse = tick; return m.texture }
        guard let (w, h, data) = make(), w > 0, h > 0 else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        t.label = "hydra.mask"
        data.withUnsafeBytes { t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w) }
        let m = MaskEntry(texture: t, bytes: w * h)
        m.lastUse = tick
        masks[key] = m
        maskBytes += m.bytes
        evictIfNeeded()
        return t
    }

    func evictIfNeeded() {
        // Canvas streams no frame drew for ~2 s (a removed canvas).
        if !streams.isEmpty { dropStreams { $0.lastUse < tick - 120 } }
        guard totalBytes > budget else { return }
        // least recently drawn first; never what the current frame uses
        var victims: [(Int, () -> Void)] = []
        for (k, e) in images where e.texture == nil && !e.pending && e.lastUse < tick {
            images.removeValue(forKey: k)   // failed / never uploaded: only pins its CGImage
        }
        for (k, e) in images where e.texture != nil && e.lastUse < tick {
            victims.append((e.lastUse, { [unowned self] in self.imageBytes -= e.bytes; self.images.removeValue(forKey: k) }))
        }
        for (k, m) in masks where m.lastUse < tick {
            victims.append((m.lastUse, { [unowned self] in self.maskBytes -= m.bytes; self.masks.removeValue(forKey: k) }))
        }
        victims.sort { $0.0 < $1.0 }
        for (_, drop) in victims {
            guard totalBytes > budget * 3 / 4 else { break }
            drop()
        }
    }

    /// Navigation / memory warning: drop everything not used by the frame being drawn.
    func trim(keepCurrent: Bool = true) {
        dropStreams { !keepCurrent || $0.lastUse < tick }
        for (k, e) in images where (!keepCurrent || e.lastUse < tick) && !e.pending {
            imageBytes -= e.bytes; images.removeValue(forKey: k)
        }
        for (k, m) in masks where !keepCurrent || m.lastUse < tick {
            maskBytes -= m.bytes; masks.removeValue(forKey: k)
        }
    }

    /// A canvas frame already in the texture's format (the canvas store's bitmaps are
    /// premultiplied RGBA8 sRGB): its bytes are copied straight in, no CG redraw.
    nonisolated static func makeCanvasTexture(device: MTLDevice, image: CGImage) -> (MTLTexture, Int)? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.alphaInfo == .premultipliedLast,
              image.byteOrderInfo == .order32Big || image.byteOrderInfo == .orderDefault,
              image.colorSpace?.name == CGColorSpace.sRGB,
              let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
              CFDataGetLength(data) >= image.bytesPerRow * h else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        t.label = "hydra.canvas"
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: bytes, bytesPerRow: image.bytesPerRow)
        return (t, w * h * 4)
    }

    /// Premultiplied RGBA8 (sRGB) at 1/2^level, mipmapped. Runs off the main thread.
    nonisolated static func makeImageTexture(device: MTLDevice, queue: MTLCommandQueue, image: CGImage,
                                             level: Int, mipmapped: Bool = true) -> (MTLTexture, Int)? {
        let div = 1 << level
        let w = max(1, image.width / div), h = max(1, image.height / div)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ok = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            ctx.interpolationQuality = .high
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        let mips = mipmapped && (w > 1 || h > 1)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: mips)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        t.label = "hydra.image"
        bytes.withUnsafeBytes { t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 4) }
        if mips, let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: t)
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
        }
        return (t, w * h * 4 * (mips ? 4 : 3) / 3)
    }

    /// Rasterises `path` (already in raster pixel coordinates, y down) into an R8 mask.
    static func rasterize(width w: Int, height h: Int, _ draw: (CGContext) -> Void) -> (Int, Int, [UInt8])? {
        guard w > 0, h > 0, w <= 8192, h <= 8192 else { return nil }
        var data = [UInt8](repeating: 0, count: w * h)
        let ok = data.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            // y down, like the document
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.setStrokeColor(gray: 1, alpha: 1)
            ctx.setShouldAntialias(true)
            draw(ctx)
            return true
        }
        return ok ? (w, h, data) : nil
    }
}
