import Foundation

// MARK: - Property value grammars for `@supports` / `CSS.supports()`
//
// Perf fix "value grammars replace the @supports reflection probe". Conditional 3 §6: `(property: value)` is true when
// the UA parses the declaration.
//
// This file gives those properties a real grammar, written in the CSS Value Definition Syntax (Values 4 §2) exactly as
// the specs state it, and matched here by a small backtracking matcher over component values (Syntax 3 §5). The answers
// are at WebKit's level: every grammar was checked against `CSS.supports` in WKWebView (and the macOS WKWebView bulk
// probe in the perf log entry) — where WebKit accepts more or less than the spec, the WebKit behaviour is written down
// (see the notes in the table). Properties WebKit does not know at all (`-moz-*`, `-ms-*`, unprefixed `user-select`,
// `line-clamp`, …) are `unsupported`, even when our value parser applies them leniently for compatibility.
//
// Only `@supports` / `CSS.supports()` use this: it never changes how a
// declaration is applied or whether it is dropped at parse time.
// Foundation only (no Layout/Renderer); thread-safe (immutable tables, the
// parsed grammars are built once under `Mutex`-free `static let`s).

nonisolated enum CSSPropertyGrammar {

    /// `true`/`false` when this table decides `property: value`; `nil` when it
    /// has no entry for the property. `value` is the raw declaration value
    /// (not trimmed / lowercased yet); CSS-wide keywords and `var()` are the
    /// caller's business.
    static func matches(property: String, value: String) -> Bool? {
        guard let entry = propertyGrammar(property) else { return nil }
        guard let grammar = entry else { return false }   // known, unsupported by WebKit
        var tokenizer = CSSComponentTokenizer(value)
        guard let tokens = tokenizer.parseList(), !tokens.isEmpty else { return false }
        let significant = tokens.filter { !$0.isWhitespace }
        if significant.isEmpty { return false }
        let matcher = GrammarMatcher()
        return matcher.matchesAll(grammar, significant)
    }

    /// True when this table has an entry for `property` (supported or not).
    static func hasEntry(_ property: String) -> Bool {
        propertyGrammars[property] != nil || propertyAliases[property].map { propertyGrammars[$0] != nil } == true
    }

    /// True for a property WebKit does not support at all (`-moz-*`, …).
    static func isUnsupported(_ property: String) -> Bool {
        (propertyGrammars[property] ?? propertyAliases[property].flatMap { propertyGrammars[$0] }) == unsupported
    }

    // MARK: Compiled grammars (lazily, per entry)
    //
    // Compiling all ~450 grammar strings up front was ~5 ms on the simulator — the whole first-launch `@supports` cost
    // of a reference article fixture — while a page needs a handful; each entry is compiled on first use
    // (lock-protected: sheets parse off the main thread).

    private static let compileLock = NSLock()
    nonisolated(unsafe) private static var propertyCache: [String: Grammar?] = [:]
    nonisolated(unsafe) private static var typeCache: [String: Grammar] = [:]

    /// `nil` = no entry; `.some(nil)` = WebKit does not support the property.
    static func propertyGrammar(_ property: String) -> Grammar?? {
        let key = propertyAliases[property] ?? property
        compileLock.lock()
        if let hit = propertyCache[key] { compileLock.unlock(); return .some(hit) }
        compileLock.unlock()
        guard let text = propertyGrammars[key] else { return nil }
        var compiled: Grammar?
        if text != unsupported {
            var parser = VDSParser(text)
            guard let g = parser.parse() else {
                assertionFailure("CSSPropertyGrammar: bad grammar for \(key): \(text)")
                return nil
            }
            compiled = g
        }
        compileLock.lock()
        propertyCache[key] = .some(compiled)
        compileLock.unlock()
        return .some(compiled)
    }

    /// The grammar of a non-primitive `<type>`, or nil for a primitive.
    static func typeGrammar(_ name: String) -> Grammar? {
        compileLock.lock()
        if let hit = typeCache[name] { compileLock.unlock(); return hit }
        compileLock.unlock()
        guard let text = typeGrammars[name] else { return nil }
        var parser = VDSParser(text)
        guard let g = parser.parse() else {
            assertionFailure("CSSPropertyGrammar: bad type grammar for <\(name)>: \(text)")
            return nil
        }
        compileLock.lock()
        typeCache[name] = g
        compileLock.unlock()
        return g
    }

    static let unsupported = "!unsupported"
}

// MARK: - Component values (Syntax 3 §4 tokens, §5 component values)

