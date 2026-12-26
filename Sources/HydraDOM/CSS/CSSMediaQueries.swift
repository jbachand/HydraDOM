import Foundation

// Media Queries 4/5 condition grammar and evaluation (image loading on live sites fix).
//
// The old `CSSParser.parseSingleMediaQuery` pulled `min-width: …`, `max-width: …`, … out of the query text with regexes
// and let everything else match. So Media Queries 4 **range syntax** — `@media screen and (width>=728px)`, which a news
// site's stylesheet is written in — matched on a 402 px phone: a news site's 276 px desktop ad band
// (`.ad-slot-header{min-height:276px; display:flex}`) painted as the two black bands at the top of the page, and every
// `or`, `not (…)`, `(hover: hover)`, `(pointer: fine)` query was just as wrong. This is the real grammar (MQ4 §3):
//
//   <media-query>      = <media-condition> | [ not | only ]? <media-type> [ and <media-condition-without-or> ]?
//   <media-condition>  = <media-not> | <media-in-parens> [ <media-and>* | <media-or>* ]
//   <media-in-parens>  = ( <media-condition> ) | ( <media-feature> ) | <general-enclosed>
//   <media-feature>    = <mf-plain> | <mf-boolean> | <mf-range>
//   <mf-range>         = <mf-name> <mf-comparison> <mf-value> | <mf-value> <mf-comparison> <mf-name>
//                      | <mf-value> <mf-lt> <mf-name> <mf-lt> <mf-value> | … <mf-gt> …
//
// evaluated with MQ4 §3.3's three-valued (Kleene) logic: an unknown feature, an invalid value
// or a `<general-enclosed>` is *unknown*, `not unknown` is unknown, and a query that ends up
// unknown is false. A query that does not parse is `not all` (§3.2), i.e. never matches —
// it is never dropped from its list (a dropped query used to make the whole list match).
//
// The environment is WebKit on iOS: touch (`hover: none`, `pointer: coarse`), scripting
// enabled, 8 bits per colour component, sRGB/P3 gamut, standard dynamic range, `display-mode:
// browser`; `width`/`height` are the viewport the stylesheets are evaluated with, `resolution`
// the device pixel ratio.

/// A parsed `<media-condition>`.
nonisolated public indirect enum CSSMediaCondition: Sendable {
    case feature(CSSMediaFeatureTest)
    case not(CSSMediaCondition)
    case and([CSSMediaCondition])
    case or([CSSMediaCondition])
    /// `<general-enclosed>` or an unknown / invalid feature: evaluates to unknown.
    case unknown

    /// Kleene evaluation; `nil` is *unknown*.
    func evaluate(_ viewport: CSSViewport) -> Bool? {
        switch self {
        case .feature(let test): return test.evaluate(viewport)
        case .not(let inner): return inner.evaluate(viewport).map { !$0 }
        case .and(let parts):
            var sawUnknown = false
            for part in parts {
                switch part.evaluate(viewport) {
                case .some(false): return false
                case .none: sawUnknown = true
                case .some(true): break
                }
            }
            return sawUnknown ? nil : true
        case .or(let parts):
            var sawUnknown = false
            for part in parts {
                switch part.evaluate(viewport) {
                case .some(true): return true
                case .none: sawUnknown = true
                case .some(false): break
                }
            }
            return sawUnknown ? nil : false
        case .unknown: return nil
        }
    }
}

/// One `<media-feature>` test, already validated against the feature's value type.
nonisolated public struct CSSMediaFeatureTest: Sendable {
    enum Comparison: Sendable { case lt, le, gt, ge, eq }

    enum Form: Sendable {
        /// `(name)`.
        case boolean
        /// `(name: value)` / `(min-name: value)` / `(max-name: value)` — stored as comparisons.
        /// A range form `(value < name <= value)` is stored the same way, as
        /// "feature <op> value" pairs that must all hold.
        case compare([(Comparison, CSSMediaValue)])
        /// `(name: keyword)` of a discrete feature.
        case keyword(String)
    }

    let feature: CSSMediaFeature
    let form: Form

    func evaluate(_ viewport: CSSViewport) -> Bool? {
        switch form {
        case .boolean:
            return feature.booleanValue(viewport)
        case .keyword(let word):
            return feature.matchesKeyword(word, viewport)
        case .compare(let pairs):
            guard let actual = feature.numericValue(viewport) else { return nil }
            for (op, value) in pairs {
                guard let expected = value.resolved(for: feature.valueType, viewport) else { return nil }
                let ok: Bool
                switch op {
                case .lt: ok = actual < expected
                case .le: ok = actual <= expected
                case .gt: ok = actual > expected
                case .ge: ok = actual >= expected
                case .eq: ok = actual == expected
                }
                if !ok { return false }
            }
            return true
        }
    }
}

