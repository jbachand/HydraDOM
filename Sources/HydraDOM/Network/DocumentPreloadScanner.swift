import Foundation

// MARK: - Preload scanner (TTFB / first-paint work, 2026-10-16)
//
// WebKit's `HTMLPreloadScanner` in miniature: while the document is still downloading, a cheap pass
// over the bytes received so far finds the subresources the parser will ask for — stylesheets
// (render-blocking: the first paint waits for them), scripts, `rel=preload`/`modulepreload` — and
// starts their requests at once, so they come back while the rest of the HTML arrives and is parsed.
// Before, nothing was requested until the whole document had been downloaded *and* parsed.
//
// The requests go through the same entry points the loaders use later (`HTMLFetcher.fetchStylesheet`
// → `StylesheetFetchCoalescer`, `HTMLFetcher.fetchScript` → `ScriptFetchCoalescer`), so the real request
// joins the one in flight or takes its result; nothing is fetched twice. Request headers
// (Referer, Sec-Fetch-*) are the new document's: `BrowserRequestContext.beginStreamingDocument`
// runs before the first hint is acted on, and every `<meta name=referrer>` the scanner meets updates
// the policy before the hints after it (WebKit's scanner does the same).
//
// What it skips, like WebKit's: comments, raw-text / RCDATA elements (`script`, `style`, `textarea`,
// `title`, `noscript` — scripting is on —, `xmp`, `iframe`, `noembed`, `noframes`), `template`
// contents, `nomodule` scripts, scripts of a non-JavaScript type, alternate / disabled sheets.
// `HYDRADOM_PRELOAD_SCANNER=0` = off (A/B).

