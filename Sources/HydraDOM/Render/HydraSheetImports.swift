#if !os(watchOS)
import Foundation

// MARK: - HydraSheetImports: `@import` for the HydraDOM package's page loader (2026-12-22)
//
// `HydraPage` fetches every sheet a document's sheets `@import` (CSS Cascade 5 §2.1: `@import url(…)` / `@import "…"`,
// before any other rule), up to `maxDepth` levels, in parallel per level; `HydraStaticPage.cascade` then places each
// imported sheet just before the rules of the sheet that imports it, in import order (cycles and repeats are
// dropped). Every imported sheet is fetched; whether it applies is decided at each cascade from its media list
// (`mediaMatches`, the browser's MQ4 evaluator; `layer()` / `supports()` are stripped, not evaluated), so a resize
// re-evaluates it. Same media rule for `<link media>` / `<style media>` (2026-12-23).
// `HYDRADOM_PAGE_IMPORTS=0` = imports not followed; `HYDRADOM_PAGE_MEDIA_LEGACY=1` = only `print` is evaluated.
nonisolated enum HydraSheetImports {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_IMPORTS"] != "0"
    static let maxDepth = 4

    private static let regex = try? NSRegularExpression(
        pattern: #"@import\s+(?:url\(\s*['"]?([^'")]+?)['"]?\s*\)|['"]([^'"]+)['"])([^;]*);"#, options: [.caseInsensitive])

    static let mediaLegacy = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_MEDIA_LEGACY"] == "1"

    /// Whether a media list (a `media` attribute or an `@import` condition) matches `viewport`. Empty and `all` match;
    /// a list that does not parse matches (as the browser's `collectParserStylesheets`).
    static func mediaMatches(_ media: String?, viewport: CSSViewport) -> Bool {
        var text = (media ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if mediaLegacy { return text.lowercased() != "print" }
        for name in ["layer", "supports"] {
            while let r = text.range(of: name + "(", options: .caseInsensitive) {
                var depth = 1, i = r.upperBound
                while i < text.endIndex, depth > 0 {
                    if text[i] == "(" { depth += 1 } else if text[i] == ")" { depth -= 1 }
                    i = text.index(after: i)
                }
                text.removeSubrange(r.lowerBound..<i)
            }
        }
        text = text.split(whereSeparator: \.isWhitespace).filter { $0.lowercased() != "layer" }.joined(separator: " ")
        guard !text.isEmpty, text.lowercased() != "all" else { return true }
        let queries = CSSParser.parseMediaQueryList(text)
        return queries.isEmpty || queries.contains { $0.matches(viewport) }
    }

    /// `HYDRADOM_IMPORT_SCAN_LEGACY=1`: Foundation's case-insensitive `range(of:)` (old). It folded every character of
    /// every sheet each time the sheet list was rebuilt (a retail site: a third of a render's time in it).
    nonisolated static let importScanLegacy = ProcessInfo.processInfo.environment["HYDRADOM_IMPORT_SCAN_LEGACY"] == "1"
    /// Whether `css` holds `@import` in any ASCII case (a byte scan).
    static func mayImport(_ css: String) -> Bool {
        if importScanLegacy { return css.range(of: "@import", options: .caseInsensitive) != nil }
        let word: [UInt8] = Array("import".utf8)
        var copy = css
        return copy.withUTF8 { b -> Bool in
            let n = b.count
            var i = 0
            while i + 6 < n {
                if b[i] == 0x40 {   // '@'
                    var k = 0
                    while k < 6, b[i + 1 + k] | 0x20 == word[k] { k += 1 }
                    if k == 6 { return true }
                }
                i += 1
            }
            return false
        }
    }

    /// The sheets `css` imports, resolved against `base`, in order, with each import's condition text.
    static func importsWithMedia(in css: String, base: URL) -> [(url: URL, media: String)] {
        guard enabled, mayImport(css), let regex else { return [] }
        let ns = css as NSString
        var out: [(url: URL, media: String)] = []
        for m in regex.matches(in: css, range: NSRange(location: 0, length: ns.length)) {
            var raw: String?
            if m.range(at: 1).location != NSNotFound { raw = ns.substring(with: m.range(at: 1)) }
            if raw?.isEmpty ?? true, m.range(at: 2).location != NSNotFound { raw = ns.substring(with: m.range(at: 2)) }
            let condition = m.range(at: 3).location != NSNotFound
                ? ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespaces) : ""
            guard let r = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty,
                  let u = URL(string: r, relativeTo: base)?.absoluteURL else { continue }
            out.append((u, condition))
        }
        return out
    }

    /// The sheets `css` imports, whatever their media (fetching does not depend on the viewport).
    static func imports(in css: String, base: URL) -> [URL] { importsWithMedia(in: css, base: base).map(\.url) }

    /// Fetches every sheet reachable by `@import` from `roots` (text + the URL it resolves against).
    /// `allowing`: a stream page's network policy (nil = every URL); a refused `@import` is skipped (not requested,
    /// its rules absent), as Safari for a blocked sheet.
    static func fetchAll(roots: [(text: String, base: URL)], fetcher: HTMLFetcher,
                         userAgent: String, allowing: (@Sendable (URL) -> Bool)? = nil) async -> [URL: String] {
        var fetched: [URL: String] = [:]
        var seen = Set<URL>()
        var level = roots.flatMap { imports(in: $0.text, base: $0.base) }.filter { seen.insert($0).inserted }
        var depth = 0
        while !level.isEmpty, depth < maxDepth {
            if let allowing { level = level.filter { allowed($0, allowing) } }
            if level.isEmpty { break }
            let got = await withTaskGroup(of: (URL, String?).self) { group in
                for u in level { group.addTask { (u, try? await fetcher.fetchStylesheet(url: u, userAgent: userAgent)) } }
                var out: [URL: String] = [:]
                for await (u, text) in group { if let text { out[u] = text } }
                return out
            }
            fetched.merge(got) { a, _ in a }
            level = got.flatMap { imports(in: $0.value, base: $0.key) }.filter { seen.insert($0).inserted }
            depth += 1
        }
        return fetched
    }

    static func allowed(_ url: URL, _ allowing: (URL) -> Bool) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !allowing(url) else { return true }
        if ProcessInfo.processInfo.environment["HYDRADOM_NONBROWSING_FEATURES_DEBUG"] == "1" {
            print("[EveryPage] @import: network policy refused \(url.host ?? "?")")
        }
        return false
    }
}
#endif
