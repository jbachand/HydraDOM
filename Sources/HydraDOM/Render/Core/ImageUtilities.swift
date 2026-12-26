import Foundation
import Just
import os
import ImageIO
#if canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
typealias PlatformImage = NSImage
#endif

// MARK: - Shared Picture/Source Resolution

/// Shared logic for resolving `<picture>` / `<source>` / `srcset` candidates.
/// Used by UIKit `UIKitRenderView` for image rendering.
enum ImageSourceResolver {

    /// The image an `<img>` shows and the density of the chosen candidate (HTML §4.8.4.3 "update the image data" /
    /// "select an image source"): a `<picture>`'s first `<source>` whose `type` is supported and whose `media` matches,
    /// else the `<img>`'s own `srcset` (with `src` as the 1x candidate), else `src`. The natural size of the image is
    /// its pixel size divided by `density` (§4.8.4.3.1 "density-corrected natural width").
    struct Selection {
        let url: URL
        let density: Double
    }

    static func selectImageSource(for img: HNode, viewport: CSSViewport, baseURL: @autoclosure () -> URL?) -> Selection? {
        if let picture = img.parent, picture.tagName == "picture" {
            for child in picture.childElements {
                if child == img { break }
                guard child.tagName == "source" else { continue }
                // HTML §4.8.1: a <source> whose `type` the UA cannot decode is
                // skipped before its media condition is even looked at.
                if let type = child.attributes["type"], !type.trimmingCharacters(in: .whitespaces).isEmpty,
                   !supportsImageType(type) { continue }
                // A media *list* is a disjunction: `(max-width:600px), print`.
                if let mediaAttr = child.attributes["media"], !mediaAttr.isEmpty {
                    let queries = CSSParser.parseMediaQueryList(mediaAttr)
                    let matches = queries.isEmpty || queries.contains { $0.matches(viewport) }
                    if !matches { continue }
                }
                // HTML: a `<source>` without `srcset` is ignored.
                guard let srcset = child.attributes["srcset"], !srcset.isEmpty else { continue }
                // A source with no usable candidate is skipped (HTML "update
                // the source set"); the first usable one wins.
                guard let c = bestCandidateWithDensity(
                        fromSrcset: srcset, viewportWidth: viewport.width,
                        slotWidth: slotWidth(fromSizes: child.attributes["sizes"], viewport: viewport),
                        devicePixelRatio: viewport.devicePixelRatio),
                      let url = resolveURL(from: c.url, baseURL: baseURL()) else { continue }
                return Selection(url: url, density: c.density)
            }
        }
        let src = img.attributes["src"].flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if let srcset = img.attributes["srcset"], !srcset.isEmpty,
           let c = bestCandidateWithDensity(
               fromSrcset: srcset, viewportWidth: viewport.width,
               slotWidth: slotWidth(fromSizes: img.attributes["sizes"], viewport: viewport),
               devicePixelRatio: viewport.devicePixelRatio, src: src),
           let url = resolveURL(from: c.url, baseURL: baseURL()) {
            return Selection(url: url, density: c.density)
        }
        if let src, let url = resolveURL(from: src, baseURL: baseURL()) {
            return Selection(url: url, density: 1)
        }
        return nil
    }

    /// The URL of `<picture>`'s image (see `selectImageSource`).
    static func resolvePictureSourceURL(
        from pictureNode: HNode,
        viewport: CSSViewport,
        baseURL: URL?
    ) -> URL? {
        guard let img = pictureNode.childElements.first(where: { $0.tagName == "img" }) else { return nil }
        return selectImageSource(for: img, viewport: viewport, baseURL: baseURL)?.url
    }

    /// Image MIME types this platform can decode. Unknown types are accepted —
    /// only formats known to be undecodable are rejected, so a future format does
    /// not silently disable a whole `<picture>`.
    static let decodableImageTypes: Set<String> = [
        "image/png", "image/apng", "image/jpeg", "image/jpg", "image/pjpeg", "image/gif",
        "image/webp", "image/avif", "image/heic", "image/heif", "image/jxl",
        "image/bmp", "image/x-ms-bmp", "image/tiff", "image/x-icon",
        "image/vnd.microsoft.icon", "image/svg+xml"
    ]

    static func supportsImageType(_ type: String) -> Bool {
        let t = type.lowercased().split(separator: ";").first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        // The formats ImageIO decodes on iOS (WebKit iOS's list: png, jpeg, gif, webp, avif, heic/heif, jxl, bmp, tiff,
        // ico) plus SVG, which the engine renders itself. An unknown `image/x-bogus` is skipped like WebKit skips it.
        if t.isEmpty { return true }
        #if os(watchOS)
        // watchOS ImageIO lacks some of them (AVIF / WebP / JXL): skip that `<source>` (watch rendering fix).
        if !ResourceMIMEType.imageTypeDecodable(t) { return false }
        #endif
        return Self.decodableImageTypes.contains(t)
    }

    /// Resolves a `sizes` attribute to the image slot width in CSS px.
    ///
    /// `sizes` is a comma-separated list of `<media-condition> <length>` pairs with a
    /// bare `<length>` default; the first matching entry wins. Supports `px`, `vw`,
    /// `em`/`rem` (16 px), `calc()`/`min()`/`max()`/`clamp()` via `CSSValueParser`.
    /// Returns nil when there is no `sizes` attribute or nothing parses.
    static func slotWidth(fromSizes sizes: String?, viewport: CSSViewport) -> Double? {
        guard let sizes, !sizes.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let parser = CSSValueParser(viewport: viewport)
        // Split on top-level commas (calc() may contain commas).
        var entries: [String] = []
        var current = ""
        var depth = 0
        for ch in sizes {
            if ch == "(" { depth += 1 }
            if ch == ")" { depth = max(0, depth - 1) }
            if ch == "," && depth == 0 { entries.append(current); current = "" } else { current.append(ch) }
        }
        entries.append(current)

        for rawEntry in entries {
            let entry = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty else { continue }
            // Media condition is a leading parenthesised group (possibly several joined by "and").
            var lengthText = entry
            var conditionText: String? = nil
            if entry.hasPrefix("(") {
                // The length starts after the last top-level ")" group.
                var d = 0
                var splitIndex: String.Index? = nil
                var idx = entry.startIndex
                while idx < entry.endIndex {
                    let ch = entry[idx]
                    if ch == "(" { d += 1 }
                    if ch == ")" {
                        d -= 1
                        if d == 0 {
                            // Look ahead: if next non-space token is "and", keep going.
                            var look = entry.index(after: idx)
                            while look < entry.endIndex && entry[look].isWhitespace { look = entry.index(after: look) }
                            if entry[look...].lowercased().hasPrefix("and") {
                                idx = look
                                continue
                            }
                            splitIndex = entry.index(after: idx)
                            break
                        }
                    }
                    idx = entry.index(after: idx)
                }
                if let splitIndex {
                    conditionText = String(entry[entry.startIndex..<splitIndex])
                    lengthText = String(entry[splitIndex...]).trimmingCharacters(in: .whitespaces)
                }
            }
            if let conditionText {
                let queries = CSSParser.parseMediaQueryList(conditionText)
                if !queries.isEmpty, !queries.contains(where: { $0.matches(viewport) }) { continue }
            }
            let lower = lengthText.lowercased()
            if lower == "auto" { return viewport.width }
            if let px = parser.parseLength(lower), px > 0 { return Double(px) }
        }
        return nil
    }

    /// One image candidate of a `srcset` (HTML §4.8.4.3.10): its URL and at most one of
    /// a width descriptor or a pixel-density descriptor (`h` is accepted with `w` and ignored,
    /// like WebKit's `parseImageCandidatesFromSrcsetAttribute`).
    struct SrcsetCandidate: Equatable {
        let url: String
        var width: Int? = nil
        var density: Double? = nil
    }

