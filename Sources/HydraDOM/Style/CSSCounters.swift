import Foundation
import CoreGraphics
import ImageIO

// MARK: - Generated content values, counters and quotes
//
// The `content` property of a `::before` / `::after` box is a *list* (CSS 2.2
// §12.2, Generated Content 3 §1): strings, `attr()`, `counter()` / `counters()`, the four quote keywords and images,
// concatenated. Strings and `attr()` are known the moment the origin element is styled; counters and quotes are not —
// they depend on every element before the box in document order — so they are filled in by `CSSGeneratedContentPass`,
// one tree walk that runs after style resolution (full and incremental alike, so a DOM mutation that inserts a list
// item renumbers everything after it).

/// One component of a `content` list.
nonisolated public enum CSSContentItem: Hashable, Sendable {
    case string(String)
    /// `attr(name)`: the origin element's attribute (lower-cased name), `""` if absent.
    case attr(String)
    /// `counter(name, style)`.
    case counter(name: String, style: String)
    /// `counters(name, separator, style)`.
    case counters(name: String, separator: String, style: String)
    case openQuote, closeQuote, noOpenQuote, noCloseQuote
    /// `url(...)`: a replaced inline box showing the image.
    case image(String)

    /// Needs the document-order pass (counters or quote depth).
    var needsDocumentOrder: Bool {
        switch self {
        case .counter, .counters, .openQuote, .closeQuote, .noOpenQuote, .noCloseQuote: return true
        default: return false
        }
    }
}

/// The computed value of `content`.
nonisolated public enum CSSContentValue: Hashable, Sendable {
    /// `normal` — on `::before`/`::after` it computes to `none`.
    case normal
    case none
    case items([CSSContentItem])
}

/// One `<counter-name> <integer>?` entry of `counter-reset` / `counter-increment`
/// / `counter-set` (Lists 3 §4.1-4.3). `reversed(name)` only in `counter-reset`.
nonisolated public struct CSSCounterDirective: Hashable, Sendable {
    public let name: String
    /// `nil` = the property's default (reset/set 0, increment 1; for a reversed
    /// reset: computed from the increments in scope).
    public let value: Int?
    public let reversed: Bool
}