/// An `<mf-value>`: a number with its unit (resolved at evaluation), a ratio, or a keyword.
nonisolated enum CSSMediaValue: Sendable {
    case dimension(Double, unit: String)
    case ratio(Double, Double)
    case ident(String)
    /// A math function (`calc()`, `min()`, `max()`, `clamp()`; Values 4 §10) in place of the number / dimension — MQ4
    /// §2.4 values are the ordinary `<length>`, `<resolution>`, `<number>`… types, which include math functions. a
    /// mobile theme (a reference site) writes its breakpoints as `(max-width: calc(1120px - 1px))`.
    case calc(CSSMediaCalc)
    /// `<ratio>` with a math function on either side: `calc(16 / 2) / 9`.
    case calcRatio(CSSMediaCalc, CSSMediaCalc)

    /// The value in the feature's canonical unit (px, dppx, a plain number, a ratio as a
    /// number), or nil when the value does not fit the feature's type (→ unknown).
    func resolved(for type: CSSMediaFeature.ValueType, _ viewport: CSSViewport) -> Double? {
        switch (type, self) {
        case (.length, .dimension(let v, let unit)):
            switch unit {
            case "px": return v
            case "": return v == 0 ? 0 : nil        // a unitless length must be 0
            case "em", "rem": return v * 16          // MQ4 §1.3: the initial font size
            case "ex": return v * 8
            case "ch": return v * 8
            case "in": return v * 96
            case "cm": return v * 96 / 2.54
            case "mm": return v * 96 / 25.4
            case "q": return v * 96 / 101.6
            case "pt": return v * 96 / 72
            case "pc": return v * 16
            case "vw", "svw", "lvw", "dvw", "vi": return v * viewport.width / 100
            case "vh", "svh", "lvh", "dvh", "vb": return v * viewport.height / 100
            case "vmin": return v * min(viewport.width, viewport.height) / 100
            case "vmax": return v * max(viewport.width, viewport.height) / 100
            default: return nil
            }
        case (.resolution, .dimension(let v, let unit)):
            switch unit {
            case "dppx", "x": return v
            case "dpi": return v / 96
            case "dpcm": return v * 2.54 / 96
            default: return nil
            }
        case (.ratio, .ratio(let a, let b)):
            return b == 0 ? (a == 0 ? nil : .infinity) : a / b
        case (.ratio, .dimension(let v, let unit)) where unit.isEmpty:
            return v
        case (.number, .dimension(let v, let unit)) where unit.isEmpty:
            return v
        case (.integer, .dimension(let v, let unit)) where unit.isEmpty && v == v.rounded():
            return v
        case (_, .calc(let expr)):
            return expr.resolved(for: type, viewport)
        case (.ratio, .calcRatio(let a, let b)):
            guard let x = a.resolved(for: .number, viewport), let y = b.resolved(for: .number, viewport),
                  x >= 0, y >= 0 else { return nil }
            return y == 0 ? (x == 0 ? nil : .infinity) : x / y
        default:
            return nil
        }
    }
}