    /// HTML §4.8.4.3.10 "parse a srcset attribute". A candidate's URL is every character up to ASCII white space,
    /// **commas included**: only trailing commas end it (`a.jpg,b.jpg` is one URL; `a.jpg, b.jpg` two). CDNs put commas
    /// inside the URL (a news site `…?c=16x9&q=h_270,w_480,c_fill/f_webp 1x`, Cloudinary transforms); the old splitter
    /// cut those at every comma and fetched `…/c_fill/f_webp` from the page's origin (404 HTML → every picture on a
    /// news site broken). A `data:` URL needs no special case (its commas are inside the token). Descriptors are
    /// tokenised with the spec's in-parens state; a candidate whose descriptors are invalid (two of them, `0w`, `4.5w`,
    /// a negative `x`, `h` without `w`, an unknown one) is dropped.
    static func parseSrcset(_ input: String) -> [SrcsetCandidate] {
        let chars = Array(input.unicodeScalars)
        func isSpace(_ c: Unicode.Scalar) -> Bool {
            c == " " || c == "\t" || c == "\n" || c == "\u{0C}" || c == "\r"
        }
        var candidates: [SrcsetCandidate] = []
        var pos = 0
        while true {
            // Splitting loop: skip white space and commas.
            while pos < chars.count, isSpace(chars[pos]) || chars[pos] == "," { pos += 1 }
            if pos >= chars.count { return candidates }
            var url = String.UnicodeScalarView()
            while pos < chars.count, !isSpace(chars[pos]) { url.append(chars[pos]); pos += 1 }
            var descriptors: [String] = []
            if url.last == "," {
                while url.last == "," { url.removeLast() }
            } else {
                // Tokenise descriptors.
                enum State { case inDescriptor, inParens, afterDescriptor }
                var state = State.inDescriptor
                var current = ""
                tokenize: while true {
                    let c: Unicode.Scalar? = pos < chars.count ? chars[pos] : nil
                    switch state {
                    case .inDescriptor:
                        guard let c else {
                            if !current.isEmpty { descriptors.append(current) }
                            break tokenize
                        }
                        if isSpace(c) {
                            if !current.isEmpty { descriptors.append(current); current = ""; state = .afterDescriptor }
                        } else if c == "," {
                            pos += 1
                            if !current.isEmpty { descriptors.append(current) }
                            break tokenize
                        } else if c == "(" {
                            current.unicodeScalars.append(c); state = .inParens
                        } else {
                            current.unicodeScalars.append(c)
                        }
                    case .inParens:
                        guard let c else {
                            descriptors.append(current)
                            break tokenize
                        }
                        current.unicodeScalars.append(c)
                        if c == ")" { state = .inDescriptor }
                    case .afterDescriptor:
                        guard let c else { break tokenize }
                        if !isSpace(c) { state = .inDescriptor; continue tokenize }
                    }
                    pos += 1
                }
            }
            // Parse the descriptors.
            var candidate = SrcsetCandidate(url: String(url))
            var hasHeight = false
            var error = false
            func isNonNegativeInteger(_ s: Substring) -> Bool {
                !s.isEmpty && s.unicodeScalars.allSatisfy { $0.properties.numericType != nil && $0.isASCII }
            }
            for d in descriptors {
                guard let last = d.last else { error = true; continue }
                let value = d.dropLast()
                switch last {
                case "w":
                    if candidate.width != nil || candidate.density != nil || !isNonNegativeInteger(value) { error = true; break }
                    guard let w = Int(value), w > 0 else { error = true; break }
                    candidate.width = w
                case "x":
                    // A valid floating-point number: digits, optional fraction, optional exponent.
                    if candidate.width != nil || candidate.density != nil || hasHeight { error = true; break }
                    guard Self.isValidFloatingPointNumber(value), let x = Double(value), x >= 0 else { error = true; break }
                    candidate.density = x
                case "h":
                    if hasHeight || candidate.density != nil || !isNonNegativeInteger(value) { error = true; break }
                    guard let h = Int(value), h > 0 else { error = true; break }
                    hasHeight = true
                default:
                    error = true
                }
            }
            if hasHeight, candidate.width == nil { error = true }
            if !error, !candidate.url.isEmpty { candidates.append(candidate) }
        }
    }

    /// HTML §2.3.4.3 "valid floating-point number" (`-`? digits (`.` digits)? (`e` `+|-`? digits)?,
    /// or a leading `.`); `Double("inf")` / `"1."` / `"+1"` are not.
    static func isValidFloatingPointNumber(_ s: Substring) -> Bool {
        var i = s.startIndex
        func digits() -> Int {
            var n = 0
            while i < s.endIndex, s[i].isASCII, s[i].isNumber { i = s.index(after: i); n += 1 }
            return n
        }
        if i < s.endIndex, s[i] == "-" { i = s.index(after: i) }
        let intDigits = digits()
        var fracDigits = 0
        if i < s.endIndex, s[i] == "." {
            i = s.index(after: i)
            fracDigits = digits()
            if fracDigits == 0 { return false }
        }
        if intDigits == 0 && fracDigits == 0 { return false }
        if i < s.endIndex, s[i] == "e" || s[i] == "E" {
            i = s.index(after: i)
            if i < s.endIndex, s[i] == "-" || s[i] == "+" { i = s.index(after: i) }
            if digits() == 0 { return false }
        }
        return i == s.endIndex
    }

    /// Selects the best URL from a `srcset` attribute value.
    ///
    /// Handles width descriptors (`480w`), pixel-density descriptors (`2x`),
    /// and plain URLs. For `w` descriptors the target width is
    /// `slotWidth ?? viewportWidth` multiplied by `devicePixelRatio`; picks the
    /// smallest candidate that is >= that, else the largest available. For `x`
    /// descriptors picks the smallest density >= the device pixel ratio.
    static func bestCandidate(
        fromSrcset srcset: String,
        viewportWidth: Double,
        slotWidth: Double? = nil,
        devicePixelRatio: Double = 1.0
    ) -> String? {
        bestCandidateWithDensity(fromSrcset: srcset, viewportWidth: viewportWidth,
                                 slotWidth: slotWidth, devicePixelRatio: devicePixelRatio)?.url
    }

    /// The candidate and its pixel density (HTML §4.8.4.3.1): an `x`
    /// descriptor's value, or for a `w` descriptor `width / sizes` (the slot,
    /// 100vw without `sizes`). `src` joins the set as the 1x candidate when
    /// the set has no `w` descriptors and no 1x entry. Selection (UA-defined):
    /// the smallest density covering the device pixel ratio, else the densest.
    static func bestCandidateWithDensity(
        fromSrcset srcset: String,
        viewportWidth: Double,
        slotWidth: Double? = nil,
        devicePixelRatio: Double = 1.0,
        src: String? = nil
    ) -> (url: String, density: Double)? {
        var set: [(url: String, density: Double)] = []
        var sawWidth = false
        let slot = max(1, slotWidth ?? viewportWidth)
        for candidate in parseSrcset(srcset) {
            if let w = candidate.width {
                sawWidth = true
                set.append((candidate.url, Double(w) / slot))
            } else {
                set.append((candidate.url, candidate.density ?? 1.0))
            }
        }
        if let src, !sawWidth, !set.contains(where: { $0.density == 1.0 }) {
            set.append((src, 1.0))
        }
        guard !set.isEmpty else { return nil }
        let sorted = set.sorted { $0.density < $1.density }
        return sorted.first(where: { $0.density >= devicePixelRatio }) ?? sorted.last
    }