/// `quotes` (Generated Content 3 §3.1): `auto`, `none`, or open/close pairs.
nonisolated public enum CSSQuotes: Hashable, Sendable {
    case auto
    case none
    /// Flattened pairs: open1, close1, open2, close2, …
    case pairs([String])

    /// The English pairs, “ ” then ‘ ’ (HTML §15.3.3 `:lang(en)`).
    static let autoPairs = ["\u{201C}", "\u{201D}", "\u{2018}", "\u{2019}"]

    // `quotes: auto` (Generated Content 3 §3.1, HTML §15.3.3 `q` quote table) picks the pairs from the content language
    // of the element. WebKit (`RenderQuote::computeText`, measured as the reference) looks the element's locale — its
    // `lang`, inherited — up in the HTML quote table and, when there is no `lang` or no entry (e.g. `no`: only
    // `nb`/`nn` are listed), draws the **straight** quotes `"` then `'`.
    static let straightPairs = ["\"", "\"", "'", "'"]

    /// The `auto` pairs for a content language (`nil`/empty: none).
    static func autoPairs(forLanguage language: String?) -> [String] {
        guard let key = quoteTableKey(language) else { return straightPairs }
        return quoteTable[key].map { $0.map { String(Character(Unicode.Scalar($0)!)) } } ?? straightPairs
    }

    /// WebKit's `quotesForLanguage` lookup: the tag lowercased (any character
    /// other than a-z and `-` means no match); an exact entry wins, then the
    /// primary subtag combined with each later subtag in turn (`de-Latn-CH` →
    /// `de-ch`, `zh-Hant-TW` → `zh-hant`; a one-letter singleton such as `x`
    /// stops the search), then the primary subtag alone (`en-US` → `en`).
    static func quoteTableKey(_ language: String?) -> String? {
        guard let raw = language?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        let tag = raw.lowercased()
        guard tag.allSatisfy({ ("a"..."z").contains($0) || $0 == "-" }) else { return nil }
        if quoteTable[tag] != nil { return tag }
        let subtags = tag.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard let primary = subtags.first, !primary.isEmpty else { return nil }
        for sub in subtags.dropFirst() {
            if sub.count <= 1 { break }
            let candidate = primary + "-" + sub
            if quoteTable[candidate] != nil { return candidate }
        }
        return quoteTable[primary] != nil ? primary : nil
    }

    /// WebKit `RenderQuote.cpp` `quoteTable` (the HTML rendering section's
    /// `:lang()` quote rules): open1, close1, open2, close2 per language tag.
    static let quoteTable: [String: [UInt32]] = {
        var t: [String: [UInt32]] = [:]
        for (quad, tags) in quoteTableRows { for tag in tags { t[tag] = quad } }
        return t
    }()

    private static let quoteTableRows: [([UInt32], [String])] = [
        ([0x201C, 0x201D, 0x2018, 0x2019], ["af", "ak", "asa", "bem", "bez", "bn", "brx", "cgg", "chr", "da", "dav", "dje", "dz", "ebu", "ee", "en", "en-gb", "gu", "guz", "ha", "hi", "id", "ig", "jmc", "kam", "kde", "kea", "khq", "ki", "kln", "km", "kn", "ko", "ksb", "lg", "ln", "lo", "lu", "luo", "lv", "mas", "mer", "mfe", "mgo", "ml", "mr", "ms", "my", "naq", "nd", "nl", "nus", "nyn", "pt", "rof", "rwk", "saq", "sbp", "seh", "ses", "si", "so", "sw", "swc", "ta", "te", "teo", "th", "to", "tr", "twq", "tzm", "vai", "vai-latn", "vi", "vun", "xog", "yo", "zh", "zu"]),
        ([0x201E, 0x201D, 0x201A, 0x2019], ["agq", "ff"]),
        ([0x00AB, 0x00BB, 0x2039, 0x203A], ["am", "az-cyrl", "br", "de-ch", "fa", "fr-ca", "fr-ch", "gsw", "jgo", "kkj"]),
        ([0x201D, 0x201C, 0x2019, 0x2018], ["ar", "ur"]),
        ([0x00AB, 0x00BB, 0x201E, 0x201C], ["bas", "ru", "uk"]),
        ([0x201E, 0x201C, 0x201A, 0x2018], ["bg", "bs-cyrl", "cs", "de", "et", "hr", "luy", "mk", "sk", "sl", "sq", "sr", "sr-latn"]),
        ([0x00AB, 0x00BB, 0x201C, 0x201D], ["bm", "dyo", "el", "ewo", "it", "kab", "mg", "mua", "nnh", "pt-pt", "sg"]),
        ([0x201C, 0x201D, 0x00AB, 0x00BB], ["ca", "es", "eu"]),
        ([0x00AB, 0x00BB, 0x2018, 0x2019], ["dua", "ksf", "nb", "nn", "rw"]),
        ([0x201D, 0x201D, 0x2019, 0x2019], ["fi", "lag", "rn", "sn", "sv"]),
        ([0x00AB, 0x00BB, 0x00AB, 0x00BB], ["fr", "yav"]),
        ([0x0022, 0x0022, 0x0027, 0x0027], ["he"]),
        ([0x201E, 0x201D, 0x00BB, 0x00AB], ["hu"]),
        ([0x300C, 0x300D, 0x300E, 0x300F], ["ja", "zh-hant"]),
        ([0x201E, 0x201C, 0x201E, 0x201C], ["lt"]),
        ([0x201E, 0x201D, 0x00AB, 0x00BB], ["nmg", "pl", "ro"]),
        ([0x00AB, 0x00BB, 0x201E, 0x201D], ["shi", "shi-tfng"]),
        ([0x2018, 0x2019, 0x201C, 0x201D], ["ti-er", "xh"]),
    ]
}

// MARK: - Parsing