nonisolated struct DocumentPreloadScanner {
    enum Hint: Equatable, Sendable {
        case stylesheet(URL)
        /// `<link rel=preload as=style>`: a sheet the page will use later (not render-blocking).
        case preloadStyle(URL)
        case script(URL, module: Bool)
        case metaReferrer(String)
    }

    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_PRELOAD_SCANNER"] != "0"

    private(set) var baseURL: URL
    private var baseSet = false
    private var pos = 0
    private var inComment = false
    /// Inside a raw-text element: the lowercased end-tag prefix to look for ("</script").
    private var rawTextEnd: [UInt8]?
    private var seen = Set<URL>()
    private(set) var hintCount = 0
    /// Never scan past this (a pathological document).
    static let maxBytes = 4 * 1024 * 1024
    static let maxHints = 400

    init(documentURL: URL) { baseURL = documentURL }

    /// Scans `bytes[pos...]` (everything received so far); a tag cut off at the end of the buffer is
    /// scanned again on the next call. `final`: the body is complete.
    mutating func scan(_ bytes: [UInt8], final: Bool) -> [Hint] {
        var out: [Hint] = []
        let end = min(bytes.count, Self.maxBytes)
        bytes.withUnsafeBufferPointer { buf in
            while pos < end, hintCount < Self.maxHints {
                if inComment {
                    guard let i = find(buf, [0x2D, 0x2D, 0x3E], from: pos, end: end) else {   // "-->"
                        pos = final ? end : max(pos, end - 2); return
                    }
                    inComment = false; pos = i + 3; continue
                }
                if let close = rawTextEnd {
                    guard let i = findCaseInsensitive(buf, close, from: pos, end: end) else {
                        pos = final ? end : max(pos, end - close.count); return
                    }
                    rawTextEnd = nil; pos = i + close.count; continue
                }
                guard let lt = find(buf, [0x3C], from: pos, end: end) else { pos = end; return }   // "<"
                pos = lt
                guard lt + 1 < end else { if final { pos = end }; return }
                let c = buf[lt + 1]
                if c == 0x21 {   // "<!"
                    if lt + 3 < end, buf[lt + 2] == 0x2D, buf[lt + 3] == 0x2D { inComment = true; pos = lt + 4; continue }
                    if lt + 3 >= end && !final { return }
                    guard let gt = find(buf, [0x3E], from: lt + 2, end: end) else { if final { pos = end }; return }
                    pos = gt + 1; continue
                }
                if c == 0x2F || c == 0x3F {   // "</", "<?": skip to ">"
                    guard let gt = find(buf, [0x3E], from: lt + 2, end: end) else { if final { pos = end }; return }
                    pos = gt + 1; continue
                }
                guard isASCIILetter(c) else { pos = lt + 1; continue }
                guard let tag = parseTag(buf, at: lt, end: end) else {
                    if final { pos = end }   // a tag cut off by the end of the buffer: wait for more bytes
                    return
                }
                pos = tag.end
                handle(tag, into: &out)
            }
        }
        return out
    }

    // MARK: Tags

    private struct Tag {
        var name: String
        var attributes: [String: String]
        var end: Int
    }

    private static let rawTextElements: Set<String> = ["script", "style", "textarea", "title", "noscript", "xmp",
                                                       "iframe", "noembed", "noframes", "template", "plaintext"]
    private static let javaScriptTypes: Set<String> = [
        "", "text/javascript", "application/javascript", "application/ecmascript", "application/x-ecmascript",
        "application/x-javascript", "text/ecmascript", "text/javascript1.0", "text/javascript1.1",
        "text/javascript1.2", "text/javascript1.3", "text/javascript1.4", "text/javascript1.5", "text/jscript",
        "text/livescript", "text/x-ecmascript", "text/x-javascript", "module"]

    private mutating func handle(_ tag: Tag, into out: inout [Hint]) {
        let a = tag.attributes
        switch tag.name {
        case "base":
            if !baseSet, let href = a["href"], let u = resolve(href) { baseURL = u; baseSet = true }
        case "meta":
            if a["name"]?.lowercased() == "referrer", let content = a["content"] { out.append(.metaReferrer(content)) }
        case "link":
            guard let href = a["href"], let url = resolve(href) else { break }
            let rel = Set((a["rel"] ?? "").lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }).map(String.init))
            if rel.contains("stylesheet") {
                if !rel.contains("alternate"), a["disabled"] == nil { add(.stylesheet(url), url, &out) }
            } else if rel.contains("modulepreload") {
                add(.script(url, module: true), url, &out)
            } else if rel.contains("preload") {
                switch a["as"]?.lowercased() {
                case "style": add(.preloadStyle(url), url, &out)
                case "script": add(.script(url, module: false), url, &out)
                default: break
                }
            }
        case "script":
            if let src = a["src"], a["nomodule"] == nil,
               Self.javaScriptTypes.contains((a["type"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()),
               let url = resolve(src) {
                add(.script(url, module: a["type"]?.trimmingCharacters(in: .whitespaces).lowercased() == "module"), url, &out)
            }
        default:
            break
        }
        if Self.rawTextElements.contains(tag.name) { rawTextEnd = Array("</\(tag.name)".utf8) }
    }

    private mutating func add(_ hint: Hint, _ url: URL, _ out: inout [Hint]) {
        guard seen.insert(url).inserted else { return }
        hintCount += 1
        out.append(hint)
    }

    private func resolve(_ raw: String) -> URL? {
        let s = Self.decodeEntities(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !s.isEmpty, let u = URL(string: s, relativeTo: baseURL)?.absoluteURL,
              let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return u
    }

    private static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&#38;", with: "&")
            .replacingOccurrences(of: "&#x26;", with: "&")
    }

    /// `<name attr=value …>` starting at `lt`; nil when the tag runs past `end`.
    private func parseTag(_ b: UnsafeBufferPointer<UInt8>, at lt: Int, end: Int) -> Tag? {
        var i = lt + 1
        var nameBytes: [UInt8] = []
        while i < end, !isSpace(b[i]), b[i] != 0x3E, b[i] != 0x2F { nameBytes.append(lower(b[i])); i += 1 }
        guard i < end else { return nil }
        let name = String(decoding: nameBytes, as: UTF8.self)
        let wanted = name == "link" || name == "script" || name == "base" || name == "meta"
        var attrs: [String: String] = [:]
        while i < end {
            while i < end, isSpace(b[i]) || b[i] == 0x2F { i += 1 }
            guard i < end else { return nil }
            if b[i] == 0x3E { return Tag(name: name, attributes: attrs, end: i + 1) }
            var an: [UInt8] = []
            while i < end, !isSpace(b[i]), b[i] != 0x3E, b[i] != 0x3D, !(b[i] == 0x2F && an.count > 0) {
                an.append(lower(b[i])); i += 1
            }
            while i < end, isSpace(b[i]) { i += 1 }
            guard i < end else { return nil }
            var value = ""
            if b[i] == 0x3D {
                i += 1
                while i < end, isSpace(b[i]) { i += 1 }
                guard i < end else { return nil }
                let q = b[i]
                if q == 0x22 || q == 0x27 {
                    guard let close = find(b, [q], from: i + 1, end: end) else { return nil }
                    if wanted { value = String(decoding: UnsafeBufferPointer(rebasing: b[(i + 1)..<close]), as: UTF8.self) }
                    i = close + 1
                } else {
                    let s = i
                    while i < end, !isSpace(b[i]), b[i] != 0x3E { i += 1 }
                    guard i < end else { return nil }
                    if wanted { value = String(decoding: UnsafeBufferPointer(rebasing: b[s..<i]), as: UTF8.self) }
                }
            }
            if wanted, !an.isEmpty {
                let key = String(decoding: an, as: UTF8.self)
                if attrs[key] == nil { attrs[key] = value }   // the first of duplicate attributes wins (HTML)
            }
        }
        return nil
    }

    // MARK: Bytes

    @inline(__always) private func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0C || c == 0x0D }
    @inline(__always) private func isASCIILetter(_ c: UInt8) -> Bool { (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7A }
    @inline(__always) private func lower(_ c: UInt8) -> UInt8 { c >= 0x41 && c <= 0x5A ? c | 0x20 : c }

    private func find(_ b: UnsafeBufferPointer<UInt8>, _ needle: [UInt8], from: Int, end: Int) -> Int? {
        guard let first = needle.first, from < end else { return nil }
        var i = from
        while i <= end - needle.count {
            if b[i] == first {
                var k = 1
                while k < needle.count, b[i + k] == needle[k] { k += 1 }
                if k == needle.count { return i }
            }
            i += 1
        }
        return nil
    }

    private func findCaseInsensitive(_ b: UnsafeBufferPointer<UInt8>, _ needle: [UInt8], from: Int, end: Int) -> Int? {
        guard from < end else { return nil }
        var i = from
        while i <= end - needle.count {
            if b[i] == 0x3C {
                var k = 1
                while k < needle.count, lower(b[i + k]) == needle[k] { k += 1 }
                if k == needle.count { return i }
            }
            i += 1
        }
        return nil
    }
}