    /// Reads the intrinsic size an `<img>` should lay out with before (or after)
    /// decoding: `width`/`height` attributes, then the decoded size recorded by
    /// `ImageIntrinsicSizeStore`. Returns nil when unknown.
    static func declaredIntrinsicSize(of node: HNode) -> CGSize? {
        if let w = node.attributes[ImageIntrinsicSizeStore.widthAttribute].flatMap(Double.init),
           let h = node.attributes[ImageIntrinsicSizeStore.heightAttribute].flatMap(Double.init),
           w > 0, h > 0 {
            return CGSize(width: w, height: h)
        }
        return nil
    }

    /// A `data:` URL with an unescaped payload — `data:image/svg+xml;utf8,<svg …>`
    /// is how inline icons are usually written — is rejected outright by
    /// `URL(string:)` because of the raw `<`, `>`, `#` and spaces. Percent-encode
    /// the payload so the URL parses; `RenderImagePipeline` decodes it back.
    static func normalizedDataURL(_ raw: String) -> URL? {
        guard raw.lowercased().hasPrefix("data:") else { return nil }
        // Only a string that is already a valid URL is taken as is: given a raw space, `URL(string:)` escapes the whole
        // string, `%` included, so an escaped payload came back double-encoded (`%253C`).
        var urlChars = CharacterSet.urlQueryAllowed
        urlChars.insert(charactersIn: "%#")
        if raw.unicodeScalars.allSatisfy({ urlChars.contains($0) }), let direct = URL(string: raw) { return direct }
        guard let comma = raw.firstIndex(of: ",") else { return nil }
        let head = String(raw[raw.startIndex...comma])
        let payload = String(raw[raw.index(after: comma)...])
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "#")
        // A payload that is already percent-encoded (`%3Csvg … width=%2720%27` with a raw space) is decoded first, or
        // its `%` would be escaped again (`%253C`) and the bytes would never read as SVG.
        let plain = payload.removingPercentEncoding ?? payload
        guard let escaped = plain.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: head + escaped)
    }

    /// Resolves a raw URL string against an optional base URL.
    static func resolveURL(from rawValue: String, baseURL: @autoclosure () -> URL?) -> URL? {
        if rawValue.lowercased().hasPrefix("data:") {
            return normalizedDataURL(rawValue)
        }
        if let absolute = URL(string: rawValue), absolute.scheme != nil {
            return absolute
        }
        if let base = baseURL() {
            return URL(string: rawValue, relativeTo: base)?.absoluteURL
        }
        return URL(string: rawValue)
    }
}

// MARK: - Intrinsic Size Store & Relayout Hook

/// Records decoded image pixel sizes so the layout engine can size `<img>`
/// elements that have no `width`/`height` attributes.
///
/// When an image decodes, the renderer calls `record(size:for:url:)`, which
/// stamps the size on the node (`data-rn-natural-width/height` attributes, also
/// readable as `naturalWidth`/`naturalHeight` by the JS bridge), keeps a URL-keyed
/// copy for nodes created later, and fires `onImageDecoded` so the app can run a
/// relayout. The app wires the hook once (see the report for the call site).
enum ImageIntrinsicSizeStore {
    static let widthAttribute = "data-rn-natural-width"
    static let heightAttribute = "data-rn-natural-height"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var sizesByURL: [URL: CGSize] = [:]

    /// App hook: called on the main thread after an image's intrinsic size became
    /// known and was stamped on `node`. The app should schedule a relayout of the
    /// current document (coalesced).
    nonisolated(unsafe) static var onImageDecoded: ((HNode) -> Void)?

    static func size(for url: URL) -> CGSize? {
        lock.lock(); defer { lock.unlock() }
        return sizesByURL[url]
    }

    /// Stamp `size` on `node` and notify. Returns true when the node's recorded
    /// size changed (so callers can skip redundant relayout requests).
    @discardableResult
    static func record(size: CGSize, for node: HNode, url: URL?) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        if let url {
            lock.lock()
            sizesByURL[url] = size
            lock.unlock()
        }
        let w = String(Int(size.width.rounded()))
        let h = String(Int(size.height.rounded()))
        if node.attributes[widthAttribute] == w && node.attributes[heightAttribute] == h {
            return false
        }
        node.setAttribute(name: widthAttribute, value: w)
        node.setAttribute(name: heightAttribute, value: h)
        onImageDecoded?(node)
        return true
    }

    /// Pre-stamp a node from the URL cache (image decoded earlier for another node).
    static func prime(node: HNode, url: URL) {
        guard node.attributes[widthAttribute] == nil, let size = size(for: url) else { return }
        node.setAttribute(name: widthAttribute, value: String(Int(size.width.rounded())))
        node.setAttribute(name: heightAttribute, value: String(Int(size.height.rounded())))
    }

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        sizesByURL.removeAll()
    }
}

// MARK: - Image Pipeline

/// perf fix (memory census, 2026-09-29): the decoded-image caches are budgeted by **bytes**, not only by count. A
/// `UIImage(data:)` keeps ImageIO's decoded pixels for as long as it lives, so 400 cached images kept every bitmap the
/// page ever showed: a product site's ImageIO region grew 20 → 113 MB over one scroll to the bottom while the far
/// units' views were recycled. The caches now hold at most `HYDRADOM_IMAGE_CACHE_MB` (default 32) of decoded pixels each
/// (they hold the same images); views on screen keep theirs alive, a recycled unit's image is decoded again from the
/// raw bytes (`dataCache`, `HYDRADOM_IMAGE_DATA_CACHE_MB`, default 8, of encoded bytes — a copy of what the HTTP cache's
/// memory tier already holds) or the HTTP cache when it comes back. `HYDRADOM_IMAGE_CACHE_MB=0` = the old count-only caches
/// (A/B).
nonisolated enum DecodedImageBudget {
    static let decodedBytes: Int = {
        let mb = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_CACHE_MB"].flatMap(Int.init) ?? 32
        return max(0, mb) * 1_048_576
    }()
    static let encodedBytes: Int = {
        guard decodedBytes > 0 else { return 0 }
        let mb = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_DATA_CACHE_MB"].flatMap(Int.init) ?? 8
        return max(0, mb) * 1_048_576
    }()

    /// Bytes of decoded pixels behind `image` (4 bytes per pixel of the backing bitmap).
    static func cost(of image: PlatformImage) -> Int {
        #if canImport(UIKit)
        if let cg = image.cgImage { return max(1, cg.bytesPerRow * cg.height) }
        return max(1, Int(image.size.width * image.scale * image.size.height * image.scale * 4))
        #else
        return max(1, Int(image.size.width * image.size.height * 4))
        #endif
    }
}

private final class PlatformImageBox: NSObject {
    let image: PlatformImage
    init(image: PlatformImage) {
        self.image = image
    }
}

/// A fetched resource's bytes and its supplied MIME type (`ResourceMIMEType.supplied`).
private final class FetchedImageBytes: NSObject, @unchecked Sendable {
    let data: Data
    let mimeType: String?
    init(data: Data, mimeType: String?) {
        self.data = data
        self.mimeType = mimeType
    }
    /// The computed image type (HTML §4.8.4.3, MIME Sniffing §8.2): SVG only when declared.
    var kind: ResourceMIMEType.ImageKind { ResourceMIMEType.imageKind(forSupplied: mimeType) }
}

private final class LoadedImageBox: NSObject {
    let image: PlatformImage
    let intrinsicSize: CGSize
    let natural: RenderImagePipeline.NaturalDimensions
    init(image: PlatformImage, intrinsicSize: CGSize, natural: RenderImagePipeline.NaturalDimensions) {
        self.image = image
        self.intrinsicSize = intrinsicSize
        self.natural = natural
    }
}