/// A math function in a media feature value (Values 4 §10), kept unresolved because
/// viewport units resolve at evaluation. Typed like Values 4 §10.8 for the one dimension a
/// feature can take: lengths (px), resolutions (dppx) or plain numbers.
nonisolated indirect enum CSSMediaCalc: Sendable {
    case leaf(Double, unit: String)
    case sum(CSSMediaCalc, CSSMediaCalc, subtract: Bool)
    case product(CSSMediaCalc, CSSMediaCalc)
    case quotient(CSSMediaCalc, CSSMediaCalc)
    case minimum([CSSMediaCalc])
    case maximum([CSSMediaCalc])
    case clamp(CSSMediaCalc, CSSMediaCalc, CSSMediaCalc)

    /// (value, isDimension): a dimension is in the feature's canonical unit.
    private func evaluate(_ type: CSSMediaFeature.ValueType, _ viewport: CSSViewport) -> (Double, Bool)? {
        switch self {
        case .leaf(let v, let unit):
            if unit.isEmpty { return (v, false) }
            guard type == .length || type == .resolution,
                  let r = CSSMediaValue.dimension(v, unit: unit).resolved(for: type, viewport) else { return nil }
            return (r, true)
        case .sum(let a, let b, let subtract):
            guard let x = a.evaluate(type, viewport), let y = b.evaluate(type, viewport), x.1 == y.1 else { return nil }
            return (subtract ? x.0 - y.0 : x.0 + y.0, x.1)
        case .product(let a, let b):
            guard let x = a.evaluate(type, viewport), let y = b.evaluate(type, viewport), !(x.1 && y.1) else { return nil }
            return (x.0 * y.0, x.1 || y.1)
        case .quotient(let a, let b):
            // <dimension> / <number>, <number> / <number>, and <dimension> / <same dimension> = <number>.
            guard let x = a.evaluate(type, viewport), let y = b.evaluate(type, viewport), !( !x.1 && y.1) else { return nil }
            return (x.0 / y.0, x.1 && !y.1)
        case .minimum(let args), .maximum(let args):
            var result: (Double, Bool)?
            for arg in args {
                guard let v = arg.evaluate(type, viewport) else { return nil }
                if let r = result {
                    guard r.1 == v.1 else { return nil }
                    if case .minimum = self { result = (min(r.0, v.0), r.1) } else { result = (max(r.0, v.0), r.1) }
                } else {
                    result = v
                }
            }
            return result
        case .clamp(let lo, let val, let hi):
            guard let l = lo.evaluate(type, viewport), let v = val.evaluate(type, viewport),
                  let h = hi.evaluate(type, viewport), l.1 == v.1, v.1 == h.1 else { return nil }
            return (max(l.0, min(v.0, h.0)), v.1)
        }
    }

    /// The value in the feature's canonical unit, or nil when its type does not fit (→ unknown).
    func resolved(for type: CSSMediaFeature.ValueType, _ viewport: CSSViewport) -> Double? {
        guard let result = evaluate(type, viewport), !result.0.isNaN else { return nil }
        let (v, isDimension) = result
        switch type {
        case .length, .resolution: return isDimension ? v : nil
        case .number, .ratio: return isDimension ? nil : v
        case .integer: return isDimension ? nil : v.rounded()   // Values 4 §10.9: round to the nearest integer
        case .keyword: return nil
        }
    }
}