// MARK: - Acting on the hints

/// One document's scanner + the requests it started. Thread-safe: `HTMLFetcher` feeds it from the
/// response stream (off the main thread).
nonisolated final class DocumentPreloader: @unchecked Sendable {
    private let lock = NSLock()
    private var scanner: DocumentPreloadScanner
    private var metaReferrers: [String] = []
    private var documentURL: URL
    private let fetcher: HTMLFetcher
    private let userAgent: String
    private var begun = false
    /// A 2xx document response arrived (an error page's subresources are not preloaded).
    private var active = false
    private(set) var started: [String] = []
    private let t0 = CFAbsoluteTimeGetCurrent()

    /// False: render-blocking stylesheets only — no scripts, no `rel=preload as=style` (the watch: anything else shared
    /// its link with the sheet its first paint waits for; a retail site's sheet 116 → 400 ms).
    private let scripts: Bool

    init(documentURL: URL, fetcher: HTMLFetcher, userAgent: String, scripts: Bool = true) {
        self.documentURL = documentURL
        self.scripts = scripts
        scanner = DocumentPreloadScanner(documentURL: documentURL)
        self.fetcher = fetcher
        self.userAgent = userAgent
    }

    /// The response headers arrived: the final URL (after redirects) is the base and the client.
    func responseArrived(finalURL: URL) {
        lock.lock()
        documentURL = finalURL
        scanner = DocumentPreloadScanner(documentURL: finalURL)
        active = true
        lock.unlock()
    }

    func feed(_ bytes: [UInt8], final: Bool) {
        lock.lock()
        guard active else { lock.unlock(); return }
        let hints = scanner.scan(bytes, final: final)
        lock.unlock()
        guard !hints.isEmpty else { return }
        for hint in hints { act(on: hint) }
    }

    private func act(on hint: DocumentPreloadScanner.Hint) {
        lock.lock()
        if !begun || { if case .metaReferrer = hint { return true }; return false }() {
            if case .metaReferrer(let c) = hint { metaReferrers.append(c) }
            begun = true
            BrowserRequestContext.beginStreamingDocument(url: documentURL, metaContents: metaReferrers, userAgent: userAgent)
        }
        lock.unlock()
        let fetcher = self.fetcher, ua = userAgent
        switch hint {
        case .metaReferrer:
            return
        case .stylesheet(let url):
            note("css " + url.lastPathComponent)
            Task.detached(priority: .userInitiated) { _ = try? await fetcher.fetchStylesheet(url: url, userAgent: ua) }
        case .preloadStyle(let url):
            guard scripts else { return }   // the watch: only what blocks its first paint
            note("preload-css " + url.lastPathComponent)
            Task.detached(priority: .utility) { _ = try? await fetcher.fetchStylesheet(url: url, userAgent: ua) }
        case .script(let url, let module):
            guard scripts else { return }
            note((module ? "module " : "js ") + url.lastPathComponent)
            Task.detached(priority: .userInitiated) { await fetcher.prefetchScript(url: url, userAgent: ua, module: module) }
        }
    }

    private func note(_ what: String) {
        lock.lock(); started.append(what); let n = started.count; lock.unlock()
        if n <= 40 { LoadTimingLog.mark("preload " + what) }
    }
}