nonisolated enum CSSContentParser {

    /// Parse a `content` value. `nil` when the value is not valid CSS for the
    /// property (the declaration is then ignored, CSS 2.2 §4.2).
    static func parseContent(_ raw: String) -> CSSContentValue? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        switch trimmed.lowercased() {
        case "normal": return .normal
        case "none": return CSSContentValue.none
        // A CSS-wide keyword on a pseudo-element: `content` is not inherited and
        // its initial value is `normal`; `inherit` from an ordinary element is
        // `normal` as well (WebKit never propagates content into a pseudo).
        case "inherit", "initial", "unset", "revert", "revert-layer": return .normal
        default: break
        }
        let chars = Array(trimmed)
        var items: [CSSContentItem] = []
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            // Generated Content 3 §1.2: `/ <alt-text>` — the alternative text is
            // for accessibility only; nothing after the slash is rendered.
            if c == "/" { break }
            if c == "\"" || c == "'" {
                let (s, next) = readString(chars, from: i)
                items.append(.string(s))
                i = next
                continue
            }
            // An identifier, possibly a function name.
            var j = i
            while j < chars.count, isIdentChar(chars[j]) || (chars[j] == "\\" && j + 1 < chars.count) {
                j += chars[j] == "\\" ? 2 : 1
            }
            guard j > i else { return nil }   // a stray delimiter: invalid
            let name = String(chars[i..<j]).lowercased()
            if j < chars.count, chars[j] == "(" {
                // Function: find the matching ')' outside strings.
                var depth = 1
                var k = j + 1
                var quote: Character?
                while k < chars.count, depth > 0 {
                    let ch = chars[k]
                    if let q = quote {
                        if ch == "\\" { k += 1 } else if ch == q { quote = nil }
                    } else if ch == "\"" || ch == "'" {
                        quote = ch
                    } else if ch == "(" {
                        depth += 1
                    } else if ch == ")" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    k += 1
                }
                let inner = String(chars[(j + 1)..<min(k, chars.count)])
                i = min(k + 1, chars.count)
                switch name {
                case "attr":
                    // `attr(name)` (CSS 2.2) or `attr(name type, fallback)` (Values 5).
                    let args = splitArguments(inner)
                    guard let first = args.first else { return nil }
                    let attrName = first.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
                    guard !attrName.isEmpty else { return nil }
                    items.append(.attr(attrName.lowercased()))
                case "counter":
                    let args = splitArguments(inner)
                    guard (1...2).contains(args.count), isCounterName(args[0]) else { return nil }
                    items.append(.counter(name: args[0],
                                          style: args.count > 1 ? args[1].lowercased() : "decimal"))
                case "counters":
                    let args = splitArguments(inner)
                    guard (2...3).contains(args.count), isCounterName(args[0]) else { return nil }
                    let sepChars = Array(args[1])
                    guard let q = sepChars.first, q == "\"" || q == "'" else { return nil }
                    let sep = readString(sepChars, from: 0).0
                    items.append(.counters(name: args[0], separator: sep,
                                           style: args.count > 2 ? args[2].lowercased() : "decimal"))
                case "url", "src":
                    var u = inner.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let q = u.first, q == "\"" || q == "'" {
                        u = readString(Array(u), from: 0).0
                    }
                    items.append(.image(u))
                case "image-set", "-webkit-image-set", "linear-gradient", "radial-gradient",
                     "conic-gradient", "repeating-linear-gradient", "repeating-radial-gradient",
                     "-webkit-linear-gradient", "-webkit-radial-gradient", "image":
                    // An <image> we cannot size: a 0x0 replaced box.
                    items.append(.image(""))
                default:
                    return nil
                }
                continue
            }
            i = j
            switch name {
            case "open-quote": items.append(.openQuote)
            case "close-quote": items.append(.closeQuote)
            case "no-open-quote": items.append(.noOpenQuote)
            case "no-close-quote": items.append(.noCloseQuote)
            default: return nil
            }
        }
        return .items(items)
    }

    /// The literal-string reading of a `content` value (strings concatenated,
    /// everything else dropped); `nil` for `none` / `normal` / invalid. What
    /// `::marker` and the legacy `contentValue` field keep.
    static func literalString(_ raw: String) -> String? {
        guard case .items(let items)? = parseContent(raw) else { return nil }
        var out = ""
        for case .string(let s) in items { out += s }
        return out
    }

    /// `counter-reset` / `counter-increment` / `counter-set`:
    /// `none | [ <counter-name> <integer>? ]+` (and `reversed(<name>)` for reset).
    static func parseCounterDirectives(_ raw: String, allowReversed: Bool) -> [CSSCounterDirective]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased() == "none" { return [] }
        var tokens: [String] = []
        var current = ""
        var depth = 0
        for ch in trimmed {
            if ch == "(" { depth += 1 }
            if ch == ")" { depth -= 1 }
            if ch.isWhitespace && depth == 0 {
                if !current.isEmpty { tokens.append(current); current = "" }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        var out: [CSSCounterDirective] = []
        var k = 0
        while k < tokens.count {
            var tok = tokens[k]
            var reversed = false
            if tok.lowercased().hasPrefix("reversed(") && tok.hasSuffix(")") {
                guard allowReversed else { return nil }
                reversed = true
                tok = String(tok.dropFirst("reversed(".count).dropLast()).trimmingCharacters(in: .whitespaces)
            }
            guard isCounterName(tok) else { return nil }
            var value: Int?
            if k + 1 < tokens.count, let n = parseInteger(tokens[k + 1]) {
                value = n
                k += 1
            }
            out.append(CSSCounterDirective(name: tok, value: value, reversed: reversed))
            k += 1
        }
        return out
    }

    /// `quotes: auto | none | [<string> <string>]+`.
    static func parseQuotes(_ raw: String) -> CSSQuotes? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "auto", "match-parent": return .auto
        case "none": return CSSQuotes.none
        default: break
        }
        let chars = Array(trimmed)
        var strings: [String] = []
        var i = 0
        while i < chars.count {
            if chars[i].isWhitespace { i += 1; continue }
            guard chars[i] == "\"" || chars[i] == "'" else { return nil }
            let (s, next) = readString(chars, from: i)
            strings.append(s)
            i = next
        }
        guard !strings.isEmpty, strings.count % 2 == 0 else { return nil }
        return .pairs(strings)
    }

    // MARK: helpers

    /// Reads a CSS string token starting at the opening quote `chars[start]`
    /// and returns its value (CSS Syntax 3 §4.3.5, escapes per §4.3.7:
    /// `\A` is U+000A, `\"` a quote, `\` + newline a line continuation) and
    /// the index after the closing quote.
    static func readString(_ chars: [Character], from start: Int) -> (String, Int) {
        let quote = chars[start]
        var out = ""
        var i = start + 1
        while i < chars.count {
            let c = chars[i]
            if c == quote { return (out, i + 1) }
            if c == "\\" {
                i += 1
                guard i < chars.count else { break }
                let e = chars[i]
                if e == "\n" || e == "\r\n" || e == "\r" || e == "\u{0C}" { i += 1; continue }
                if e.isHexDigit {
                    var hex = ""
                    while i < chars.count, hex.count < 6, chars[i].isHexDigit {
                        hex.append(chars[i]); i += 1
                    }
                    // One whitespace after a hex escape belongs to the escape.
                    if i < chars.count, chars[i] == " " || chars[i] == "\t" || chars[i] == "\n"
                        || chars[i] == "\r\n" {
                        i += 1
                    }
                    let v = UInt32(hex, radix: 16) ?? 0xFFFD
                    let scalar = (v == 0 || v > 0x10FFFF || (0xD800...0xDFFF).contains(v))
                        ? Unicode.Scalar(0xFFFD)! : (Unicode.Scalar(v) ?? Unicode.Scalar(0xFFFD)!)
                    out.unicodeScalars.append(scalar)
                    continue
                }
                out.append(e)
                i += 1
                continue
            }
            out.append(c)
            i += 1
        }
        return (out, chars.count)
    }

    /// Splits function arguments on top-level commas (outside strings).
    static func splitArguments(_ inner: String) -> [String] {
        var args: [String] = []
        var current = ""
        var quote: Character?
        var escape = false
        for ch in inner {
            if escape { current.append(ch); escape = false; continue }
            if let q = quote {
                if ch == "\\" { escape = true } else if ch == q { quote = nil }
                current.append(ch)
                continue
            }
            if ch == "\"" || ch == "'" { quote = ch; current.append(ch); continue }
            if ch == "," {
                args.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
                continue
            }
            current.append(ch)
        }
        let last = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty || !args.isEmpty { args.append(last) }
        return args
    }

    static func isIdentChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "-" || c == "_" || !c.isASCII
    }

    /// `<counter-name>` is a `<custom-ident>` other than `none` (Lists 3 §4).
    static func isCounterName(_ s: String) -> Bool {
        guard let f = s.first, !s.isEmpty else { return false }
        if f.isNumber { return false }
        if f == "-", s.count > 1, s[s.index(after: s.startIndex)].isNumber { return false }
        let lower = s.lowercased()
        if ["none", "inherit", "initial", "unset", "default", "revert", "revert-layer"].contains(lower) {
            return false
        }
        return s.allSatisfy(isIdentChar)
    }

    static func parseInteger(_ s: String) -> Int? {
        if let n = Int(s) { return n }
        if s.hasPrefix("+"), let n = Int(s.dropFirst()) { return n }
        return nil
    }
}