/// The media features WebKit iOS knows, with their values in this environment.
nonisolated enum CSSMediaFeature: Sendable {
    case width, height, deviceWidth, deviceHeight, aspectRatio, deviceAspectRatio
    case resolution, webkitDevicePixelRatio, color, colorIndex, monochrome, grid
    case orientation, hover, anyHover, pointer, anyPointer, prefersColorScheme
    case prefersReducedMotion, prefersContrast, prefersReducedTransparency, forcedColors
    case invertedColors, scripting, update, displayMode, colorGamut, dynamicRange
    case videoDynamicRange, overflowBlock, overflowInline, webkitTransform3D

    enum ValueType: Sendable { case length, resolution, ratio, number, integer, keyword }

    static func named(_ name: String) -> CSSMediaFeature? {
        switch name {
        case "width": return .width
        case "height": return .height
        case "device-width": return .deviceWidth
        case "device-height": return .deviceHeight
        case "aspect-ratio": return .aspectRatio
        case "device-aspect-ratio": return .deviceAspectRatio
        case "resolution": return .resolution
        case "-webkit-device-pixel-ratio": return .webkitDevicePixelRatio
        case "color": return .color
        case "color-index": return .colorIndex
        case "monochrome": return .monochrome
        case "grid": return .grid
        case "orientation": return .orientation
        case "hover": return .hover
        case "any-hover": return .anyHover
        case "pointer": return .pointer
        case "any-pointer": return .anyPointer
        case "prefers-color-scheme": return .prefersColorScheme
        case "prefers-reduced-motion": return .prefersReducedMotion
        case "prefers-contrast": return .prefersContrast
        case "prefers-reduced-transparency": return .prefersReducedTransparency
        case "forced-colors": return .forcedColors
        case "inverted-colors": return .invertedColors
        case "scripting": return .scripting
        case "update": return .update
        case "display-mode": return .displayMode
        case "color-gamut": return .colorGamut
        case "dynamic-range": return .dynamicRange
        case "video-dynamic-range": return .videoDynamicRange
        case "overflow-block": return .overflowBlock
        case "overflow-inline": return .overflowInline
        case "-webkit-transform-3d": return .webkitTransform3D
        default: return nil
        }
    }

    var valueType: ValueType {
        switch self {
        case .width, .height, .deviceWidth, .deviceHeight: return .length
        case .aspectRatio, .deviceAspectRatio: return .ratio
        case .resolution: return .resolution
        case .webkitDevicePixelRatio: return .number
        case .color, .colorIndex, .monochrome, .grid, .webkitTransform3D: return .integer
        default: return .keyword
        }
    }

    /// Range features accept `min-`/`max-` and the range syntax (`grid` and the
    /// transform-3d flag are discrete integers: no prefixes).
    var isRange: Bool {
        switch self {
        case .grid, .webkitTransform3D: return false
        default: return valueType != .keyword
        }
    }

    func numericValue(_ v: CSSViewport) -> Double? {
        switch self {
        case .width: return v.width
        case .height: return v.height
        case .aspectRatio: return v.height == 0 ? .infinity : v.width / v.height
        // `device-*` are the *screen* (MQ4 §4.7-4.9; WebKit iOS: 402x874 on a 402-pt
        // iPhone, whatever the viewport), from the active DeviceProfile — they used to
        // answer the viewport (device-height 724). Device profile fix, 2026-09-30.
        case .deviceWidth: return Double(DeviceProfile.active.screenWidth)
        case .deviceHeight: return Double(DeviceProfile.active.screenHeight)
        case .deviceAspectRatio:
            let d = DeviceProfile.active
            return d.screenHeight == 0 ? .infinity : Double(d.screenWidth) / Double(d.screenHeight)
        case .resolution, .webkitDevicePixelRatio: return v.devicePixelRatio
        case .color: return 8
        case .colorIndex, .monochrome, .grid: return 0
        case .webkitTransform3D: return 1
        default: return nil
        }
    }

    /// The keyword the environment has for a discrete feature.
    private func keyword(_ v: CSSViewport) -> String? {
        switch self {
        case .orientation: return v.orientation == .portrait ? "portrait" : "landscape"
        case .hover, .anyHover: return DeviceProfile.active.coarsePointer ? "none" : "hover"
        case .pointer, .anyPointer: return DeviceProfile.active.coarsePointer ? "coarse" : "fine"
        case .prefersColorScheme: return v.colorScheme == .dark ? "dark" : "light"
        case .prefersReducedMotion: return v.prefersReducedMotion ? "reduce" : "no-preference"
        case .prefersContrast, .prefersReducedTransparency: return "no-preference"
        case .forcedColors, .invertedColors: return "none"
        case .scripting: return "enabled"
        case .update: return "fast"
        case .displayMode: return "browser"
        case .dynamicRange, .videoDynamicRange: return "standard"
        case .overflowBlock, .overflowInline: return "scroll"
        default: return nil
        }
    }

    /// The keywords that are valid values of a discrete feature (anything else → unknown).
    private var keywords: Set<String> {
        switch self {
        case .orientation: return ["portrait", "landscape"]
        case .hover, .anyHover: return ["none", "hover"]
        case .pointer, .anyPointer: return ["none", "coarse", "fine"]
        case .prefersColorScheme: return ["light", "dark"]
        case .prefersReducedMotion, .prefersReducedTransparency: return ["no-preference", "reduce"]
        case .prefersContrast: return ["no-preference", "more", "less", "custom"]
        case .forcedColors: return ["none", "active"]
        case .invertedColors: return ["none", "inverted"]
        case .scripting: return ["none", "initial-only", "enabled"]
        case .update: return ["none", "slow", "fast"]
        case .displayMode: return ["fullscreen", "standalone", "minimal-ui", "browser", "picture-in-picture"]
        case .colorGamut: return ["srgb", "p3", "rec2020"]
        case .dynamicRange, .videoDynamicRange: return ["standard", "high"]
        case .overflowBlock: return ["none", "scroll", "paged"]
        case .overflowInline: return ["none", "scroll"]
        default: return []
        }
    }

    func isValidKeyword(_ word: String) -> Bool { keywords.contains(word) }

    func matchesKeyword(_ word: String, _ v: CSSViewport) -> Bool? {
        guard isValidKeyword(word) else { return nil }
        // An iPhone display covers sRGB and Display P3, not Rec. 2020 (WebKit `color-gamut`).
        if self == .colorGamut { return word == "srgb" || word == "p3" }
        return keyword(v) == word
    }

    /// MQ4 §2.4.2 boolean context: true unless the value is 0 / `none` / `no-preference`.
    func booleanValue(_ v: CSSViewport) -> Bool? {
        if let n = numericValue(v) { return n != 0 }
        if self == .colorGamut { return true }
        guard let k = keyword(v) else { return nil }
        return k != "none" && k != "no-preference"
    }
}