/// Synchronously readable mirror of `RenderImagePipeline`'s decoded rasters.
///
/// The pipeline is an `actor`, so *every* lookup — including a straight cache
/// hit — costs at least one suspension. The renderer therefore always created
/// its `UIImageView` empty and filled it a run loop later, which on a page that
/// re-renders on an interval (a clock, a stats poll) is a visible flash of every
/// image once per tick. Nothing here fetches or decodes: it only answers
/// "do we already have these exact pixels?" on the main thread.
///
/// `NSCache` is itself thread-safe, so this is safe to write from the actor.
final class DecodedImageMemoryCache: @unchecked Sendable {
    static let shared = DecodedImageMemoryCache()
    private let cache = NSCache<NSString, LoadedImageBox>()

    private init() {
        cache.countLimit = 400
        if DecodedImageBudget.decodedBytes > 0 { cache.totalCostLimit = DecodedImageBudget.decodedBytes }
    }

    fileprivate func store(image: PlatformImage, intrinsicSize: CGSize,
                           natural: RenderImagePipeline.NaturalDimensions, forKey key: NSString) {
        let box = LoadedImageBox(image: image, intrinsicSize: intrinsicSize, natural: natural)
        if DecodedImageBudget.decodedBytes > 0 {
            cache.setObject(box, forKey: key, cost: DecodedImageBudget.cost(of: image))
        } else {
            cache.setObject(box, forKey: key)
        }
    }

    fileprivate func lookup(_ key: NSString)
        -> (image: PlatformImage, intrinsicSize: CGSize, natural: RenderImagePipeline.NaturalDimensions)? {
        guard let box = cache.object(forKey: key) else { return nil }
        return (box.image, box.intrinsicSize, box.natural)
    }

    func removeAll() { cache.removeAllObjects() }
}

/// Image paints in flight: a load the renderer started for a view (an `<img>`, a `background-image` / `mask-image` /
/// `border-image` / `list-style-image` layer, a `content: url()` replacement, a `<video poster>`) whose decoded raster
/// has not been handed to that view yet. Counted from the moment the load `Task` is created (on the main actor, inside
/// the build pass) until its body — fetch, decode, and the assignment to the view — has returned, so `pending == 0`
/// means every image the current tree asked for is either on its layer or failed. The comparison capture waits
/// (bounded) for it, the image counterpart of `WebFontRegistry.hasPendingLoads`.
@MainActor
enum ImagePaintTracker {
    private(set) static var pending = 0

    /// `Task { @MainActor in body }`, counted while it runs.
    @discardableResult
    static func task(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        pending += 1
        return Task { @MainActor in
            defer { pending -= 1 }
            await body()
        }
    }
}