// MARK: - Counter styles (Counter Styles 3 §6)

nonisolated enum CSSCounterStyle {
    /// The representation of `value` in the predefined counter style `style`
    /// (no prefix/suffix: `counter()` never adds the marker suffix).
    static func format(_ value: Int, style: String) -> String {
        switch style {
        case "none": return ""
        case "disc": return "\u{2022}"
        case "circle": return "\u{25E6}"
        case "square": return "\u{25AA}"
        case "disclosure-open": return "\u{25BE}"
        case "disclosure-closed": return "\u{25B8}"
        case "decimal-leading-zero":
            let digits = String(abs(value))
            let padded = digits.count < 2 ? "0" + digits : digits
            return value < 0 ? "-" + padded : padded
        case "lower-alpha", "lower-latin":
            return alphabetic(value, symbols: latinLower) ?? String(value)
        case "upper-alpha", "upper-latin":
            return alphabetic(value, symbols: latinLower.map { $0.uppercased() }) ?? String(value)
        case "lower-greek":
            return alphabetic(value, symbols: greekLower) ?? String(value)
        case "lower-roman":
            return roman(value)?.lowercased() ?? String(value)
        case "upper-roman":
            return roman(value) ?? String(value)
        default:
            // `decimal`, and every style we do not model (Counter Styles 3 §6:
            // an unknown style name falls back to `decimal`).
            return String(value)
        }
    }

    static let latinLower = "abcdefghijklmnopqrstuvwxyz".map(String.init)
    static let greekLower = "αβγδεζηθικλμνξοπρστυφχψω".map(String.init)

    /// Counter Styles 3 §3.1.4 `alphabetic`: bijective base-N, defined for n ≥ 1.
    static func alphabetic(_ value: Int, symbols: [String]) -> String? {
        guard value >= 1 else { return nil }
        var n = value
        var out: [String] = []
        let base = symbols.count
        while n > 0 {
            n -= 1
            out.append(symbols[n % base])
            n /= base
        }
        return out.reversed().joined()
    }

    /// Counter Styles 3 §6.1 `upper-roman`: additive, range 1…3999.
    static func roman(_ value: Int) -> String? {
        guard (1...3999).contains(value) else { return nil }
        let table: [(Int, String)] = [(1000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"),
                                      (90, "XC"), (50, "L"), (40, "XL"), (10, "X"), (9, "IX"),
                                      (5, "V"), (4, "IV"), (1, "I")]
        var n = value
        var out = ""
        for (v, s) in table {
            while n >= v { out += s; n -= v }
        }
        return out
    }
}

// MARK: - Content images

nonisolated enum CSSContentImage {
    /// Natural size of a `content: url(...)` image when it can be known during
    /// style resolution: a `data:` URL is decoded here (header only), anything
    /// else is unknown (`nil` → a 0x0 replaced box until the renderer has it).
    static func naturalSize(of url: String) -> CGSize? {
        guard url.lowercased().hasPrefix("data:") else { return nil }
        lock.lock()
        if let cached = cache[url] { lock.unlock(); return cached }
        lock.unlock()
        var size: CGSize?
        // Only a raster is sized here: a `data:image/svg+xml` one is sized by the renderer
        // once rasterised, and bytes of any other type are never sniffed as SVG
        // (`ResourceMIMEType`, MIME Sniffing §8).
        if ResourceMIMEType.imageKind(forSupplied: ResourceMIMEType.ofDataURL(url)) == .raster,
           let data = decodeDataURL(url),
           let source = ResourceMIMEType.rasterImageSource(data),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? NSNumber,
           let h = props[kCGImagePropertyPixelHeight] as? NSNumber {
            size = CGSize(width: w.doubleValue, height: h.doubleValue)
        }
        lock.lock()
        if cache.count > 256 { cache.removeAll() }
        cache[url] = size
        lock.unlock()
        return size
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: CGSize?] = [:]

    private static func decodeDataURL(_ raw: String) -> Data? {
        let body = raw.dropFirst("data:".count)
        guard let comma = body.firstIndex(of: ",") else { return nil }
        let meta = body[body.startIndex..<comma].lowercased()
        let payload = String(body[body.index(after: comma)...])
        if meta.contains("base64") {
            return Data(base64Encoded: payload.replacingOccurrences(of: " ", with: "+"),
                        options: [.ignoreUnknownCharacters])
        }
        return (payload.removingPercentEncoding ?? payload).data(using: .utf8)
    }
}

// MARK: - The document-order pass (Lists 3 §4.4-4.6, Generated Content 3 §3.2)

/// Walks the element tree in document order — each element, then its
/// `::before`, its children, its `::after` — maintaining CSS counters and the
/// quote depth, and rewrites the text of every generated box whose `content`
/// uses `counter()`, `counters()` or a quote keyword. Runs after every style
/// resolution (full or incremental) of a document that uses any of them, so
/// the numbers are always those of the current tree.
nonisolated enum CSSGeneratedContentPass {

    /// One counter instance (Lists 3 §4.4: name, originating element, value).
    /// A class, because every element in the counter's scope shares it and
    /// sees the value it had just before that element in tree order.
    nonisolated final class Counter {
        let name: String
        let creator: UUID
        /// The creator's parent: a later reset by a *sibling* of the creator
        /// replaces this counter instead of nesting inside it.
        let creatorParent: UUID?
        let reversed: Bool
        var value: Int
        init(name: String, creator: UUID, creatorParent: UUID?, reversed: Bool, value: Int) {
            self.name = name; self.creator = creator; self.creatorParent = creatorParent
            self.reversed = reversed; self.value = value
        }
    }

    private struct State {
        var quoteDepth = 0
        var listItemOrdinals: [UUID: Int] = [:]
        var visited = 0
        /// perf fix (flush cost): an in-place restyle's log (previous values of
        /// what this pass overwrites) and its pass state, which records the
        /// relevant elements the walk visits (`DocumentOrderPassState`).
        var edit: IncrementalStyleEdit?
        var record: DocumentOrderPassState?
    }

    static func run(root: HNode, styleMap: inout [UUID: ResolvedStyle], edit: IncrementalStyleEdit? = nil) {
        var state = State()
        state.edit = edit
        if let record = edit?.documentOrder {
            record.beginFullPass()
            state.record = record
        }
        walk(root, styleMap: &styleMap, state: &state)
        PseudoElementStore.shared.setListItemOrdinals(state.listItemOrdinals)
    }

    @inline(never)
    private static func noteIfRelevant(_ node: HNode, _ style: ResolvedStyle, _ state: inout State) {
        guard let record = state.record else { return }
        if DocumentOrderPassState.isRelevant(node, style) { record.note(node) }
    }

    /// One open element of `walk` (main-thread stack fix, the walk was recursive, 19.4 KB per level in the Release
    /// device build).
    private struct Frame {
        let node: HNode
        /// The counters in scope for its children (`parentSet` for a document).
        let set: [Counter]
        /// The counter set of the last child that generated a box.
        var sib: [Counter]?
        let children: [HNode]
        var next = 0
        /// The re-rendered `::before` text, when it changed.
        let beforeText: String?
        let isDocument: Bool
    }

    /// Document order over the element tree with an explicit stack: `enter`
    /// before an element's children (its `::before`), `leave` after them (its
    /// `::after`), the order the recursive visit had. Every child that
    /// generates a box hands its counter set to the next sibling (`sib`).
    private static func walk(_ root: HNode, styleMap: inout [UUID: ResolvedStyle], state: inout State) {
        var frames: [Frame] = []
        if let f = enter(root, parentSet: [], siblingSet: nil, styleMap: &styleMap, state: &state) { frames.append(f) }
        while !frames.isEmpty {
            let top = frames.count - 1
            if frames[top].next < frames[top].children.count {
                let child = frames[top].children[frames[top].next]
                frames[top].next += 1
                if let f = enter(child, parentSet: frames[top].set, siblingSet: frames[top].sib,
                                 styleMap: &styleMap, state: &state) {
                    frames.append(f)
                }
                continue
            }
            let done = frames.removeLast()
            let set = leave(done, styleMap: &styleMap, state: &state)
            if !frames.isEmpty { frames[frames.count - 1].sib = set }
        }
    }

    /// Opens `node`: its own counters and its `::before`. Nil when it generates
    /// no box (it then leaves counters untouched).
    @inline(never)
    private static func enter(_ node: HNode, parentSet: [Counter], siblingSet: [Counter]?,
                              styleMap: inout [UUID: ResolvedStyle], state: inout State) -> Frame? {
        state.visited += 1
        if node.nodeType == .document || node.nodeType == .documentFragment {
            return Frame(node: node, set: parentSet, sib: nil,
                         children: node.children.filter { $0.nodeType == .element },
                         beforeText: nil, isDocument: true)
        }
        guard node.nodeType == .element, let style = styleMap[node.id] else { return nil }
        // Lists 3 §4.5: an element that generates no box neither resets,
        // increments nor sets, and nor does anything inside it.
        if style.display == .none { return nil }
        noteIfRelevant(node, style, &state)

        var set = inherit(parentSet: parentSet, siblingSet: siblingSet)
        applyCounterProperties(of: node, style: style, isElement: true, set: &set, state: &state)

        var sib: [Counter]?
        var beforeText: String?
        if let b = PseudoElementStore.shared.boxes(of: node.id).before, let pseudo = style.beforePseudo {
            var pset = set
            applyCounterProperties(of: b, style: pseudo.style, isElement: false, set: &pset, state: &state)
            if pseudo.needsDocumentOrder {
                let text = render(pseudo, origin: node, set: pset, state: &state)
                if text != pseudo.content { beforeText = text }
            }
            sib = pset
        }
        return Frame(node: node, set: set, sib: sib, children: node.children.filter { $0.nodeType == .element },
                     beforeText: beforeText, isDocument: false)
    }

    /// Closes an element after its children: its `::after`, then the style
    /// write when a generated text changed. Returns the set its next sibling sees.
    @inline(never)
    private static func leave(_ frame: Frame, styleMap: inout [UUID: ResolvedStyle], state: inout State) -> [Counter] {
        if frame.isDocument { return frame.set }
        let node = frame.node
        // The children's visits write only their own (and their generated
        // boxes') entries, so this is still the style `enter` read.
        guard let style = styleMap[node.id] else { return frame.set }
        var updated = style
        var changed = false
        if let text = frame.beforeText, let pseudo = style.beforePseudo {
            updated.beforePseudo = pseudo.withContent(text)
            updated.beforeContent = text
            changed = true
        }
        if let a = PseudoElementStore.shared.boxes(of: node.id).after, let pseudo = style.afterPseudo {
            var pset = inherit(parentSet: frame.set, siblingSet: frame.sib)
            applyCounterProperties(of: a, style: pseudo.style, isElement: false, set: &pset, state: &state)
            if pseudo.needsDocumentOrder {
                let text = render(pseudo, origin: node, set: pset, state: &state)
                if text != pseudo.content {
                    updated.afterPseudo = pseudo.withContent(text)
                    updated.afterContent = text
                    changed = true
                }
            }
        }
        if changed {
            state.edit?.recordPrevious(node.id, in: styleMap)
            styleMap[node.id] = updated
            PseudoElementStore.shared.update(origin: node, before: updated.beforePseudo,
                                             after: updated.afterPseudo)
            PseudoElementStore.shared.registerStyles(of: node, style: updated, into: &styleMap, edit: state.edit)
        }
        return frame.set
    }

    /// Lists 3 §4.4.1: the parent's counters, plus the counters the preceding
    /// sibling has that the parent's set does not (the ones it or an earlier
    /// sibling instantiated — their scope includes following siblings).
    private static func inherit(parentSet: [Counter], siblingSet: [Counter]?) -> [Counter] {
        guard let siblingSet, siblingSet.count > 0 else { return parentSet }
        var set = parentSet
        for c in siblingSet where !set.contains(where: { $0 === c }) {
            set.append(c)
        }
        return set
    }

    /// Lists 3 §4.4.2 instantiate a counter on `node`.
    private static func instantiate(_ name: String, value: Int, reversed: Bool, on node: HNode,
                                    set: inout [Counter]) -> Counter {
        if let idx = set.lastIndex(where: { $0.name == name }) {
            let innermost = set[idx]
            // "If innermost counter's originating element is element or a
            // previous sibling of element, remove innermost counter."
            if innermost.creator == node.id
                || (innermost.creatorParent != nil && innermost.creatorParent == node.parent?.id) {
                set.remove(at: idx)
            }
        }
        let c = Counter(name: name, creator: node.id, creatorParent: node.parent?.id,
                        reversed: reversed, value: value)
        set.append(c)
        return c
    }

    /// `counter-reset`, then `counter-increment`, then `counter-set` (Lists 3
    /// §4.5), with the HTML list-item hints: `ol, ul, menu { counter-reset:
    /// list-item }`, `ol[start]`, `ol[reversed]`, `li[value]`, and the implicit
    /// `counter-increment: list-item` of every `display: list-item` box (§4.6).
    private static func applyCounterProperties(of node: HNode, style: ResolvedStyle, isElement: Bool,
                                               set: inout [Counter], state: inout State) {
        let tag = isElement ? (node.tagName ?? "") : ""
        // counter-reset
        var resets = style.counterReset ?? []
        if isElement, style.counterReset == nil, tag == "ol" || tag == "ul" || tag == "menu" {
            // HTML §15.3.8 (UA sheet + the `start` / `reversed` presentational hints).
            let reversed = tag == "ol" && node.attributeValue("reversed") != nil
            var value: Int?
            if tag == "ol", let raw = node.attributeValue("start"),
               let start = Int(raw.trimmingCharacters(in: .whitespaces)) {
                value = reversed ? start + 1 : start - 1
            }
            resets = [CSSCounterDirective(name: "list-item", value: value, reversed: reversed)]
        }
        for r in resets {
            var value = r.value ?? 0
            if r.reversed, r.value == nil {
                // Lists 3 §4.2: a reversed counter with no value starts at the
                // number of its increments (negated) so the last item is 1:
                // count the list items it will number.
                value = implicitReversedStart(of: node, name: r.name)
            }
            _ = instantiate(r.name, value: value, reversed: r.reversed, on: node, set: &set)
        }

        // counter-increment
        var increments = style.counterIncrement ?? []
        let isListItem = isElement && style.display == .listItem
        if isListItem, !increments.contains(where: { $0.name == "list-item" }) {
            let reversed = set.last(where: { $0.name == "list-item" })?.reversed ?? false
            increments.append(CSSCounterDirective(name: "list-item", value: reversed ? -1 : 1, reversed: false))
        }
        for inc in increments {
            let counter = set.last(where: { $0.name == inc.name })
                ?? instantiate(inc.name, value: 0, reversed: false, on: node, set: &set)
            counter.value &+= inc.value ?? 1
        }

        // counter-set
        var sets = style.counterSet ?? []
        if isElement, tag == "li", !sets.contains(where: { $0.name == "list-item" }),
           let raw = node.attributeValue("value"), let v = Int(raw.trimmingCharacters(in: .whitespaces)) {
            sets.append(CSSCounterDirective(name: "list-item", value: v, reversed: false))
        }
        for s in sets {
            let counter = set.last(where: { $0.name == s.name })
                ?? instantiate(s.name, value: 0, reversed: false, on: node, set: &set)
            counter.value = s.value ?? 0
        }

        if isListItem, let li = set.last(where: { $0.name == "list-item" }) {
            state.listItemOrdinals[node.id] = li.value
        }
    }

    /// The start value of `reversed(name)` without an explicit value: the
    /// number of `display: list-item` children for `list-item` (+1, since each
    /// one then decrements before it is numbered), else 0.
    private static func implicitReversedStart(of node: HNode, name: String) -> Int {
        guard name == "list-item" else { return 0 }
        var count = 0
        for child in node.children where child.nodeType == .element && child.tagName == "li" {
            count += 1
        }
        return count + 1
    }

    /// The text of a generated box: strings, `attr()`, counters and quotes in
    /// order. Quote keywords move the document-wide depth even when they draw
    /// nothing (`quotes: none`, `no-open-quote`).
    private static func render(_ pseudo: PseudoElementStyle, origin: HNode, set: [Counter],
                               state: inout State) -> String {
        var out = ""
        let quotes: [String] = {
            switch pseudo.style.quotes ?? .auto {
            case .auto: return CSSQuotes.autoPairs(forLanguage: StyleResolver.elementLanguage(origin))
            case .none: return []
            case .pairs(let p): return p
            }
        }()
        func quote(_ depth: Int, open: Bool) -> String {
            guard quotes.count >= 2 else { return "" }
            let pair = min(depth, quotes.count / 2 - 1)
            return quotes[pair * 2 + (open ? 0 : 1)]
        }
        for item in pseudo.items {
            switch item {
            case .string(let s): out += s
            case .attr(let name): out += origin.attributeValue(name) ?? ""
            case .image: break
            case .counter(let name, let style):
                let value = set.last(where: { $0.name == name })?.value ?? 0
                out += CSSCounterStyle.format(value, style: style)
            case .counters(let name, let sep, let style):
                let all = set.filter { $0.name == name }
                if all.isEmpty {
                    out += CSSCounterStyle.format(0, style: style)
                } else {
                    out += all.map { CSSCounterStyle.format($0.value, style: style) }.joined(separator: sep)
                }
            case .openQuote:
                out += quote(state.quoteDepth, open: true)
                state.quoteDepth += 1
            case .closeQuote:
                // CSS 2.2 §12.3.2: a close-quote at depth 0 is not rendered.
                if state.quoteDepth > 0 {
                    state.quoteDepth -= 1
                    out += quote(state.quoteDepth, open: false)
                }
            case .noOpenQuote:
                state.quoteDepth += 1
            case .noCloseQuote:
                if state.quoteDepth > 0 { state.quoteDepth -= 1 }
            }
        }
        return out
    }
}