// MARK: - Parsing

nonisolated enum CSSMediaQueryGrammar {
    enum Token: Equatable {
        case ident(String)
        case number(Double, unit: String)
        case function(String)        // `name(`
        case open, close, colon, slash, comma
        case lt, le, gt, ge, eq
        case other(Character)
    }

    static func tokenize(_ text: String) -> [Token] {
        let chars = Array(text)
        var tokens: [Token] = []
        var i = 0
        func isNameStart(_ c: Character) -> Bool { c.isLetter || c == "_" || c == "-" || !c.isASCII }
        func isName(_ c: Character) -> Bool { isNameStart(c) || c.isNumber }
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {   // comment
                i += 2
                while i + 1 < chars.count, !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
                continue
            }
            let startsNumber: Bool = {
                if c.isASCII, c.isNumber { return true }
                if c == ".", i + 1 < chars.count, chars[i + 1].isASCII, chars[i + 1].isNumber { return true }
                if c == "+" || c == "-", i + 1 < chars.count {
                    let n = chars[i + 1]
                    if n.isASCII && n.isNumber { return true }
                    if n == ".", i + 2 < chars.count, chars[i + 2].isASCII, chars[i + 2].isNumber { return true }
                }
                return false
            }()
            if startsNumber {
                var j = i
                if chars[j] == "+" || chars[j] == "-" { j += 1 }
                while j < chars.count, chars[j].isASCII, chars[j].isNumber { j += 1 }
                if j < chars.count, chars[j] == ".", j + 1 < chars.count, chars[j + 1].isASCII, chars[j + 1].isNumber {
                    j += 1
                    while j < chars.count, chars[j].isASCII, chars[j].isNumber { j += 1 }
                }
                if j < chars.count, chars[j] == "e" || chars[j] == "E" {
                    var k = j + 1
                    if k < chars.count, chars[k] == "+" || chars[k] == "-" { k += 1 }
                    if k < chars.count, chars[k].isASCII, chars[k].isNumber {
                        while k < chars.count, chars[k].isASCII, chars[k].isNumber { k += 1 }
                        j = k
                    }
                }
                let value = Double(String(chars[i..<j])) ?? 0
                var unitEnd = j
                if j < chars.count, chars[j] == "%" { unitEnd = j + 1 }
                else { while unitEnd < chars.count, isName(chars[unitEnd]) { unitEnd += 1 } }
                tokens.append(.number(value, unit: String(chars[j..<unitEnd]).lowercased()))
                i = unitEnd
                continue
            }
            if isNameStart(c) {
                var j = i
                while j < chars.count, isName(chars[j]) { j += 1 }
                let name = String(chars[i..<j]).lowercased()
                if j < chars.count, chars[j] == "(" {
                    tokens.append(.function(name)); i = j + 1
                } else {
                    tokens.append(.ident(name)); i = j
                }
                continue
            }
            switch c {
            case "(": tokens.append(.open)
            case ")": tokens.append(.close)
            case ":": tokens.append(.colon)
            case "/": tokens.append(.slash)
            case ",": tokens.append(.comma)
            case "=": tokens.append(.eq)
            case "<":
                if i + 1 < chars.count, chars[i + 1] == "=" { tokens.append(.le); i += 1 } else { tokens.append(.lt) }
            case ">":
                if i + 1 < chars.count, chars[i + 1] == "=" { tokens.append(.ge); i += 1 } else { tokens.append(.gt) }
            default: tokens.append(.other(c))
            }
            i += 1
        }
        return tokens
    }

    /// Splits a media query list on top-level commas (MQ4 §3.1); an empty entry is dropped.
    static func splitList(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        for ch in text {
            if ch == "(" { depth += 1 }
            if ch == ")" { depth = max(0, depth - 1) }
            if ch == ",", depth == 0 { parts.append(current); current = ""; continue }
            current.append(ch)
        }
        parts.append(current)
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Parses one `<media-query>`; nil when it is malformed (the caller makes that `not all`).
    static func parseQuery(_ text: String) -> (negated: Bool, type: CSSMediaQuery.MediaType, condition: CSSMediaCondition?)? {
        var p = Parser(tokens: tokenize(text))
        guard !p.atEnd else { return nil }
        // <media-condition> form: starts with `(`, a function, or `not (`.
        if p.startsCondition {
            guard let cond = p.parseCondition(allowOr: true), p.atEnd else { return nil }
            return (false, .all, cond)
        }
        var negated = false
        if case .ident(let w)? = p.peek, w == "not" || w == "only" {
            negated = (w == "not")
            p.advance()
        }
        guard case .ident(let typeWord)? = p.peek,
              !["and", "or", "not", "only", "layer"].contains(typeWord) else { return nil }
        p.advance()
        let type: CSSMediaQuery.MediaType
        switch typeWord {
        case "all": type = .all
        case "screen": type = .screen
        case "print": type = .print
        default: type = .unknown
        }
        if p.atEnd { return (negated, type, nil) }
        guard case .ident("and")? = p.peek else { return nil }
        p.advance()
        guard let cond = p.parseCondition(allowOr: false), p.atEnd else { return nil }
        return (negated, type, cond)
    }

    struct Parser {
        let tokens: [Token]
        var pos = 0

        init(tokens: [Token]) { self.tokens = tokens }

        var atEnd: Bool { pos >= tokens.count }
        var peek: Token? { pos < tokens.count ? tokens[pos] : nil }
        mutating func advance() { pos += 1 }

        var startsCondition: Bool {
            switch peek {
            case .open?, .function?: return true
            case .ident("not")?:
                if pos + 1 < tokens.count {
                    switch tokens[pos + 1] { case .open, .function: return true; default: return false }
                }
                return false
            default: return false
            }
        }

        mutating func parseCondition(allowOr: Bool) -> CSSMediaCondition? {
            if case .ident("not")? = peek {
                advance()
                guard let inner = parseInParens() else { return nil }
                return .not(inner)
            }
            guard let first = parseInParens() else { return nil }
            guard case .ident(let joiner)? = peek, joiner == "and" || (joiner == "or" && allowOr) else {
                return first
            }
            var parts = [first]
            while case .ident(let w)? = peek, w == joiner {
                advance()
                guard let next = parseInParens() else { return nil }
                parts.append(next)
            }
            // `a and b or c` without parentheses is invalid.
            if case .ident(let w)? = peek, w == "and" || w == "or" { return nil }
            return joiner == "and" ? .and(parts) : .or(parts)
        }

        /// `( <media-condition> )`, `( <media-feature> )`, or `<general-enclosed>` (unknown).
        mutating func parseInParens() -> CSSMediaCondition? {
            if case .function? = peek {
                advance()
                return skipToClose() ? .unknown : nil
            }
            guard case .open? = peek else { return nil }
            advance()
            // A nested condition?
            let save = pos
            if startsCondition, let inner = parseCondition(allowOr: true), case .close? = peek {
                advance()
                return inner
            }
            pos = save
            // The tokens of the feature, up to the matching `)`.
            var depth = 0
            var inner: [Token] = []
            while let t = peek {
                if t == .open || { if case .function = t { return true } else { return false } }() { depth += 1 }
                if t == .close {
                    if depth == 0 { break }
                    depth -= 1
                }
                inner.append(t)
                advance()
            }
            guard case .close? = peek else { return nil }
            advance()
            if let test = Self.parseFeature(inner) { return .feature(test) }
            return .unknown   // <general-enclosed>: unknown feature, bad value, …
        }

        mutating func skipToClose() -> Bool {
            var depth = 0
            while let t = peek {
                advance()
                if t == .open { depth += 1; continue }
                if case .function = t { depth += 1; continue }
                if t == .close {
                    if depth == 0 { return true }
                    depth -= 1
                }
            }
            return false
        }

        static let mathFunctionsDisabled = ProcessInfo.processInfo.environment["HYDRADOM_MQ_CALC"] == "0"

        static func parseValue(_ tokens: ArraySlice<Token>) -> CSSMediaValue? {
            let t = Array(tokens)
            if t.count == 1 {
                switch t[0] {
                case .number(let v, let unit): return .dimension(v, unit: unit)
                case .ident(let w): return .ident(w)
                default: return nil
                }
            }
            if t.count == 3, case .number(let a, unit: "") = t[0], t[1] == .slash, case .number(let b, unit: "") = t[2],
               a >= 0, b >= 0 {
                return .ratio(a, b)
            }
            // A math function, alone or on either side of a ratio's `/`. A/B: `HYDRADOM_MQ_CALC=0` makes
            // them unknown again (the state between the MQ4 evaluator and the calc() fix).
            if Self.mathFunctionsDisabled { return nil }
            var calc = CSSMediaCalcParser(tokens: t)
            guard let first = calc.parseValueTerm() else { return nil }
            if calc.atEnd {
                if case .leaf = first { return nil }
                return .calc(first)
            }
            guard calc.peek == .slash else { return nil }
            calc.pos += 1
            guard let second = calc.parseValueTerm(), calc.atEnd else { return nil }
            return .calcRatio(first, second)
        }

        static func comparison(_ t: Token) -> CSSMediaFeatureTest.Comparison? {
            switch t {
            case .lt: return .lt
            case .le: return .le
            case .gt: return .gt
            case .ge: return .ge
            case .eq: return .eq
            default: return nil
            }
        }

        static func flipped(_ c: CSSMediaFeatureTest.Comparison) -> CSSMediaFeatureTest.Comparison {
            switch c {
            case .lt: return .gt
            case .le: return .ge
            case .gt: return .lt
            case .ge: return .le
            case .eq: return .eq
            }
        }

        /// A feature with a valid value for its type, or nil (→ unknown).
        static func parseFeature(_ t: [Token]) -> CSSMediaFeatureTest? {
            guard !t.isEmpty else { return nil }
            // (name)
            if t.count == 1, case .ident(let name) = t[0] {
                guard let f = CSSMediaFeature.named(name) else { return nil }
                return CSSMediaFeatureTest(feature: f, form: .boolean)
            }
            // (name: value), (min-name: value), (max-name: value)
            if t.count >= 3, case .ident(let rawName) = t[0], t[1] == .colon {
                var name = rawName
                var op: CSSMediaFeatureTest.Comparison = .eq
                for (prefix, c) in [("min-", CSSMediaFeatureTest.Comparison.ge), ("max-", .le),
                                    ("-webkit-min-", .ge), ("-webkit-max-", .le)] where rawName.hasPrefix(prefix) {
                    let rest = String(rawName.dropFirst(prefix.count))
                    let candidate = prefix.hasPrefix("-webkit-") ? "-webkit-" + rest : rest
                    if CSSMediaFeature.named(candidate) != nil { name = candidate; op = c; break }
                }
                guard let f = CSSMediaFeature.named(name), let value = parseValue(t[2...]) else { return nil }
                if op != .eq, !f.isRange { return nil }
                if f.valueType == .keyword {
                    guard case .ident(let word) = value, f.isValidKeyword(word) else { return nil }
                    return CSSMediaFeatureTest(feature: f, form: .keyword(word))
                }
                guard value.resolvedTypeIsValid(for: f) else { return nil }
                return CSSMediaFeatureTest(feature: f, form: .compare([(op, value)]))
            }
            // Range forms: split on comparison operators.
            var segments: [ArraySlice<Token>] = []
            var ops: [CSSMediaFeatureTest.Comparison] = []
            var start = 0
            for (i, tok) in t.enumerated() {
                if let c = comparison(tok) {
                    segments.append(t[start..<i]); ops.append(c); start = i + 1
                }
            }
            segments.append(t[start..<t.count])
            guard ops.count == 1 || ops.count == 2 else { return nil }
            func featureName(_ s: ArraySlice<Token>) -> CSSMediaFeature? {
                guard s.count == 1, case .ident(let n) = s.first! else { return nil }
                return CSSMediaFeature.named(n)
            }
            if ops.count == 1 {
                if let f = featureName(segments[0]), f.isRange, let v = parseValue(segments[1]), v.resolvedTypeIsValid(for: f) {
                    return CSSMediaFeatureTest(feature: f, form: .compare([(ops[0], v)]))
                }
                if let f = featureName(segments[1]), f.isRange, let v = parseValue(segments[0]), v.resolvedTypeIsValid(for: f) {
                    return CSSMediaFeatureTest(feature: f, form: .compare([(flipped(ops[0]), v)]))
                }
                return nil
            }
            // value op name op value: both `<`/`<=` or both `>`/`>=`.
            let lessish: Set<CSSMediaFeatureTest.Comparison> = [.lt, .le]
            let greaterish: Set<CSSMediaFeatureTest.Comparison> = [.gt, .ge]
            guard (lessish.contains(ops[0]) && lessish.contains(ops[1]))
                    || (greaterish.contains(ops[0]) && greaterish.contains(ops[1])),
                  let f = featureName(segments[1]), f.isRange,
                  let a = parseValue(segments[0]), let b = parseValue(segments[2]),
                  a.resolvedTypeIsValid(for: f), b.resolvedTypeIsValid(for: f) else { return nil }
            return CSSMediaFeatureTest(feature: f, form: .compare([(flipped(ops[0]), a), (ops[1], b)]))
        }
    }
}