/// Shared image loading pipeline with two-tier caching:
/// 1. In-memory `NSCache` for decoded images (fast path)
/// 2. `ResourceHTTPCache.shared` for raw HTTP responses (follows HTTP cache headers)
actor RenderImagePipeline {
    static let shared = RenderImagePipeline()

    /// A rendered image and the request context permitted to supply its bytes.
    nonisolated struct Source: Hashable, Sendable {
        struct CORS: Hashable, Sendable {
            let documentID: UUID
            let documentURL: URL
            let credentials: Bool
            let referrerPolicy: String
        }
        let url: URL
        let cors: CORS?

        init(_ url: URL, node: HNode? = nil) {
            self.url = url
            if let node, node.tagName == "img", let mode = node.attributes["crossorigin"],
               ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
               let document = Self.ownerDocument(of: node) {
                let client = BrowserRequestContext.imageDocument(for: document.id)
                let registered: URL? = nil   // Just's tree: no JustDOMAdapter registry; the request context names the URL
                guard let documentURL = client?.url ?? registered else {
                    cors = nil
                    return
                }
                let attribute = node.attributes["referrerpolicy"]?.lowercased() ?? ""
                let policy = JeffJSReferrerPolicy(rawValue: attribute)
                cors = CORS(documentID: document.id, documentURL: documentURL,
                            credentials: mode.lowercased() == "use-credentials",
                            referrerPolicy: policy.flatMap { $0 == .empty ? nil : $0 }?.rawValue
                                ?? client?.policy.rawValue ?? "")
                return
            }
            cors = nil
        }

        private static func ownerDocument(of node: HNode) -> HNode? {
            return node.justOwnerDocument
        }

        var cacheID: String {
            guard let cors else { return url.absoluteString }
            // The prefix cannot occur in a serialized author URL. The document partition
            // keeps credentialed cache hits within the page that made the request.
            return "\u{0}image|\(cors.documentID)|\(cors.credentials)|\(cors.referrerPolicy)|\(cors.documentURL.absoluteString)\u{0}\(url.absoluteString)"
        }
    }

    private let session: URLSession
    /// Decoded rasters, keyed by `url|WxH` — an SVG is resolution independent, so
    /// the same URL legitimately has one raster per layout size.
    private let decodedImageCache = NSCache<NSString, PlatformImageBox>()
    /// Raw bytes + supplied MIME type, keyed by URL, so N different sizes of one SVG
    /// cost one fetch.
    private let dataCache = NSCache<NSString, FetchedImageBytes>()
    private var inFlightTasks: [Source: Task<FetchedImageBytes?, Never>] = [:]
    /// URLs whose bytes exist but do not decode to an image — without this an
    /// undecodable asset is re-parsed on every render pass.
    private var undecodable: Set<String> = []
    /// url -> intrinsic (unscaled) size of the source, cached across raster sizes.
    private var intrinsicSizes: [String: CGSize] = [:]
    /// url -> CSS Images 3 §4.1 natural dimensions (an SVG may have none).
    private var naturalDimensions: [String: NaturalDimensions] = [:]

    /// Whether the resource has a natural width *and* height, and its natural ratio when it has only that (an SVG with
    /// neither has nothing — layout then uses the 300x150 default object size). A raster always has a natural size.
    struct NaturalDimensions: Sendable {
        var hasSize: Bool = true
        var ratio: CGFloat? = nil
    }

    init() {
        // The renderer's HTTP cache and policies (`ResourceHTTPCache`).
        self.session = HTMLFetcher.cachedSession
        decodedImageCache.countLimit = 400
        dataCache.countLimit = 200
        if DecodedImageBudget.decodedBytes > 0 {   // perf fix (memory census): byte budgets
            decodedImageCache.totalCostLimit = DecodedImageBudget.decodedBytes
            dataCache.totalCostLimit = DecodedImageBudget.encodedBytes
        }
    }

    /// `HYDRADOM_IMG_DEBUG=1` (alias `HYDRADOM_IMAGE_DEBUG=1`): one `[ImgReq]` line per network outcome
    /// (status, `Content-Type`, computed image type, bytes or the error), `[ImgDebug]` decode
    /// results, and the renderer's `[ImgSel]` source selection (candidate, `<source>`, URL).
    nonisolated static let imageDebug = ProcessInfo.processInfo.environment["HYDRADOM_IMG_DEBUG"] != nil
        || ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_DEBUG"] != nil

    private nonisolated static func cacheKey(_ source: Source, _ targetSize: CGSize?) -> NSString {
        guard let targetSize, targetSize.width > 0, targetSize.height > 0 else {
            return source.cacheID as NSString
        }
        return "\(source.cacheID)|\(Int(targetSize.width.rounded()))x\(Int(targetSize.height.rounded()))" as NSString
    }

    /// - Parameter targetSize: the CSS box the image will be painted into, in
    ///   points. Only vector sources use it (an SVG is rasterised at
    ///   `targetSize × scale`); bitmaps ignore it.
    func loadImage(url: URL, targetSize: CGSize? = nil, scale: CGFloat = 1) async -> PlatformImage? {
        await load(url: url, targetSize: targetSize, scale: scale)?.image
    }

    /// A decoded raster plus the source's *intrinsic* size — for a vector source
    /// the two differ (the raster is at the layout size), and the layout engine
    /// needs the intrinsic one for `__intrinsicWidth`/`__intrinsicHeight`.
    struct LoadedImage {
        let image: PlatformImage
        let intrinsicSize: CGSize
        var natural = NaturalDimensions()
    }

    /// Decodes in flight by cache key (`load`): concurrent requests for one image share one fetch + decode. The actor
    /// is reentrant at the fetch's `await`, so every caller used to pass the cache check before the first decode landed
    /// and decode the image itself — a page's live page asked for one 30x40 player placeholder 245 times in one pass,
    /// 245 serial decodes on this actor, and its `<img>`s were still pending at capture. `HYDRADOM_IMAGE_DECODE_COALESCE=0` =
    /// the old path (A/B).
    private var inFlightDecodes: [NSString: Task<LoadedImage?, Never>] = [:]
    nonisolated static let blobImagesLegacy = ProcessInfo.processInfo.environment["HYDRADOM_BLOB_IMAGES_LEGACY"] == "1"
    nonisolated static let coalesceDecodes = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_DECODE_COALESCE"] != "0"

    /// - Parameter cacheDecoded: false = do not put the raster in the shared decoded-image
    ///   caches (the caller keeps it: `CanvasBitmapStore` holds a canvas source's full-size
    ///   pixels for its element; inserting them evicted the page's own small view images).
    func load(url: URL, targetSize: CGSize? = nil, scale: CGFloat = 1, cacheDecoded: Bool = true) async -> LoadedImage? {
        await load(source: Source(url), targetSize: targetSize, scale: scale, cacheDecoded: cacheDecoded)
    }

    func load(source: Source, targetSize: CGSize? = nil, scale: CGFloat = 1, cacheDecoded: Bool = true) async -> LoadedImage? {
        let key = Self.cacheKey(source, targetSize)
        if let cached = decodedImageCache.object(forKey: key)?.image {
            return LoadedImage(image: cached, intrinsicSize: intrinsicSizes[source.cacheID] ?? cached.size,
                               natural: naturalDimensions[source.cacheID] ?? NaturalDimensions())
        }
        if undecodable.contains(source.cacheID) { return nil }
        guard Self.coalesceDecodes else {
            return await fetchAndDecode(source: source, key: key, targetSize: targetSize, scale: scale, cacheDecoded: cacheDecoded)
        }
        let flightKey = (cacheDecoded ? key as String : (key as String) + "|nocache") as NSString
        if let running = inFlightDecodes[flightKey] { return await running.value }
        let task = Task { await self.fetchAndDecode(source: source, key: key, targetSize: targetSize, scale: scale, cacheDecoded: cacheDecoded) }
        inFlightDecodes[flightKey] = task
        let result = await task.value
        inFlightDecodes[flightKey] = nil
        return result
    }

    private func fetchAndDecode(source: Source, key: NSString, targetSize: CGSize?, scale: CGFloat, cacheDecoded: Bool) async -> LoadedImage? {
        let url = source.url
        guard let fetched = await loadData(source) else {
            if Self.imageDebug { print("[ImgDebug] no data for \(url.absoluteString)") }
            return nil
        }
        let data = fetched.data
        let kind = fetched.kind
        ImageTrace.mark(url.absoluteString, "bytes")
        let decodeT = CFAbsoluteTimeGetCurrent()   // perf sweep
        let decodedOrNil = Self.decodeImage(from: data, kind: kind, targetSize: targetSize, scale: scale,
                                            screenFitWithoutTarget: cacheDecoded)
        PerfTrace.count(kind == .svg ? "image.decode(svg)" : "image.decode", ms: (CFAbsoluteTimeGetCurrent() - decodeT) * 1000)
        guard let decoded = decodedOrNil else {
            if Self.imageDebug { print("[ImgDebug] decode FAILED \(url.absoluteString) type=\(fetched.mimeType ?? "-") bytes=\(data.count) target=\(String(describing: targetSize))") }
            undecodable.insert(source.cacheID)
            return nil
        }
        if Self.imageDebug { print("[ImgDebug] decoded \(url.lastPathComponent) bytes=\(data.count) -> \(decoded.size) target=\(String(describing: targetSize))") }
        ImageTrace.mark(url.absoluteString, "decoded")
        if let cg = decoded.cgImage { ImageTrace.bind(cg, url: url.absoluteString) }
        if cacheDecoded {
            decodedImageCache.setObject(PlatformImageBox(image: decoded), forKey: key,
                                        cost: DecodedImageBudget.decodedBytes > 0 ? DecodedImageBudget.cost(of: decoded) : 0)
        }
        var intrinsic = decoded.size
        #if canImport(UIKit)
        // A downsampled raster (scale < 1) keeps its natural size as its point size only
        // up to rounding (1920x1079.35 for 1920x1080): stamp the exact pixel size.
        if kind == .raster, decoded.scale < 1, let exact = Self.rasterPixelSize(data) { intrinsic = exact }
        #endif
        var natural = NaturalDimensions()
        #if canImport(UIKit)
        if kind == .svg {
            if let svgSize = Self.svgIntrinsicSize(from: data) { intrinsic = svgSize }
            if let svgNatural = Self.svgNaturalDimensions(from: data) { natural = svgNatural }
        }
        #endif
        intrinsicSizes[source.cacheID] = intrinsic
        naturalDimensions[source.cacheID] = natural
        if cacheDecoded {
            DecodedImageMemoryCache.shared.store(image: decoded, intrinsicSize: intrinsic, natural: natural, forKey: key)
        }
        return LoadedImage(image: decoded, intrinsicSize: intrinsic, natural: natural)
    }

    /// The decoded raster for `url` **if it is already in memory**, without
    /// suspending. A `nil` here means "ask `load` on a Task"; it never means the
    /// image is undecodable. See `DecodedImageMemoryCache`.
    nonisolated static func cached(url: URL, targetSize: CGSize? = nil) -> LoadedImage? {
        cached(source: Source(url), targetSize: targetSize)
    }

    nonisolated static func cached(source: Source, targetSize: CGSize? = nil) -> LoadedImage? {
        guard let hit = DecodedImageMemoryCache.shared.lookup(cacheKey(source, targetSize)) else { return nil }
        return LoadedImage(image: hit.image, intrinsicSize: hit.intrinsicSize, natural: hit.natural)
    }

    /// The bytes behind `url` and their supplied MIME type (`ResourceMIMEType.supplied`:
    /// the `Content-Type` over http(s), the extension for `file:`, the URL's own type for
    /// `data:`), coalesced across concurrent callers.
    /// `data:` URLs are decoded inline — `URLSession` can be made to handle them
    /// but only after a full round trip through the disk cache, and a
    /// `data:image/svg+xml,<svg …>` URL with raw `<`/`>`/`#` never survives
    /// `URL(string:)` in the first place (see `ImageSourceResolver.resolveURL`).
    /// Early image fetch (`ImageEarlyFetch`): the bytes into the byte + HTTP caches, and the image's natural
    /// size from its header (no pixel decode); nil = not fetched / not an image.
    func prefetchNaturalPixels(source: Source) async -> CGSize? {
        let url = source.url
        if Self.imageDebug { print("[ImgReq] early fetch \(url.absoluteString.prefix(120))") }
        guard let fetched = await loadData(source) else { return nil }
        if undecodable.contains(source.cacheID) { return nil }
        #if canImport(UIKit)
        if fetched.kind == .svg { return Self.svgIntrinsicSize(from: fetched.data) ?? CGSize(width: 300, height: 150) }
        #endif
        return Self.rasterPixelSize(fetched.data)
    }

    // MARK: Animated images (GIF / APNG / animated WebP)

    /// The frames of an animated image, decoded to at most `maxPixel` on the long side.
    struct AnimatedFrames: @unchecked Sendable {
        let frames: [CGImage]
        /// Seconds per frame (HTML / WebKit: a delay of 10 ms or less plays as 100 ms).
        let delays: [Double]
        /// Times the animation plays; 0 = forever.
        let loopCount: Int
    }

    /// `HYDRADOM_ANIMATED_IMAGES=0`: animated images show their first frame only (the old behaviour).
    nonisolated static let animatedImagesEnabled = ProcessInfo.processInfo.environment["HYDRADOM_ANIMATED_IMAGES"] != "0"
    /// Decoded bytes one animation may hold (all frames); a larger one plays its first frame only.
    nonisolated static let animatedFrameBudget: Int = {
        #if os(watchOS)
        return 2 << 20
        #else
        return 24 << 20
        #endif
    }()

    /// The animation behind `url` (the bytes the renderer already fetched), or nil for a still image.
    func animationFrames(url: URL, maxPixel: CGFloat) async -> AnimatedFrames? {
        await animationFrames(source: Source(url), maxPixel: maxPixel)
    }

    func animationFrames(source: Source, maxPixel: CGFloat) async -> AnimatedFrames? {
        guard Self.animatedImagesEnabled, let fetched = await loadData(source) else { return nil }
        let data = fetched.data as CFData
        guard let src = CGImageSourceCreateWithData(data, nil) else { return nil }
        let count = CGImageSourceGetCount(src)
        guard count > 1 else { return nil }
        var frames: [CGImage] = []
        var delays: [Double] = []
        var bytes = 0
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxPixel.rounded(.up)))
        ]
        for i in 0..<min(count, 1000) {
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, i, opts as CFDictionary) else { break }
            bytes += cg.bytesPerRow * cg.height
            if bytes > Self.animatedFrameBudget { return nil }
            frames.append(cg)
            delays.append(Self.frameDelay(src, i))
        }
        guard frames.count > 1 else { return nil }
        return AnimatedFrames(frames: frames, delays: delays, loopCount: Self.loopCount(src))
    }

    private nonisolated static func frameDelay(_ src: CGImageSource, _ i: Int) -> Double {
        let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any] ?? [:]
        func pick(_ dict: CFString, _ unclamped: CFString, _ clamped: CFString) -> Double? {
            guard let d = props[dict] as? [CFString: Any] else { return nil }
            return (d[unclamped] as? Double) ?? (d[clamped] as? Double)
        }
        let raw = pick(kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime)
            ?? pick(kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime)
            ?? pick(kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime)
            ?? 0.1
        // WebKit (ImageFrame / GIFImageReader): durations of 10 ms or less play at 100 ms.
        return raw <= 0.010 ? 0.1 : raw
    }

    private nonisolated static func loopCount(_ src: CGImageSource) -> Int {
        let props = CGImageSourceCopyProperties(src, nil) as? [CFString: Any] ?? [:]
        // A GIF without the NETSCAPE2.0 loop extension plays once (WebKit `RepetitionCountOnce`).
        if let g = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] { return (g[kCGImagePropertyGIFLoopCount] as? Int) ?? 1 }
        if let p = props[kCGImagePropertyPNGDictionary] as? [CFString: Any], let n = p[kCGImagePropertyAPNGLoopCount] as? Int { return n }
        if let w = props[kCGImagePropertyWebPDictionary] as? [CFString: Any], let n = w[kCGImagePropertyWebPLoopCount] as? Int { return n }
        return 0
    }

    private func loadData(_ source: Source) async -> FetchedImageBytes? {
        let url = source.url
        let key = source.cacheID as NSString
        if let cached = dataCache.object(forKey: key) { return cached }

        if url.scheme?.lowercased() == "data" {
            guard let bytes = Self.decodeDataURL(url.absoluteString) else { return nil }
            let fetched = FetchedImageBytes(data: bytes, mimeType: ResourceMIMEType.supplied(for: url, response: nil))
            dataCache.setObject(fetched, forKey: key, cost: bytes.count)
            return fetched
        }

        // File API §8.3.3: a `blob:` image reads the blob URL store (the bytes `URL.createObjectURL` registered,
        // with the blob's type; nil once revoked). Before this the request went to URLSession, which fails on the
        // scheme, so `<img src=blob:>`, a CSS `url(blob:)` and `img.decode()` all errored (2026-12-25).
        // `HYDRADOM_BLOB_IMAGES_LEGACY=1` = the old path.
        if url.scheme?.lowercased() == "blob", !Self.blobImagesLegacy {
            guard let entry = BlobURLStore.resolve(url) else {
                if Self.imageDebug { print("[ImgReq] FAIL blob not in store \(url.absoluteString)") }
                return nil
            }
            let fetched = FetchedImageBytes(data: entry.bytes, mimeType: entry.type.isEmpty ? nil : entry.type.lowercased())
            if Self.imageDebug { print("[ImgReq] blob type=\(entry.type) bytes=\(entry.bytes.count) \(url.absoluteString)") }
            dataCache.setObject(fetched, forKey: key, cost: entry.bytes.count)
            return fetched
        }

        if let inFlight = inFlightTasks[source] {
            return await inFlight.value
        }

        let legacy = ResourceHTTPCache.legacy
        let resourceCache = HTMLFetcher.sharedResourceCache
        let task = Task<FetchedImageBytes?, Never> { [session] in
            if let cors = source.cors {
                guard let (data, response) = try? await HTMLFetcher().fetchCORSImage(url: url, documentURL: cors.documentURL,
                    credentials: cors.credentials, referrerPolicy: cors.referrerPolicy) else { return nil }
                return FetchedImageBytes(data: data, mimeType: ResourceMIMEType.supplied(for: url, response: response))
            }
            let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 30)
            // HYDRADOM_NET_LEGACY=1: the old path, which replayed any stored response
            // regardless of freshness and stored every response by hand
            // (`no-store` included). Now the session applies HTTP caching.
            if legacy, let cachedResponse = resourceCache.cachedResponse(for: request) {
                let type = ResourceMIMEType.supplied(for: url, response: cachedResponse.response)
                if Self.imageDebug {
                    print("[ImgReq] cache type=\(type ?? "-") kind=\(ResourceMIMEType.imageKind(forSupplied: type)) bytes=\(cachedResponse.data.count) \(url.absoluteString)")
                }
                return FetchedImageBytes(data: cachedResponse.data, mimeType: type)
            }
            do {
                var (data, response) = try await ResourceHTTPCache.load(request, kind: .image, session: session)
                var type = ResourceMIMEType.supplied(for: url, response: response)
                #if os(watchOS)
                // A response stored while the image `Accept` still advertised a format this ImageIO cannot decode (AVIF
                // / WebP from a negotiating CDN): drop it and ask again with the watch's `Accept`.
                if let t = type, !ResourceMIMEType.imageTypeDecodable(t) {
                    resourceCache.removeCachedResponse(for: request)
                    (data, response) = try await ResourceHTTPCache.load(request, kind: .image, session: session,
                                                                        ignoreLocalCache: true)
                    type = ResourceMIMEType.supplied(for: url, response: response)
                }
                #endif
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    if Self.imageDebug {
                        print("[ImgReq] FAIL status=\(http.statusCode) type=\(type ?? "-") bytes=\(data.count) \(url.absoluteString)")
                    }
                    return nil
                }
                if Self.imageDebug {
                    let status = (response as? HTTPURLResponse).map { String($0.statusCode) } ?? "-"
                    print("[ImgReq] status=\(status) type=\(type ?? "-") kind=\(ResourceMIMEType.imageKind(forSupplied: type)) bytes=\(data.count) \(url.absoluteString)")
                }
                if legacy {
                    resourceCache.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
                }
                return FetchedImageBytes(data: data, mimeType: type)
            } catch {
                if Self.imageDebug { print("[ImgReq] FAIL error=\(error.localizedDescription) \(url.absoluteString)") }
                return nil
            }
        }

        inFlightTasks[source] = task
        let loaded = await task.value
        inFlightTasks.removeValue(forKey: source)
        if let loaded { dataCache.setObject(loaded, forKey: key, cost: loaded.data.count) }
        return loaded
    }

    /// `data:[<mediatype>][;base64],<data>` — both base64 and percent-encoded
    /// (or raw) text payloads, which is how inline SVG icons are written.
    static func decodeDataURL(_ raw: String) -> Data? {
        guard raw.lowercased().hasPrefix("data:") else { return nil }
        let body = raw.dropFirst("data:".count)
        guard let comma = body.firstIndex(of: ",") else { return nil }
        let meta = body[body.startIndex..<comma].lowercased()
        let payload = String(body[body.index(after: comma)...])
        if meta.contains("base64") {
            let cleaned = payload
                .replacingOccurrences(of: "\n", with: "")
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: " ", with: "+")
            return Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters])
        }
        let text = payload.removingPercentEncoding ?? payload
        return text.data(using: .utf8)
    }

    /// Clears the in-memory decoded image cache.
    func clearCache() {
        decodedImageCache.removeAllObjects()
        dataCache.removeAllObjects()
        undecodable.removeAll()
        intrinsicSizes.removeAll()
        naturalDimensions.removeAll()
        DecodedImageMemoryCache.shared.removeAll()
    }

    /// Decodes by the **computed image type** (`ResourceMIMEType.imageKind`): an SVG resource is parsed as SVG and
    /// nothing else; everything else goes through `decodeRaster`, which never decodes SVG — the bytes are never sniffed
    /// as SVG.
    private static func decodeImage(from data: Data, kind: ResourceMIMEType.ImageKind,
                                    targetSize: CGSize?, scale: CGFloat,
                                    screenFitWithoutTarget: Bool = false) -> PlatformImage? {
        #if canImport(UIKit)
        switch kind {
        case .svg: return decodeSVG(from: data, targetSize: targetSize, scale: scale)
        case .raster:
            #if !os(watchOS)
            // No box yet (an `<img>` laid out 0x0 before its natural size / aspect-ratio container settles — a news
            // site's first decode of every card): fit the screen width, never the full 4K, for page images
            // (`cacheDecoded`); canvas sources keep their full pixels. A later box gets its own decode (cache key).
            if targetSize == nil, screenFitWithoutTarget, imageDownsampleWithoutTarget,
               let down = downsampledRaster(data, fitting: CGSize(width: CGFloat(DeviceProfile.active.screenWidth), height: 0),
                                            scale: scale) { return down }
            #endif
            // A raster much larger than its box is decoded at the box's device pixels, here on the pipeline's executor
            // (watch: the 300 MB limit; phone: a news site scroll fix 2026-10-06 — a news site serves 3840x2160 WebPs
            // into ~370x208-pt cards; a lazy `UIImage(data:)` was decoded at full size (33 MB each) by Core Animation
            // on the main thread at commit: 0.5–1.9 s scroll stalls, 0.6 → 2.8 GB during a 10 s scroll. WebKit iOS
            // subsamples large images the same way).
            if let targetSize, let down = downsampledRaster(data, fitting: targetSize, scale: scale) { return down }
            return decodeRaster(data)
        }
        #elseif canImport(AppKit)
        return kind == .svg ? nil : NSImage(data: data)
        #else
        return nil
        #endif
    }

    #if canImport(UIKit)
    /// A raster image from bytes of any declared type (MIME Sniffing §8.1 image type
    /// pattern matching, as ImageIO does it for WebKit): PNG from a `.php` file or a
    /// `text/plain` response decodes; SVG markup never does. Every synchronous decode
    /// outside the pipeline (canvas `drawImage`) goes through here too.
    nonisolated static func decodeRaster(_ data: Data) -> UIImage? {
        guard ResourceMIMEType.rasterImageSource(data) != nil else { return nil }
        return UIImage(data: data)
    }
    #endif

    #if canImport(UIKit)
    /// Apple Watch (300 MB process limit): a raster painted into a box much smaller than its natural size is decoded at
    /// the box's device pixels (enough to cover it at any `object-fit`), not at full size — a page's 1024² team logos
    /// in 30-px boxes were 4 MB each and filled the page's 12 MB image budget after three. The UIImage keeps the
    /// natural size as its point size (scale = thumbnail / natural), so layout's natural-size stamps and the painter's
    /// geometry are unchanged. `HYDRADOM_WATCH_IMAGE_DOWNSAMPLE=0`
    /// = full-size decodes (A/B). Phone too since a news site scroll fix: `HYDRADOM_IMAGE_DOWNSAMPLE=0` = full-size lazy
    /// decodes on iOS (A/B); the watch keeps its own switch.
    #if os(watchOS)
    nonisolated static let watchDownsample = ProcessInfo.processInfo.environment["HYDRADOM_WATCH_IMAGE_DOWNSAMPLE"] != "0"
    #else
    nonisolated static let watchDownsample = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_DOWNSAMPLE"] != "0"
    #endif

    /// `HYDRADOM_IMAGE_DOWNSAMPLE_NO_BOX=0`: a page image decoded before it has a box is decoded at full size, as before a
    /// news site scroll fix (A/B).
    nonisolated static let imageDownsampleWithoutTarget = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_DOWNSAMPLE_NO_BOX"] != "0"

    /// The pixel size in a raster's header (no decode).
    nonisolated static func rasterPixelSize(_ data: Data) -> CGSize? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let pw = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let ph = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, pw > 0, ph > 0 else { return nil }
        return CGSize(width: pw, height: ph)
    }

    nonisolated static func downsampledRaster(_ data: Data, fitting box: CGSize, scale: CGFloat) -> UIImage? {
        // `box.height == 0`: fit the width only (watch rendering fix: an `<img>` whose box has no height
        // before its natural size is known, a CSS background — decoded at most this wide).
        guard watchDownsample, box.width > 0, box.height >= 0, scale > 0,
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let pw = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let ph = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              pw > 0, ph > 0 else { return nil }
        // EXIF orientation swaps the natural axes; leave those to the full decode.
        if let o = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue, o != 1 { return nil }
        let cover = box.height > 0 ? max(Double(box.width * scale) / pw, Double(box.height * scale) / ph)
            : Double(box.width * scale) / pw
        let maxPixel = ceil(max(pw, ph) * cover)
        guard maxPixel < max(pw, ph) * 0.75 else { return nil }   // not worth a second path
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixel),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: thumb, scale: CGFloat(Double(thumb.width) / pw), orientation: .up)
    }
    #endif

    #if canImport(UIKit)
    /// CSS Images 3 §4.1 / SVG 2 §8.2 natural dimensions of an SVG resource:
    /// both sizes (from `width`/`height`, one of them plus the `viewBox`
    /// ratio) → `hasSize`; else the `viewBox` ratio alone, or nothing. nil
    /// when the bytes are not SVG.
    static func svgNaturalDimensions(from data: Data) -> NaturalDimensions? {
        guard let node = svgRoot(from: data) else { return nil }
        let w = svgAttributeLength(node, "width")
        let h = svgAttributeLength(node, "height")
        let vb = svgViewBox(node).map { $0.width / $0.height }
        if w != nil && h != nil { return NaturalDimensions(hasSize: true, ratio: nil) }
        if (w != nil || h != nil), vb != nil { return NaturalDimensions(hasSize: true, ratio: nil) }
        return NaturalDimensions(hasSize: false, ratio: vb)
    }

    /// The intrinsic size of an SVG resource: `width`/`height` attributes first,
    /// then the `viewBox`. Returns nil when the bytes are not SVG.
    static func svgIntrinsicSize(from data: Data) -> CGSize? {
        guard let node = svgRoot(from: data) else { return nil }
        return intrinsicSize(of: node)
    }

    /// Parses SVG bytes into the `<svg>` element, or nil if they are not SVG.
    private static func svgRoot(from data: Data) -> HNode? {
        defer { if imageDebug { print("[ImgDebug] svgRoot attempted, bytes=\(data.count)") } }
        guard data.count > 4, data.count < 4_000_000 else { return nil }
        // Cheap sniff before paying for a parse: SVG is XML text.
        let head = String(decoding: data.prefix(512), as: UTF8.self)
        guard head.contains("<svg") || (head.contains("<?xml") && head.contains("svg")) else { return nil }
        guard let markup = String(data: data, encoding: .utf8), markup.contains("<svg") else { return nil }

        // A tree of its own, kept alive by `svgTrees` for as long as the node is used (the caller reads it at once).
        let tree = JustLiveTree()
        let document = HNode(tree: tree, id: tree.parseDocument(markup, scriptingEnabled: false))
        svgTreeKeepAlive(tree)
        var stack: [HNode] = [document]
        while let node = stack.popLast() {
            if node.nodeType == .element, node.tagName?.lowercased() == "svg" { return node }
            stack.append(contentsOf: node.flatTreeChildren)
        }
        return nil
    }

    /// The last few SVG trees parsed for sizing: an `HNode` keeps nothing alive, so its tree is held here.
    private static let svgTrees = OSAllocatedUnfairLock<[JustLiveTree]>(initialState: [])
    private static func svgTreeKeepAlive(_ tree: JustLiveTree) {
        svgTrees.withLock { $0.append(tree); if $0.count > 8 { $0.removeFirst($0.count - 8) } }
    }

    private static func svgAttributeLength(_ node: HNode, _ name: String) -> CGFloat? {
        guard let raw = node.attributes[name] ?? node.attributes[name.lowercased()] else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespaces).lowercased()
        for unit in ["px", "pt", "in", "cm", "mm", "pc"] where trimmed.hasSuffix(unit) {
            trimmed = String(trimmed.dropLast(unit.count))
            break
        }
        guard let value = Double(trimmed), value > 0 else { return nil }
        return CGFloat(value)
    }

    /// The spec parser applies the foreign-content attribute case-fixup table, so
    /// `viewBox` now arrives camel-cased. The lowercase fallback is kept for DOM
    /// built by other paths (`innerHTML` fragments from before the bump, XHR-parsed
    /// SVG, JS `setAttribute("viewbox", …)`) — it costs one dictionary miss.
    private static func svgViewBox(_ node: HNode) -> CGSize? {
        guard let raw = node.attributes["viewBox"] ?? node.attributes["viewbox"] else { return nil }
        let parts = raw.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
        guard parts.count == 4, parts[2] > 0, parts[3] > 0 else { return nil }
        return CGSize(width: parts[2], height: parts[3])
    }

    private static func intrinsicSize(of svgNode: HNode) -> CGSize {
        var size = CGSize(
            width: svgAttributeLength(svgNode, "width") ?? 0,
            height: svgAttributeLength(svgNode, "height") ?? 0
        )
        let viewBox = svgViewBox(svgNode)
        if let viewBox {
            // A single declared axis + a view box gives the other axis through
            // the intrinsic ratio (CSS Images §4.2).
            if size.width <= 0 && size.height > 0 {
                size.width = size.height * (viewBox.width / viewBox.height)
            } else if size.height <= 0 && size.width > 0 {
                size.height = size.width * (viewBox.height / viewBox.width)
            } else if size.width <= 0 && size.height <= 0 {
                size = viewBox
            }
        }
        if size.width <= 0 { size.width = 24 }
        if size.height <= 0 { size.height = 24 }
        return CGSize(width: min(size.width, 2048), height: min(size.height, 2048))
    }

    /// Rasterises an SVG *resource* (`<img src="logo.svg">`, `background-image:
    /// url(arrow.svg)`) with the engine's own Core Graphics SVG renderer.
    ///
    /// `UIImage(data:)` cannot decode SVG at all, so every SVG asset silently failed to paint — that is the Y logo and
    /// all 30 vote arrows on a table-layout site front page, and most icon sets on the modern web.
    ///
    /// `targetSize` is the CSS box the image will be painted into: an SVG is
    /// resolution independent, so it is rasterised at the size it will be shown
    /// at (times the screen scale) rather than at its intrinsic size and then
    /// resampled.
    private static func decodeSVG(from data: Data, targetSize: CGSize?, scale: CGFloat) -> UIImage? {
        guard let svgNode = svgRoot(from: data) else { return nil }
        let intrinsic = intrinsicSize(of: svgNode)

        var size = intrinsic
        if let targetSize, targetSize.width > 0.5, targetSize.height > 0.5 {
            size = CGSize(width: min(targetSize.width, 2048), height: min(targetSize.height, 2048))
        }

        let rasterScale = max(1, min(scale, 4))
        guard let cg = SVGCoreGraphicsRenderer.render(svgNode: svgNode, size: size, scale: rasterScale) else {
            return nil
        }
        // Report the *intrinsic* size through `UIImage.size` when the caller had
        // no box yet, so `noteImageDecoded` stamps the right __intrinsicWidth.
        return UIImage(cgImage: cg, scale: rasterScale, orientation: .up)
    }
    #endif
}

