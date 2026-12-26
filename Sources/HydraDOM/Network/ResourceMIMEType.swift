import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The MIME type a fetched resource carries, and the **computed image type** every image load uses.
///
/// MIME Sniffing §5.1 "supplied MIME type", as WebKit computes it:
///   * http(s) — the response's `Content-Type` (`URLResponse.mimeType`, the essence);
///   * `file:` — the file-name extension (WebKit's `MIMETypeRegistry`: a file has no header,
///     so `icon.svg` is `image/svg+xml` and the same bytes as `icon.php` are not);
///   * `data:` — the URL's own media type (Fetch §4.2 data: URL processor; none → `text/plain`).
///
/// HTML §4.8.4.3 + MIME Sniffing §8.2 "rules for sniffing images specifically": an image is
/// SVG **only** when that type is `image/svg+xml`. §8.1 "image type pattern matching" (ICO/CUR,
/// BMP, GIF, WebP, PNG, JPEG — WebKit hands every non-SVG image to ImageIO, which also sniffs
/// AVIF/HEIC/TIFF/JXL) never matches SVG. So a raster decodes whatever it was declared as (a
/// `.php` file or a `text/plain` response carrying PNG bytes still paints), and SVG bytes without
/// the SVG type are a **failed** image: `<img>` fires `error` and shows its alt / broken box, a
/// `mask-image` layer is transparent black, a `background-image` layer is skipped.
nonisolated enum ResourceMIMEType {
    static let svg = "image/svg+xml"

    /// What the image decoder does with a resource.
    enum ImageKind: Sendable, Equatable {
        /// Parsed and rasterised as an SVG document (and nothing else).
        case svg
        /// Decoded by ImageIO's byte sniffing, restricted to raster formats.
        case raster
    }

    /// The computed image type of a resource whose supplied MIME type is `mimeType`.
    static func imageKind(forSupplied mimeType: String?) -> ImageKind {
        essence(mimeType) == svg ? .svg : .raster
    }

    /// The computed image type of `url` (and its response, when there was one).
    static func imageKind(for url: URL, response: URLResponse? = nil) -> ImageKind {
        imageKind(forSupplied: supplied(for: url, response: response))
    }

    /// The supplied MIME type's essence (`type/subtype`, lower-cased), nil when unknown.
    static func supplied(for url: URL, response: URLResponse?) -> String? {
        switch url.scheme?.lowercased() {
        case "data":
            return ofDataURL(url.absoluteString)
        case "file":
            return forFileExtension(url.pathExtension)
        default:
            if let type = essence(response?.mimeType) { return type }
            return nil
        }
    }

    /// Fetch §4.2: the media type before the first `,` of a `data:` URL, parameters dropped;
    /// an empty or unparsable one is `text/plain`.
    static func ofDataURL(_ raw: String) -> String {
        guard raw.lowercased().hasPrefix("data:") else { return "text/plain" }
        let body = raw.dropFirst("data:".count)
        let head = body.firstIndex(of: ",").map { body[body.startIndex..<$0] } ?? body
        let type = head.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return essence(type) ?? "text/plain"
    }

    /// WebKit's extension → MIME mapping for `file:` resources (`MIMETypeRegistry::
    /// mimeTypeForExtension`, backed by the platform's UTType registry).
    static func forFileExtension(_ ext: String) -> String? {
        let e = ext.lowercased()
        if e.isEmpty { return nil }
        if e == "svg" || e == "svgz" { return svg }
        return essence(UTType(filenameExtension: e)?.preferredMIMEType)
    }

    /// `type/subtype` of a MIME type string, lower-cased; nil when it is not one.
    static func essence(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let t = raw.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        let parts = t.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return t
    }

    /// Probed by decoding a 1x1 sample of each format once (the type list `CGImageSourceCopyTypeIdentifiers` reports is
    /// not proof of a decoder). Consumers apply it on watchOS only: `BrowserRequestHeaders.webKitAccept` (image) and
    /// `ImageSourceResolver.supportsImageType` (`<source type>`).
    static let negotiableImageTypesDecodable: [String: Bool] = {
        // Tiny valid samples (base64; each decodes with macOS / iOS ImageIO).
        let samples: [String: String] = [
            "image/webp": "UklGRiQAAABXRUJQVlA4IBgAAAAwAQCdASoBAAEAAwA0JaQAA3AA/vuUAAA=",
            "image/avif": "AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUIAAADybWV0YQAAAAAAAAAoaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAGxpYmF2aWYAAAAADnBpdG0AAAAAAAEAAAAeaWxvYwAAAABEAAABAAEAAAABAAABGgAAAB0AAAAoaWluZgAAAAAAAQAAABppbmZlAgAAAAABAABhdjAxQ29sb3IAAAAAamlwcnAAAABLaXBjbwAAABRpc3BlAAAAAAAAAAIAAAACAAAAEHBpeGkAAAAAAwgICAAAAAxhdjFDgQ0MAAAAABNjb2xybmNseAACAAIAAYAAAAAXaXBtYQAAAAAAAAABAAEEAQKDBAAAACVtZGF0EgAKCBgANogQEAwgMg8f8D///8WfhwB8+ErK42A=",
            "image/jxl": "/woAkAEAE4gCAMAAtAA=",
        ]
        var out: [String: Bool] = [:]
        for (type, b64) in samples {
            guard let data = Data(base64Encoded: b64), let src = CGImageSourceCreateWithData(data as CFData, nil) else {
                out[type] = false
                continue
            }
            out[type] = CGImageSourceCreateImageAtIndex(src, 0, nil) != nil
        }
        return out
    }()

    /// False for a negotiated format (`negotiableImageTypesDecodable`) this device cannot decode.
    static func imageTypeDecodable(_ mimeType: String) -> Bool {
        negotiableImageTypesDecodable[mimeType.lowercased()] ?? true
    }

    /// An ImageIO source for raster bytes: ImageIO's own sniffing (the formats WebKit iOS
    /// decodes), never an SVG document, whatever the platform's ImageIO would accept.
    static func rasterImageSource(_ data: Data) -> CGImageSource? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String? else { return nil }
        if type.lowercased().contains("svg") { return nil }
        return source
    }
}