nonisolated indirect enum CSSComponent: Equatable {
    case ident(String)                 // lowercased
    case function(String, [CSSComponent])   // name lowercased; arguments incl. whitespace
    case number(Double, isInteger: Bool)
    case percentage(Double)
    case dimension(Double, unit: String)    // unit lowercased
    case string(String)
    case hash(String, isIdentifier: Bool)
    case url(String)
    case delim(Character)
    case block(Character, [CSSComponent])   // `(`, `[`, `{`
    case whitespace

    var isWhitespace: Bool { if case .whitespace = self { return true }; return false }
}

/// A CSS tokenizer + component-value parser for one declaration value.
nonisolated struct CSSComponentTokenizer {
    private let s: [Unicode.Scalar]
    private var i = 0

    init(_ text: String) { s = Array(text.unicodeScalars) }

    /// The value as a list of component values; `nil` when it contains a
    /// bad-string / bad-url token or an unmatched closing bracket (never valid
    /// in a declaration value), or a top-level `;` / `!`.
    mutating func parseList() -> [CSSComponent]? {
        guard let list = parseComponents(until: nil) else { return nil }
        return list
    }

    private func peek(_ k: Int = 0) -> Unicode.Scalar? { i + k < s.count ? s[i + k] : nil }

    private static func isNameStart(_ c: Unicode.Scalar) -> Bool {
        (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || c == "_" || c.value >= 0x80
    }
    private static func isName(_ c: Unicode.Scalar) -> Bool {
        isNameStart(c) || (c >= "0" && c <= "9") || c == "-"
    }
    private static func isDigit(_ c: Unicode.Scalar?) -> Bool { guard let c else { return false }; return c >= "0" && c <= "9" }
    private static func isWS(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\u{C}" }

    private func validEscape(_ k: Int) -> Bool {
        guard let a = peek(k), a == "\\" else { return false }
        guard let b = peek(k + 1) else { return false }
        return b != "\n"
    }

    private func startsIdent(_ k: Int = 0) -> Bool {
        guard let a = peek(k) else { return false }
        if a == "-" {
            guard let b = peek(k + 1) else { return false }
            return Self.isNameStart(b) || b == "-" || validEscape(k + 1)
        }
        if Self.isNameStart(a) { return true }
        return validEscape(k)
    }

    private func startsNumber() -> Bool {
        guard let a = peek() else { return false }
        if a == "+" || a == "-" {
            if Self.isDigit(peek(1)) { return true }
            return peek(1) == "." && Self.isDigit(peek(2))
        }
        if a == "." { return Self.isDigit(peek(1)) }
        return Self.isDigit(a)
    }

    private mutating func consumeName() -> String {
        var out = ""
        while let c = peek() {
            if Self.isName(c) { out.unicodeScalars.append(c); i += 1 }
            else if validEscape(0) {
                i += 1
                var hex = ""
                while hex.count < 6, let h = peek(), h.properties.isASCIIHexDigit { hex.unicodeScalars.append(h); i += 1 }
                if !hex.isEmpty {
                    if let v = UInt32(hex, radix: 16), let u = Unicode.Scalar(v), v != 0 { out.unicodeScalars.append(u) }
                    else { out.unicodeScalars.append("\u{FFFD}") }
                    if let w = peek(), Self.isWS(w) { i += 1 }
                } else if let e = peek() { out.unicodeScalars.append(e); i += 1 }
            } else { break }
        }
        return out
    }

    private mutating func consumeNumber() -> (Double, Bool) {
        var repr = ""
        var isInteger = true
        if let c = peek(), c == "+" || c == "-" { repr.unicodeScalars.append(c); i += 1 }
        while Self.isDigit(peek()) { repr.unicodeScalars.append(peek()!); i += 1 }
        if peek() == ".", Self.isDigit(peek(1)) {
            isInteger = false
            repr += "."; i += 1
            while Self.isDigit(peek()) { repr.unicodeScalars.append(peek()!); i += 1 }
        }
        if let e = peek(), e == "e" || e == "E" {
            if Self.isDigit(peek(1)) || ((peek(1) == "+" || peek(1) == "-") && Self.isDigit(peek(2))) {
                isInteger = false
                repr += "e"; i += 1
                if let sgn = peek(), sgn == "+" || sgn == "-" { repr.unicodeScalars.append(sgn); i += 1 }
                while Self.isDigit(peek()) { repr.unicodeScalars.append(peek()!); i += 1 }
            }
        }
        return (Double(repr) ?? 0, isInteger)
    }

    /// One preserved token or a nested block/function. `nil` = invalid token.
    private enum Step { case component(CSSComponent), close(Character), end, invalid, skip }

    private mutating func next() -> Step {
        guard let c = peek() else { return .end }
        if Self.isWS(c) {
            while let w = peek(), Self.isWS(w) { i += 1 }
            return .component(.whitespace)
        }
        if c == "/", peek(1) == "*" {
            i += 2
            while i < s.count, !(peek() == "*" && peek(1) == "/") { i += 1 }
            i = min(s.count, i + 2)
            return .skip
        }
        if c == "\"" || c == "'" {
            i += 1
            var out = ""
            while let d = peek() {
                if d == c { i += 1; return .component(.string(out)) }
                if d == "\n" { return .invalid }                // bad-string
                if d == "\\" {
                    if peek(1) == nil { i += 1; continue }
                    if peek(1) == "\n" { i += 2; continue }
                    _ = consumeName()   // escape (approximate: consumes the escaped code point)
                    continue
                }
                out.unicodeScalars.append(d); i += 1
            }
            return .component(.string(out))                    // EOF closes the string
        }
        if c == "#" {
            if let n = peek(1), Self.isName(n) || validEscape(1) {
                i += 1
                let isID = startsIdent()
                return .component(.hash(consumeName(), isIdentifier: isID))
            }
            i += 1; return .component(.delim("#"))
        }
        if c == "(" || c == "[" || c == "{" {
            i += 1
            let closer: Character = c == "(" ? ")" : (c == "[" ? "]" : "}")
            guard let inner = parseComponents(until: closer) else { return .invalid }
            return .component(.block(Character(c), inner))
        }
        if c == ")" || c == "]" || c == "}" { i += 1; return .close(Character(c)) }
        if startsNumber() {
            let (v, isInt) = consumeNumber()
            if peek() == "%" { i += 1; return .component(.percentage(v)) }
            if startsIdent() { return .component(.dimension(v, unit: consumeName().lowercased())) }
            return .component(.number(v, isInteger: isInt))
        }
        if startsIdent() {
            let name = consumeName()
            let lower = name.lowercased()
            if peek() == "(" {
                i += 1
                if lower == "url" {
                    // url( followed by optional whitespace then a quote: a function.
                    var k = i
                    while k < s.count, Self.isWS(s[k]) { k += 1 }
                    if k < s.count, s[k] == "\"" || s[k] == "'" {
                        guard let args = parseComponents(until: ")") else { return .invalid }
                        return .component(.function(lower, args))
                    }
                    var out = ""
                    i = k
                    while let d = peek(), d != ")" {
                        if Self.isWS(d) {
                            while let w = peek(), Self.isWS(w) { i += 1 }
                            if peek() == ")" || peek() == nil { break }
                            return .invalid                         // bad-url
                        }
                        if d == "\"" || d == "'" || d == "(" { return .invalid }
                        if d == "\\" { _ = consumeName(); continue }
                        out.unicodeScalars.append(d); i += 1
                    }
                    if peek() == ")" { i += 1 }
                    return .component(.url(out))
                }
                guard let args = parseComponents(until: ")") else { return .invalid }
                return .component(.function(lower, args))
            }
            return .component(.ident(lower))
        }
        i += 1
        return .component(.delim(Character(c)))
    }

    /// Components up to `closer` (consumed) or EOF (blocks close at EOF).
    private mutating func parseComponents(until closer: Character?) -> [CSSComponent]? {
        var out: [CSSComponent] = []
        while true {
            switch next() {
            case .end: return out
            case .skip: continue
            case .invalid: return nil
            case .close(let c):
                if c == closer { return out }
                return nil                           // unmatched `)` / `]` / `}`
            case .component(let comp):
                if closer == nil, case .delim(let d) = comp, d == ";" || d == "!" { return nil }
                out.append(comp)
            }
        }
    }
}

// MARK: - Value Definition Syntax (Values 4 §2)

nonisolated indirect enum Grammar {
    case keyword(String)
    case literal(Character)                    // `,` `/`
    case type(String, min: Double?, max: Double?)
    case property(String)                      // <'name'>
    case function(String, Grammar)             // name( … )
    case sequence([Grammar])                   // juxtaposition
    case oneOf([Grammar])                      // |
    case anyOrder([Grammar])                   // ||
    case allOrder([Grammar])                   // &&
    case repeated(Grammar, min: Int, max: Int, commas: Bool)   // ? * + # {a,b}
    case empty
}

/// Parses a grammar written in the Value Definition Syntax.
nonisolated struct VDSParser {
    private let s: [Character]
    private var i = 0

    init(_ text: String) { s = Array(text) }

    mutating func parse() -> Grammar? {
        let g = parseOneOf()
        skipWS()
        return i == s.count ? g : nil
    }

    private mutating func skipWS() { while i < s.count, s[i].isWhitespace { i += 1 } }

    private func peekIs(_ t: String) -> Bool {
        let chars = Array(t)
        guard i + chars.count <= s.count else { return false }
        return Array(s[i..<(i + chars.count)]) == chars
    }

    private mutating func parseOneOf() -> Grammar? {
        var items: [Grammar] = []
        repeat {
            guard let g = parseAnyOrder() else { return nil }
            items.append(g)
            skipWS()
        } while consumeBar()
        return items.count == 1 ? items[0] : .oneOf(items)
    }

    private mutating func consumeBar() -> Bool {
        skipWS()
        if peekIs("|"), !peekIs("||") { i += 1; return true }
        return false
    }

    private mutating func parseAnyOrder() -> Grammar? {
        var items: [Grammar] = []
        repeat {
            guard let g = parseAllOrder() else { return nil }
            items.append(g)
            skipWS()
        } while consume("||")
        return items.count == 1 ? items[0] : .anyOrder(items)
    }

    private mutating func parseAllOrder() -> Grammar? {
        var items: [Grammar] = []
        repeat {
            guard let g = parseSequence() else { return nil }
            items.append(g)
            skipWS()
        } while consume("&&")
        return items.count == 1 ? items[0] : .allOrder(items)
    }

    private mutating func consume(_ t: String) -> Bool {
        guard peekIs(t) else { return false }
        i += t.count
        return true
    }

    private mutating func parseSequence() -> Grammar? {
        var items: [Grammar] = []
        while true {
            skipWS()
            guard i < s.count, !peekIs("|"), !peekIs("&&"), s[i] != "]", s[i] != ")" else { break }
            guard let g = parseUnit() else { return nil }
            items.append(g)
        }
        if items.isEmpty { return nil }
        return items.count == 1 ? items[0] : .sequence(items)
    }

    private mutating func parseUnit() -> Grammar? {
        guard var g = parseTerm() else { return nil }
        // Multipliers (may stack: `#?`, `+#`).
        while i < s.count {
            let c = s[i]
            if c == "?" { i += 1; g = .repeated(g, min: 0, max: 1, commas: false) }
            else if c == "*" { i += 1; g = .repeated(g, min: 0, max: .max, commas: false) }
            else if c == "+" { i += 1; g = .repeated(g, min: 1, max: .max, commas: false) }
            else if c == "!" { i += 1 }
            else if c == "#" {
                i += 1
                if i < s.count, s[i] == "{", let (a, b) = parseBraces() { g = .repeated(g, min: a, max: b, commas: true) }
                else { g = .repeated(g, min: 1, max: .max, commas: true) }
            } else if c == "{", let (a, b) = parseBraces() {
                g = .repeated(g, min: a, max: b, commas: false)
            } else { break }
        }
        return g
    }

    private mutating func parseBraces() -> (Int, Int)? {
        guard i < s.count, s[i] == "{" else { return nil }
        guard let close = s[i...].firstIndex(of: "}") else { return nil }
        let body = String(s[(i + 1)..<close])
        i = close + 1
        let parts = body.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let a = Int(parts[0]) else { return nil }
        if parts.count == 1 { return (a, a) }
        if parts[1].isEmpty { return (a, .max) }
        guard let b = Int(parts[1]) else { return nil }
        return (a, b)
    }

    private mutating func parseTerm() -> Grammar? {
        skipWS()
        guard i < s.count else { return nil }
        let c = s[i]
        if c == "[" {
            i += 1
            let g = parseOneOf()
            skipWS()
            guard i < s.count, s[i] == "]" else { return nil }
            i += 1
            return g
        }
        if c == "<" {
            guard let close = s[i...].firstIndex(of: ">") else { return nil }
            var body = String(s[(i + 1)..<close]).trimmingCharacters(in: .whitespaces)
            i = close + 1
            if body.hasPrefix("'") {
                body = body.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                return .property(body)
            }
            var minV: Double?
            var maxV: Double?
            if let open = body.firstIndex(of: "[") {
                let range = body[body.index(after: open)...].dropLast()
                let parts = range.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                func num(_ t: String) -> Double? {
                    if t == "∞" || t == "inf" { return .infinity }
                    if t == "-∞" || t == "-inf" { return -.infinity }
                    return Double(t.filter { $0.isNumber || $0 == "." || $0 == "-" })
                }
                if parts.count == 2 { minV = num(parts[0]); maxV = num(parts[1]) }
                body = String(body[..<open]).trimmingCharacters(in: .whitespaces)
            }
            return .type(body, min: minV, max: maxV)
        }
        if c == "," || c == "/" { i += 1; return .literal(c) }
        if c == "'" {
            guard i + 2 < s.count, s[i + 2] == "'" else { return nil }
            let lit = s[i + 1]
            i += 3
            return .literal(lit)
        }
        // keyword or function
        var name = ""
        while i < s.count, s[i].isLetter || s[i].isNumber || s[i] == "-" || s[i] == "_" { name.append(s[i]); i += 1 }
        guard !name.isEmpty else { return nil }
        if i < s.count, s[i] == "(" {
            i += 1
            skipWS()
            var inner: Grammar = .empty
            if i < s.count, s[i] != ")" {
                guard let g = parseOneOf() else { return nil }
                inner = g
            }
            skipWS()
            guard i < s.count, s[i] == ")" else { return nil }
            i += 1
            return .function(name.lowercased(), inner)
        }
        return .keyword(name.lowercased())
    }
}

// MARK: - Matcher

nonisolated struct GrammarMatcher {
    typealias Tokens = [CSSComponent]

    func matchesAll(_ g: Grammar, _ t: Tokens) -> Bool {
        match(g, t, 0).contains(t.count)
    }

    /// Every end index `g` can reach from `i` (deduplicated, ascending).
    func match(_ g: Grammar, _ t: Tokens, _ i: Int) -> [Int] {
        switch g {
        case .empty:
            return [i]
        case .keyword(let k):
            guard i < t.count, case .ident(let v) = t[i], v == k else { return [] }
            return [i + 1]
        case .literal(let c):
            guard i < t.count, case .delim(let d) = t[i], d == c else { return [] }
            return [i + 1]
        case .function(let name, let inner):
            guard i < t.count, case .function(let n, let args) = t[i], n == name else { return [] }
            let a = args.filter { !$0.isWhitespace }
            return match(inner, a, 0).contains(a.count) ? [i + 1] : []
        case .type(let name, let lo, let hi):
            return matchType(name, lo, hi, t, i)
        case .property(let name):
            guard let entry = CSSPropertyGrammar.propertyGrammar(name), let pg = entry else {
                assertionFailure("CSSPropertyGrammar: <'\(name)'> has no grammar")
                return []
            }
            return match(pg, t, i)
        case .sequence(let items):
            var pos: [Int] = [i]
            for item in items {
                var next = Set<Int>()
                for p in pos { next.formUnion(match(item, t, p)) }
                if next.isEmpty { return [] }
                pos = next.sorted()
            }
            return pos
        case .oneOf(let items):
            var out = Set<Int>()
            for item in items { out.formUnion(match(item, t, i)) }
            return out.sorted()
        case .anyOrder(let items):
            var out = Set<Int>()
            permute(items, used: 0, t, i, requireAll: false, into: &out)
            return out.sorted()
        case .allOrder(let items):
            var out = Set<Int>()
            permute(items, used: 0, t, i, requireAll: true, into: &out)
            return out.sorted()
        case .repeated(let inner, let lo, let hi, let commas):
            // Every repetition consumes at least one component, so the loop is
            // bounded by the token count.
            var out = Set<Int>()
            if lo == 0 { out.insert(i) }
            var frontier: Set<Int> = [i]
            var count = 0
            while !frontier.isEmpty, count < hi {
                var next = Set<Int>()
                for p in frontier {
                    var start = p
                    if commas, count > 0 {
                        guard p < t.count, case .delim(",") = t[p] else { continue }
                        start = p + 1
                    }
                    for e in match(inner, t, start) where e > start { next.insert(e) }
                }
                count += 1
                if count >= lo { out.formUnion(next) }
                frontier = next
            }
            return out.sorted()
        }
    }

    private func permute(_ items: [Grammar], used: Int, _ t: Tokens, _ i: Int, requireAll: Bool, into out: inout Set<Int>) {
        for (k, item) in items.enumerated() where used & (1 << k) == 0 {
            for e in match(item, t, i) {
                let u = used | (1 << k)
                if !requireAll || u == (1 << items.count) - 1 { out.insert(e) }
                if u != (1 << items.count) - 1 { permute(items, used: u, t, e, requireAll: requireAll, into: &out) }
            }
        }
    }

    // MARK: Types

    private func matchType(_ name: String, _ lo: Double?, _ hi: Double?, _ t: Tokens, _ i: Int) -> [Int] {
        if let g = CSSPropertyGrammar.typeGrammar(name) {
            return match(g, t, i)
        }
        guard i < t.count else { return [] }
        let tok = t[i]
        let ok: Bool
        switch name {
        case "length": ok = numeric(tok, want: .length, percent: false, lo, hi, zeroOK: true)
        case "length-percentage": ok = numeric(tok, want: .length, percent: true, lo, hi, zeroOK: true)
        case "percentage": ok = numeric(tok, want: .percent, percent: false, lo, hi, zeroOK: false)
        case "number": ok = numeric(tok, want: .number, percent: false, lo, hi, zeroOK: false)
        case "integer": ok = numeric(tok, want: .integer, percent: false, lo, hi, zeroOK: false)
        case "angle": ok = numeric(tok, want: .angle, percent: false, lo, hi, zeroOK: false)
        case "angle-percentage": ok = numeric(tok, want: .angle, percent: true, lo, hi, zeroOK: false)
        case "zero":
            if case .number(let v, _) = tok { ok = v == 0 } else { ok = false }
        case "time": ok = numeric(tok, want: .time, percent: false, lo, hi, zeroOK: false)
        case "resolution": ok = numeric(tok, want: .resolution, percent: false, lo, hi, zeroOK: false)
        case "flex": ok = numeric(tok, want: .flex, percent: false, lo, hi, zeroOK: false)
        case "string":
            if case .string = tok { ok = true } else { ok = false }
        case "url":
            switch tok {
            case .url: ok = true
            case .function(let n, let args) where n == "url" || n == "src":
                let a = args.filter { !$0.isWhitespace }
                if a.count == 1, case .string = a[0] { ok = true } else { ok = false }
            default: ok = false
            }
        case "ident":
            if case .ident = tok { ok = true } else { ok = false }
        case "any-value":
            ok = true
        case "any-math":
            if case .function(let n, _) = tok { ok = CSSValueGrammarData.mathFunctions.contains(n) } else { ok = false }
        case "container-name-ident":
            if case .ident(let v) = tok {
                ok = !CSSValueGrammarData.customIdentExcluded.contains(v) && !["none", "and", "not", "or"].contains(v)
            } else { ok = false }
        case "will-change-ident":
            if case .ident(let v) = tok {
                ok = !CSSValueGrammarData.customIdentExcluded.contains(v)
                    && !["will-change", "none", "all", "auto", "scroll-position", "contents"].contains(v)
            } else { ok = false }
        case "transition-ident":
            if case .ident(let v) = tok { ok = !CSSValueGrammarData.customIdentExcluded.contains(v) && v != "none" } else { ok = false }
        case "color-scheme-ident":
            if case .ident(let v) = tok { ok = !CSSValueGrammarData.customIdentExcluded.contains(v) && v != "normal" && v != "only" } else { ok = false }
        case "opentype-tag":
            if case .string(let v) = tok { ok = v.unicodeScalars.count == 4 && v.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E } } else { ok = false }
        case "view-transition-ident":
            if case .ident(let v) = tok { ok = !CSSValueGrammarData.customIdentExcluded.contains(v) && v != "none" } else { ok = false }
        case "family-first-ident":
            // A generic family keyword stands alone (`serif sans-serif` is invalid).
            if case .ident(let v) = tok {
                ok = !CSSValueGrammarData.customIdentExcluded.contains(v) && match(.type("generic-family", min: nil, max: nil), [tok], 0).isEmpty
            } else { ok = false }
        case "counter-name-ident":
            if case .ident(let v) = tok { ok = !CSSValueGrammarData.customIdentExcluded.contains(v) && v != "none" } else { ok = false }
        case "custom-ident":
            if case .ident(let v) = tok { ok = !CSSValueGrammarData.customIdentExcluded.contains(v) } else { ok = false }
        case "dashed-ident":
            if case .ident(let v) = tok { ok = v.hasPrefix("--") && v.count > 2 } else { ok = false }
        case "hex-color":
            if case .hash(let h, _) = tok {
                ok = [3, 4, 6, 8].contains(h.count) && h.unicodeScalars.allSatisfy { $0.properties.isASCIIHexDigit }
            } else { ok = false }
        case "named-color":
            if case .ident(let v) = tok { ok = CSSValueGrammarData.colorKeywords.contains(v) } else { ok = false }
        default:
            assertionFailure("CSSPropertyGrammar: unknown type <\(name)>")
            ok = false
        }
        return ok ? [i + 1] : []
    }

    // MARK: Numbers and math functions (Values 4 §10)

    enum Want { case length, percent, number, integer, angle, time, resolution, flex }

    private func numeric(_ tok: CSSComponent, want: Want, percent: Bool, _ lo: Double?, _ hi: Double?, zeroOK: Bool) -> Bool {
        func inRange(_ v: Double) -> Bool {
            if let lo, v < lo { return false }
            if let hi, v > hi { return false }
            return true
        }
        switch tok {
        case .number(let v, let isInt):
            switch want {
            case .number: return inRange(v)
            case .integer: return isInt && inRange(v)
            case .length: return zeroOK && v == 0
            default: return false
            }
        case .percentage(let v):
            return (want == .percent || percent) && inRange(v)
        case .dimension(let v, let unit):
            guard let base = CSSValueGrammarData.unitBase[unit] else { return false }
            switch want {
            case .length: return base == .length && inRange(v)
            case .angle: return base == .angle && inRange(v)
            case .time: return base == .time && inRange(v)
            case .resolution: return base == .resolution && inRange(v)
            case .flex: return base == .flex && inRange(v)
            default: return false
            }
        case .function(let name, let args) where CSSValueGrammarData.mathFunctions.contains(name):
            let resolve: MathBase? = percent ? mathBase(want) : nil
            guard let type = MathTypeChecker(percentResolvesTo: resolve).typeOf(function: name, args) else { return false }
            switch want {
            case .number, .integer: return type.isNumber
            case .percent: return type == MathType(.percent)
            default:
                guard let b = mathBase(want) else { return false }
                return type == MathType(b)
            }
        default:
            return false
        }
    }

    private func mathBase(_ want: Want) -> MathBase? {
        switch want {
        case .length: return .length
        case .angle: return .angle
        case .time: return .time
        case .resolution: return .resolution
        case .flex: return .flex
        case .percent: return .percent
        default: return nil
        }
    }
}

nonisolated enum MathBase: Int, CaseIterable { case length, angle, time, frequency, resolution, flex, percent }

/// A math expression's type (Values 4 §10.8): an exponent per base type.
nonisolated struct MathType: Equatable {
    var exponents: [Int] = Array(repeating: 0, count: MathBase.allCases.count)
    init() {}
    init(_ base: MathBase) { exponents[base.rawValue] = 1 }
    var isNumber: Bool { exponents.allSatisfy { $0 == 0 } }
    static func * (a: MathType, b: MathType) -> MathType {
        var r = MathType(); for k in 0..<r.exponents.count { r.exponents[k] = a.exponents[k] + b.exponents[k] }; return r
    }
    static func / (a: MathType, b: MathType) -> MathType {
        var r = MathType(); for k in 0..<r.exponents.count { r.exponents[k] = a.exponents[k] - b.exponents[k] }; return r
    }
}

/// Type-checks a math function (calc() and friends) without evaluating it.
nonisolated struct MathTypeChecker {
    /// The base a `%` stands for in this context (`<length-percentage>`: length);
    /// `nil` keeps it a percentage type.
    let percentResolvesTo: MathBase?

    func typeOf(function name: String, _ rawArgs: [CSSComponent]) -> MathType? {
        let args = splitCommas(rawArgs)
        switch name {
        case "calc", "-webkit-calc":
            guard args.count == 1 else { return nil }
            return sum(args[0])
        case "min", "max", "hypot":
            guard !args.isEmpty else { return nil }
            return sameTypes(args)
        case "clamp":
            guard args.count == 3 else { return nil }
            var found: MathType?
            for (k, a) in args.enumerated() {
                if isNone(a) { if k == 1 { return nil }; continue }
                guard let t = sum(a) else { return nil }
                if let f = found, f != t { return nil }
                found = t
            }
            return found
        case "round":
            var a = args
            if let first = a.first?.filter({ !$0.isWhitespace }), first.count == 1, case .ident(let s) = first[0],
               ["nearest", "up", "down", "to-zero"].contains(s) { a.removeFirst() }
            guard a.count == 1 || a.count == 2 else { return nil }
            guard let t = sameTypes(a) else { return nil }
            if a.count == 1, !t.isNumber { return nil }
            return t
        case "mod", "rem":
            guard args.count == 2 else { return nil }
            return sameTypes(args)
        case "abs":
            guard args.count == 1 else { return nil }
            return sum(args[0])
        case "sign":
            guard args.count == 1, sum(args[0]) != nil else { return nil }
            return MathType()
        case "sin", "cos", "tan":
            guard args.count == 1, let t = sum(args[0]), t.isNumber || t == MathType(.angle) else { return nil }
            return MathType()
        case "asin", "acos", "atan":
            guard args.count == 1, let t = sum(args[0]), t.isNumber else { return nil }
            return MathType(.angle)
        case "atan2":
            guard args.count == 2, sameTypes(args) != nil else { return nil }
            return MathType(.angle)
        case "pow":
            guard args.count == 2, let t = sameTypes(args), t.isNumber else { return nil }
            return t
        case "sqrt", "exp":
            guard args.count == 1, let t = sum(args[0]), t.isNumber else { return nil }
            return t
        case "log":
            guard args.count == 1 || args.count == 2, let t = sameTypes(args), t.isNumber else { return nil }
            return t
        default:
            return nil
        }
    }

    private func isNone(_ a: [CSSComponent]) -> Bool {
        let s = a.filter { !$0.isWhitespace }
        if s.count == 1, case .ident("none") = s[0] { return true }
        return false
    }

    private func sameTypes(_ args: [[CSSComponent]]) -> MathType? {
        var found: MathType?
        for a in args {
            guard let t = sum(a) else { return nil }
            if let f = found, f != t { return nil }
            found = t
        }
        return found
    }

    private func splitCommas(_ args: [CSSComponent]) -> [[CSSComponent]] {
        var out: [[CSSComponent]] = [[]]
        for a in args {
            if case .delim(",") = a { out.append([]) } else { out[out.count - 1].append(a) }
        }
        if out.count == 1, out[0].allSatisfy({ $0.isWhitespace }) { return [] }
        return out
    }

    /// `<calc-sum>`: products joined by ` + ` / ` - ` (whitespace required on both sides).
    private func sum(_ raw: [CSSComponent]) -> MathType? {
        // Trim outer whitespace.
        var toks = raw
        while let f = toks.first, f.isWhitespace { toks.removeFirst() }
        while let l = toks.last, l.isWhitespace { toks.removeLast() }
        guard !toks.isEmpty else { return nil }
        var terms: [[CSSComponent]] = [[]]
        var k = 0
        while k < toks.count {
            let tok = toks[k]
            if case .delim(let d) = tok, d == "+" || d == "-" {
                guard k > 0, toks[k - 1].isWhitespace, k + 1 < toks.count, toks[k + 1].isWhitespace else { return nil }
                terms.append([])
                k += 1
                continue
            }
            terms[terms.count - 1].append(tok)
            k += 1
        }
        var result: MathType?
        for term in terms {
            guard let t = product(term) else { return nil }
            if let r = result, r != t { return nil }
            result = t
        }
        return result
    }

    /// `<calc-product>`: values joined by `*` / `/`.
    private func product(_ raw: [CSSComponent]) -> MathType? {
        let toks = raw.filter { !$0.isWhitespace }
        guard !toks.isEmpty else { return nil }
        var result: MathType?
        var op: Character? = nil
        var expectValue = true
        for tok in toks {
            if case .delim(let d) = tok, d == "*" || d == "/" {
                guard !expectValue else { return nil }
                op = d; expectValue = true
                continue
            }
            guard expectValue, let t = value(tok) else { return nil }
            if let r = result {
                result = op == "/" ? r / t : r * t
            } else { result = t }
            expectValue = false
        }
        return expectValue ? nil : result
    }

    private func value(_ tok: CSSComponent) -> MathType? {
        switch tok {
        case .number: return MathType()
        case .percentage: return MathType(percentResolvesTo ?? .percent)
        case .dimension(_, let unit):
            guard let base = CSSValueGrammarData.unitBase[unit] else { return nil }
            return MathType(base)
        case .ident(let v):
            return ["e", "pi", "infinity", "-infinity", "nan"].contains(v) ? MathType() : nil
        case .block("(", let inner):
            return sum(inner)
        case .function(let name, let args) where CSSValueGrammarData.mathFunctions.contains(name):
            return typeOf(function: name, args)
        default:
            return nil
        }
    }
}