/// One image's way to the screen, stage by stage (2026-10-21, a social site photos "30 s"): every stage of the pipeline
/// stamps the image's URL here (ms since launch), and the page report prints the last images' timelines;
/// `HYDRADOM_IMAGE_TRACE=1` also prints each stamp as `[ImgTrace]`. Stages: early (page added it, early fetch queued),
/// earlyDone (bytes cached), request (the paint build asked), queued, start (load task began), bytes, decoded, landed
/// (main has the bitmap), patched (in the shown list), upload (GPU texture ready), drawn (first frame that drew it).
nonisolated enum ImageTrace {
    static let enabled = true
    static let printing = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_TRACE"] == "1"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stamps: [String: [(String, Double)]] = [:]
    nonisolated(unsafe) private static var order: [String] = []
    nonisolated(unsafe) private static var urlByImage: [ObjectIdentifier: String] = [:]
    private static let t0 = CFAbsoluteTimeGetCurrent()

    static func mark(_ url: String, _ stage: String) {
        let t = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        lock.lock()
        if stamps[url] == nil {
            order.append(url)
            if order.count > 400 { let old = order.removeFirst(); stamps[old] = nil }
        }
        if stamps[url]?.contains(where: { $0.0 == stage }) != true || stage == "landed" || stage == "patched" {
            stamps[url, default: []].append((stage, t))
        }
        lock.unlock()
        if printing { print(String(format: "[ImgTrace] +%.0f %@ %@", t, stage, String(url.suffix(60)))) }
    }

    /// The CGImage a URL decoded to (the GPU stages only know the image).
    static func bind(_ image: AnyObject, url: String) {
        lock.lock(); urlByImage[ObjectIdentifier(image)] = url; if urlByImage.count > 2000 { urlByImage.removeAll() }; lock.unlock()
    }

    static func mark(image: AnyObject, _ stage: String) {
        lock.lock(); let url = urlByImage[ObjectIdentifier(image)]; lock.unlock()
        if let url { mark(url, stage) }
    }

    /// Page report: the last `count` images, each stage as ms after its first stamp.
    static func reportLines(count: Int = 25) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return order.suffix(count).map { url in
            let s = stamps[url] ?? []
            let base = s.first?.1 ?? 0
            let parts = s.map { "\($0.0)+\(Int($0.1 - base))" }.joined(separator: " ")
            return "  @\(Int(base))ms \(parts)  \(url.suffix(70))"
        }
    }
}