/// Values 4 §10.1 math function syntax over the media query tokens (whitespace is already
/// dropped; the tokenizer makes `1px -1px` a negative number and `1px-1px` one bad unit, so
/// `+`/`-` without the white space CSS requires never reach the operator position).
nonisolated struct CSSMediaCalcParser {
    typealias Token = CSSMediaQueryGrammar.Token
    let tokens: [Token]
    var pos = 0

    init(tokens: [Token]) { self.tokens = tokens }

    var atEnd: Bool { pos >= tokens.count }
    var peek: Token? { pos < tokens.count ? tokens[pos] : nil }

    /// An `<mf-value>` term: a plain number / dimension or a math function.
    mutating func parseValueTerm() -> CSSMediaCalc? {
        switch peek {
        case .number(let v, let unit)?:
            pos += 1
            return .leaf(v, unit: unit)
        case .function(let name)?:
            pos += 1
            return parseFunction(name)
        default:
            return nil
        }
    }

    /// The arguments of `name(` up to and including its `)`.
    private mutating func parseFunction(_ name: String) -> CSSMediaCalc? {
        var args: [CSSMediaCalc] = []
        while true {
            guard let arg = parseSum() else { return nil }
            args.append(arg)
            if peek == .comma { pos += 1; continue }
            guard peek == .close else { return nil }
            pos += 1
            break
        }
        switch name {
        case "calc", "-webkit-calc": return args.count == 1 ? args[0] : nil
        case "min": return .minimum(args)
        case "max": return .maximum(args)
        case "clamp": return args.count == 3 ? .clamp(args[0], args[1], args[2]) : nil
        default: return nil
        }
    }

    private mutating func parseSum() -> CSSMediaCalc? {
        guard var result = parseProduct() else { return nil }
        while true {
            let subtract: Bool
            switch peek {
            case .other("+")?: subtract = false
            case .ident("-")?: subtract = true
            default: return result
            }
            pos += 1
            guard let rhs = parseProduct() else { return nil }
            result = .sum(result, rhs, subtract: subtract)
        }
    }

    private mutating func parseProduct() -> CSSMediaCalc? {
        guard var result = parseOperand() else { return nil }
        while true {
            switch peek {
            case .other("*")?:
                pos += 1
                guard let rhs = parseOperand() else { return nil }
                result = .product(result, rhs)
            case .slash?:
                pos += 1
                guard let rhs = parseOperand() else { return nil }
                result = .quotient(result, rhs)
            default:
                return result
            }
        }
    }

    private mutating func parseOperand() -> CSSMediaCalc? {
        switch peek {
        case .open?:
            pos += 1
            guard let inner = parseSum(), peek == .close else { return nil }
            pos += 1
            return inner
        case .ident(let word)?:
            // Values 4 §10.7.1 numeric constants.
            let constants: [String: Double] = ["pi": .pi, "e": M_E, "infinity": .infinity, "-infinity": -.infinity]
            guard let v = constants[word] else { return nil }
            pos += 1
            return .leaf(v, unit: "")
        default:
            return parseValueTerm()
        }
    }
}

nonisolated extension CSSMediaValue {
    /// Whether the value has the feature's type (units are checked; viewport units resolve later).
    func resolvedTypeIsValid(for feature: CSSMediaFeature) -> Bool {
        resolved(for: feature.valueType, CSSViewport(width: 100, height: 100)) != nil
    }
}
