import Foundation
import Synchronization
import CoreGraphics

// MARK: - CSS Values 4 §10 math functions
//
// `calc()`, `min()`, `max()`, `clamp()` (plus `abs()`, `sign()`, `round()`,
// `mod()`, `rem()` and the `-webkit-calc()` alias) as a real expression
// language: a Syntax 3 tokeniser, a precedence-climbing parser, the §10.9 type
// check, and a reduction step that resolves every unit except `%` against the
// element at hand.
//
// Why a percentage survives the reduction: a `%` inside `width: calc(50% - 10px)` or `padding-left: calc(10% + 5px)` is
// a percentage of the containing block, which only layout knows. Everything else (`em` of the element's *own*
// font-size, `rem`, `vw`, absolute units) is resolved while the style is being computed, so what reaches layout is `px`
// and `%` only — `CSSCalcValue` — and the old bug of `em` being resolved at layout time against a default 16 px cannot
// recur.

/// The §10.9 type of a math expression, reduced to what CSS properties ask for.
nonisolated public enum CSSCalcType: Sendable, Hashable {
    case number
    case percent
    case length
    case angle
    case time
    case frequency
    case resolution
}

/// A math expression after unit resolution: lengths in px, angles in degrees,
/// times in ms, numbers as themselves, and percentages kept symbolic until a
/// basis is supplied.
nonisolated public indirect enum CSSCalcValue: Sendable, Hashable {
    /// `scalar + percent%` — the linear form every `+`/`-`/`*`/`/` of lengths
    /// and percentages folds into. `percent` is in percent units (50 == 50 %).
    case linear(scalar: Double, percent: Double)
    /// A sum whose terms could not be folded (one of them is a function over a
    /// percentage).
    case sum([CSSCalcValue])
    /// A term that could not be folded, times a number.
    case scaled(CSSCalcValue, Double)
    /// A comparison / stepped function whose arguments involve a percentage.
    case function(String, [CSSCalcValue])

    /// True when no percentage is left anywhere in the expression.
    public var isConstant: Bool {
        switch self {
        case .linear(_, let p): return p == 0
        case .sum(let terms): return terms.allSatisfy(\.isConstant)
        case .scaled(let v, _): return v.isConstant
        case .function(_, let args): return args.allSatisfy(\.isConstant)
        }
    }

    /// When the value is `scalar + percent%` exactly (no functions left).
    public var linearParts: (scalar: Double, percent: Double)? {
        if case .linear(let s, let p) = self { return (s, p) }
        return nil
    }

    /// Evaluates the expression with `%` resolved against `percentBase`
    /// (`nil` treats the percentage as 0 — callers that have no basis decide
    /// for themselves what that means).
    public func evaluate(percentBase: Double?) -> Double? {
        switch self {
        case .linear(let s, let p):
            return s + (p == 0 ? 0 : p / 100 * (percentBase ?? 0))
        case .sum(let terms):
            var total = 0.0
            for t in terms {
                guard let v = t.evaluate(percentBase: percentBase) else { return nil }
                total += v
            }
            return total
        case .scaled(let v, let k):
            return v.evaluate(percentBase: percentBase).map { $0 * k }
        case .function(let name, let args):
            var values: [Double] = []
            values.reserveCapacity(args.count)
            for a in args {
                guard let v = a.evaluate(percentBase: percentBase) else { return nil }
                values.append(v)
            }
            return CSSCalc.applyFunction(name, values)
        }
    }

    /// Serialises the value back to CSS using `unit` for the scalar part, so a
    /// reduced expression can be stored as text (the `*CalcExpr` fields) and
    /// re-read by `CSSCalc` at layout time. Only `unit` and `%` appear in it.
    public func serialized(unit: String) -> String {
        switch self {
        case .linear(let s, let p):
            if p == 0 { return Self.num(s) + unit }
            if s == 0 { return Self.num(p) + "%" }
            return "calc(\(Self.num(s))\(unit) + \(Self.num(p))%)"
        case .sum(let terms):
            return "calc(" + terms.map { $0.serialized(unit: unit) }.joined(separator: " + ") + ")"
        case .scaled(let v, let k):
            return "calc(\(v.serialized(unit: unit)) * \(Self.num(k)))"
        case .function(let name, let args):
            let fn: String
            let prefix: [String]
            switch name {
            case "round-nearest": fn = "round"; prefix = ["nearest"]
            case "round-up": fn = "round"; prefix = ["up"]
            case "round-down": fn = "round"; prefix = ["down"]
            case "round-to-zero": fn = "round"; prefix = ["to-zero"]
            default: fn = name; prefix = []
            }
            return fn + "(" + (prefix + args.map { $0.serialized(unit: unit) }).joined(separator: ", ") + ")"
        }
    }

    private static func num(_ d: Double) -> String {
        if d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
        return "\(d)"
    }
}

nonisolated public enum CSSCalc {

    // MARK: Units

    /// Every `<length>` unit WebKit accepts (Values 4 §6, Contain 3 §6).
    static let lengthUnits: Set<String> = [
        "px", "cm", "mm", "q", "in", "pt", "pc",
        "em", "rem", "ex", "rex", "ch", "rch", "cap", "rcap", "ic", "ric", "lh", "rlh",
        "vw", "vh", "vi", "vb", "vmin", "vmax",
        "svw", "svh", "svi", "svb", "svmin", "svmax",
        "lvw", "lvh", "lvi", "lvb", "lvmin", "lvmax",
        "dvw", "dvh", "dvi", "dvb", "dvmin", "dvmax",
        "cqw", "cqh", "cqi", "cqb", "cqmin", "cqmax",
    ]
    static let angleUnits: [String: Double] = ["deg": 1, "grad": 0.9, "rad": 180 / Double.pi, "turn": 360]
    static let timeUnits: [String: Double] = ["ms": 1, "s": 1000]
    static let frequencyUnits: [String: Double] = ["hz": 1, "khz": 1000]
    static let resolutionUnits: [String: Double] = ["dppx": 1, "x": 1, "dpi": 1 / 96, "dpcm": 2.54 / 96]

    /// The type a dimension's unit gives it, `nil` for an unknown unit.
    public static func category(ofUnit unit: String) -> CSSCalcType? {
        if lengthUnits.contains(unit) { return .length }
        if angleUnits[unit] != nil { return .angle }
        if timeUnits[unit] != nil { return .time }
        if frequencyUnits[unit] != nil { return .frequency }
        if resolutionUnits[unit] != nil { return .resolution }
        return nil
    }

    /// The math function names we understand, lowercased, without the `(`.
    static let functionNames: Set<String> = [
        "calc", "-webkit-calc", "min", "max", "clamp", "abs", "sign", "round", "mod", "rem",
    ]

    /// True when `text` (already trimmed) *starts* a math function —
    /// `calc(`, `min(`, `-webkit-calc(`… — case-insensitively.
    public static func isMathFunction(_ text: String) -> Bool {
        guard let paren = text.firstIndex(of: "(") else { return false }
        return functionNames.contains(text[..<paren].lowercased())
    }

    // MARK: Tokeniser (Syntax 3 §4, the subset math functions use)

    enum Token: Equatable {
        case number(Double)
        case percentage(Double)
        case dimension(Double, String)
        case ident(String)
        case function(String)
        case open, close, comma
        case delim(Character)
        case whitespace
    }

    /// Consumes a CSS `<number>` at `i` (Syntax 3 §4.3.12). Unlike `Double()`
    /// it rejects `nan`, `inf`, hex and leading/trailing garbage.
    static func scanNumber(_ c: [Character], _ i: inout Int) -> Double? {
        let start = i
        var j = i
        if j < c.count, c[j] == "+" || c[j] == "-" { j += 1 }
        var sawDigits = false
        while j < c.count, c[j].isASCII, c[j].isNumber { j += 1; sawDigits = true }
        if j + 1 < c.count, c[j] == ".", c[j + 1].isASCII, c[j + 1].isNumber {
            j += 1
            while j < c.count, c[j].isASCII, c[j].isNumber { j += 1 }
            sawDigits = true
        }
        guard sawDigits else { return nil }
        if j < c.count, c[j] == "e" || c[j] == "E" {
            var k = j + 1
            if k < c.count, c[k] == "+" || c[k] == "-" { k += 1 }
            if k < c.count, c[k].isASCII, c[k].isNumber {
                while k < c.count, c[k].isASCII, c[k].isNumber { k += 1 }
                j = k
            }
        }
        guard let v = Double(String(c[start..<j])) else { return nil }
        i = j
        return v
    }

    static func isNameStart(_ ch: Character) -> Bool {
        ch.isLetter || ch == "_" || !ch.isASCII
    }

    static func isNameChar(_ ch: Character) -> Bool {
        isNameStart(ch) || (ch.isASCII && ch.isNumber) || ch == "-"
    }

    /// True when an ident starts at `i` (Syntax 3 §4.3.9, without escapes).
    static func startsIdent(_ c: [Character], _ i: Int) -> Bool {
        guard i < c.count else { return false }
        if c[i] == "-" {
            guard i + 1 < c.count else { return false }
            return isNameStart(c[i + 1]) || c[i + 1] == "-"
        }
        return isNameStart(c[i])
    }

    static func scanName(_ c: [Character], _ i: inout Int) -> String {
        let start = i
        while i < c.count, isNameChar(c[i]) { i += 1 }
        return String(c[start..<i])
    }

    static func tokenize(_ text: String) -> [Token]? {
        let c = Array(text)
        var tokens: [Token] = []
        var i = 0
        while i < c.count {
            let ch = c[i]
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "\u{0C}" {
                while i < c.count, c[i] == " " || c[i] == "\t" || c[i] == "\n" || c[i] == "\r" || c[i] == "\u{0C}" { i += 1 }
                tokens.append(.whitespace)
                continue
            }
            if ch == "/", i + 1 < c.count, c[i + 1] == "*" {
                // Comments are whitespace-free separators (Syntax 3 §4.3.2).
                i += 2
                while i + 1 < c.count, !(c[i] == "*" && c[i + 1] == "/") { i += 1 }
                i = min(c.count, i + 2)
                continue
            }
            // A number starts with a digit, `.digit`, or a sign followed by one.
            let startsNumber: Bool = {
                if ch.isASCII && ch.isNumber { return true }
                if ch == ".", i + 1 < c.count, c[i + 1].isASCII, c[i + 1].isNumber { return true }
                if ch == "+" || ch == "-" {
                    guard i + 1 < c.count else { return false }
                    if c[i + 1].isASCII && c[i + 1].isNumber { return true }
                    if c[i + 1] == ".", i + 2 < c.count, c[i + 2].isASCII, c[i + 2].isNumber { return true }
                }
                return false
            }()
            if startsNumber {
                guard let n = scanNumber(c, &i) else { return nil }
                if i < c.count, c[i] == "%" {
                    i += 1
                    tokens.append(.percentage(n))
                } else if startsIdent(c, i) {
                    tokens.append(.dimension(n, scanName(c, &i).lowercased()))
                } else {
                    tokens.append(.number(n))
                }
                continue
            }
            if startsIdent(c, i) {
                let name = scanName(c, &i).lowercased()
                if i < c.count, c[i] == "(" {
                    i += 1
                    tokens.append(.function(name))
                } else {
                    tokens.append(.ident(name))
                }
                continue
            }
            switch ch {
            case "(": tokens.append(.open)
            case ")": tokens.append(.close)
            case ",": tokens.append(.comma)
            default: tokens.append(.delim(ch))
            }
            i += 1
        }
        return tokens
    }

    // MARK: Parser (Values 4 §10.8 grammar)

    indirect enum Node: Sendable {
        case number(Double)
        case percentage(Double)
        case dimension(Double, String)
        case add(Node, Node)
        case sub(Node, Node)
        case mul(Node, Node)
        case div(Node, Node)
        case function(String, [Node])
    }

    struct Parser {
        let tokens: [Token]
        var pos = 0

        func peek(skippingWhitespace: Bool = true) -> Token? {
            var p = pos
            if skippingWhitespace { while p < tokens.count, tokens[p] == .whitespace { p += 1 } }
            return p < tokens.count ? tokens[p] : nil
        }

        mutating func skipWhitespace() -> Bool {
            var skipped = false
            while pos < tokens.count, tokens[pos] == .whitespace { pos += 1; skipped = true }
            return skipped
        }

        /// `<calc-sum> = <calc-product> [ [ '+' | '-' ] <calc-product> ]*`
        /// §10.1: `+` and `-` must be surrounded by whitespace. `100px+10px`
        /// never gets here as an operator at all — the tokeniser reads `+10px`
        /// as a signed dimension, which leaves two operands with no operator.
        mutating func parseSum() -> Node? {
            _ = skipWhitespace()
            guard var lhs = parseProduct() else { return nil }
            while true {
                let save = pos
                let wsBefore = skipWhitespace()
                guard pos < tokens.count, case .delim(let op) = tokens[pos], op == "+" || op == "-" else {
                    pos = save
                    break
                }
                pos += 1
                guard wsBefore, pos < tokens.count, tokens[pos] == .whitespace else { return nil }
                _ = skipWhitespace()
                guard let rhs = parseProduct() else { return nil }
                lhs = op == "+" ? .add(lhs, rhs) : .sub(lhs, rhs)
            }
            return lhs
        }

        /// `<calc-product> = <calc-value> [ [ '*' | '/' ] <calc-value> ]*`
        mutating func parseProduct() -> Node? {
            guard var lhs = parseValue() else { return nil }
            while true {
                let save = pos
                _ = skipWhitespace()
                guard pos < tokens.count, case .delim(let op) = tokens[pos], op == "*" || op == "/" else {
                    pos = save
                    break
                }
                pos += 1
                _ = skipWhitespace()
                guard let rhs = parseValue() else { return nil }
                lhs = op == "*" ? .mul(lhs, rhs) : .div(lhs, rhs)
            }
            return lhs
        }

        mutating func parseValue() -> Node? {
            _ = skipWhitespace()
            guard pos < tokens.count else { return nil }
            let token = tokens[pos]
            pos += 1
            switch token {
            case .number(let n): return .number(n)
            case .percentage(let n): return .percentage(n)
            case .dimension(let n, let unit): return .dimension(n, unit)
            case .ident(let name):
                // Values 4 §10.7.1 numeric constants.
                switch name {
                case "e": return .number(M_E)
                case "pi": return .number(Double.pi)
                case "infinity": return .number(Double.infinity)
                case "-infinity": return .number(-Double.infinity)
                case "nan": return .number(Double.nan)
                default: return nil
                }
            case .open:
                guard let inner = parseSum() else { return nil }
                _ = skipWhitespace()
                guard pos < tokens.count, tokens[pos] == .close else { return nil }
                pos += 1
                return inner
            case .function(let name):
                return parseFunctionBody(name)
            default:
                return nil
            }
        }

        /// The arguments of a math function whose name token was just consumed.
        mutating func parseFunctionBody(_ rawName: String) -> Node? {
            let name = rawName == "-webkit-calc" ? "calc" : rawName
            guard CSSCalc.functionNames.contains(name) else { return nil }
            var args: [Node] = []
            var strategy: String? = nil
            if name == "round", case .ident(let s)? = peek(),
               ["nearest", "up", "down", "to-zero"].contains(s) {
                _ = skipWhitespace()
                pos += 1
                strategy = s
                _ = skipWhitespace()
                guard pos < tokens.count, tokens[pos] == .comma else { return nil }
                pos += 1
            }
            while true {
                guard let arg = parseSum() else { return nil }
                args.append(arg)
                _ = skipWhitespace()
                guard pos < tokens.count else { return nil }
                if tokens[pos] == .comma { pos += 1; continue }
                if tokens[pos] == .close { pos += 1; break }
                return nil
            }
            switch name {
            case "calc":
                guard args.count == 1 else { return nil }
                return args[0]
            case "min", "max":
                guard !args.isEmpty else { return nil }
            case "clamp":
                guard args.count == 3 else { return nil }
            case "abs", "sign":
                guard args.count == 1 else { return nil }
            case "round":
                guard args.count == 1 || args.count == 2 else { return nil }
                return .function("round-" + (strategy ?? "nearest"), args)
            case "mod", "rem":
                guard args.count == 2 else { return nil }
            default:
                return nil
            }
            return .function(name, args)
        }
    }

    /// Parses `text`, which must be exactly one math function (`calc(…)`,
    /// `min(…)`, …) and nothing else.
    static func parse(_ text: String) -> Node? {
        // Style perf fix: the parse is a pure function of the text and the same `calc()` is parsed for every element a
        // declaration applies to (4–5 % of a product site's cascade) — memoised; evaluation (which reads the element's
        // context) is not. `HYDRADOM_STYLE_CALC_MEMO_LEGACY=1` parses every time (A/B).
        if parseMemoLegacy { return parseUncached(text) }
        if let hit = parseMemo.withLock({ $0[text] }) { return hit }
        let node = parseUncached(text)
        parseMemo.withLock { memo in
            if memo.count >= 4096 { memo.removeAll(keepingCapacity: true) }
            memo[text] = node
        }
        return node
    }

    private static let parseMemo = Mutex<[String: Node?]>([:])
    nonisolated(unsafe) static var parseMemoLegacy = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_CALC_MEMO_LEGACY"] == "1"

    private static func parseUncached(_ text: String) -> Node? {
        guard let tokens = tokenize(text) else { return nil }
        var p = Parser(tokens: tokens)
        _ = p.skipWhitespace()
        guard p.pos < tokens.count, case .function(let name) = tokens[p.pos] else { return nil }
        p.pos += 1
        guard let node = p.parseFunctionBody(name) else { return nil }
        _ = p.skipWhitespace()
        guard p.pos == tokens.count else { return nil }
        return node
    }

    // MARK: Type checking (Values 4 §10.9)

    /// The type of `node`, with a percentage allowed to stand in for
    /// `percentAs` (the type the property resolves its percentages to —
    /// `.length` for `width`, `.number` for colour channels, `nil` where a
    /// percentage is not accepted at all). `nil` means the expression is
    /// invalid, which makes the whole declaration invalid.
    static func type(of node: Node, percentAs: CSSCalcType?) -> CSSCalcType? {
        switch node {
        case .number: return .number
        case .percentage: return percentAs == nil ? nil : .percent
        case .dimension(_, let unit): return category(ofUnit: unit)
        case .add(let a, let b), .sub(let a, let b):
            guard let ta = type(of: a, percentAs: percentAs),
                  let tb = type(of: b, percentAs: percentAs) else { return nil }
            return additive(ta, tb, percentAs: percentAs)
        case .mul(let a, let b):
            guard let ta = type(of: a, percentAs: percentAs),
                  let tb = type(of: b, percentAs: percentAs) else { return nil }
            if ta == .number { return tb }
            if tb == .number { return ta }
            return nil
        case .div(let a, let b):
            guard let ta = type(of: a, percentAs: percentAs),
                  type(of: b, percentAs: percentAs) == .number else { return nil }
            return ta
        case .function(let name, let args):
            var t: CSSCalcType? = nil
            for arg in args {
                guard let ta = type(of: arg, percentAs: percentAs) else { return nil }
                if let current = t {
                    guard let merged = additive(current, ta, percentAs: percentAs) else { return nil }
                    t = merged
                } else {
                    t = ta
                }
            }
            return name == "sign" ? .number : t
        }
    }

    static func additive(_ a: CSSCalcType, _ b: CSSCalcType, percentAs: CSSCalcType?) -> CSSCalcType? {
        if a == b { return a }
        if let p = percentAs, p != .percent {
            if (a == .percent && b == p) || (b == .percent && a == p) { return p }
        }
        return nil
    }

    /// True when `text` is a math function whose type is one of `accepts`.
    /// `percentAs` as for `type(of:percentAs:)`.
    public static func isValid(_ text: String, accepts: Set<CSSCalcType>, percentAs: CSSCalcType?) -> Bool {
        guard let node = parse(text), let t = type(of: node, percentAs: percentAs) else { return false }
        return accepts.contains(t)
    }

    // MARK: Reduction

    struct Unresolvable: Error {}

    /// Folds `node` into a `CSSCalcValue`, converting every dimension through
    /// `resolve(value, unit)` (px for lengths; angles/times use their own
    /// canonical unit and are converted here). Throws when a dimension cannot
    /// be resolved or the expression divides by zero.
    static func reduce(_ node: Node, resolve: (Double, String) -> Double?) throws -> CSSCalcValue {
        switch node {
        case .number(let n):
            return .linear(scalar: n, percent: 0)
        case .percentage(let p):
            return .linear(scalar: 0, percent: p)
        case .dimension(let n, let unit):
            if let k = angleUnits[unit] { return .linear(scalar: n * k, percent: 0) }
            if let k = timeUnits[unit] { return .linear(scalar: n * k, percent: 0) }
            if let k = frequencyUnits[unit] { return .linear(scalar: n * k, percent: 0) }
            if let k = resolutionUnits[unit] { return .linear(scalar: n * k, percent: 0) }
            guard let px = resolve(n, unit) else { throw Unresolvable() }
            return .linear(scalar: px, percent: 0)
        case .add(let a, let b), .sub(let a, let b):
            let va = try reduce(a, resolve: resolve)
            var vb = try reduce(b, resolve: resolve)
            if case .sub = node { vb = scale(vb, -1) }
            if case .linear(let s1, let p1) = va, case .linear(let s2, let p2) = vb {
                return .linear(scalar: s1 + s2, percent: p1 + p2)
            }
            var terms: [CSSCalcValue] = []
            for v in [va, vb] {
                if case .sum(let inner) = v { terms.append(contentsOf: inner) } else { terms.append(v) }
            }
            return .sum(terms)
        case .mul(let a, let b):
            let va = try reduce(a, resolve: resolve)
            let vb = try reduce(b, resolve: resolve)
            // The type check guarantees one side is a plain number.
            if case .linear(let k, 0) = vb, isNumberNode(b) { return scale(va, k) }
            if case .linear(let k, 0) = va, isNumberNode(a) { return scale(vb, k) }
            if case .linear(let k, 0) = vb { return scale(va, k) }
            if case .linear(let k, 0) = va { return scale(vb, k) }
            throw Unresolvable()
        case .div(let a, let b):
            let va = try reduce(a, resolve: resolve)
            let vb = try reduce(b, resolve: resolve)
            // Values 4 §10.9: dividing by zero is not a parse error — it yields
            // ±infinity (NaN for 0/0), which §10.12 then clamps / zeroes at the
            // top level. WebKit: `width: calc(10px / 0)` is 33554428px.
            guard case .linear(let k, 0) = vb else { throw Unresolvable() }
            if k == 0, case .linear(let s, let p) = va {
                func div0(_ x: Double) -> Double { x == 0 ? 0 : (x > 0 ? .infinity : -.infinity) }
                return .linear(scalar: div0(s), percent: div0(p))
            }
            return scale(va, 1 / k)
        case .function(let name, let args):
            let values = try args.map { try reduce($0, resolve: resolve) }
            if values.allSatisfy(\.isConstant) {
                let scalars = values.map { $0.evaluate(percentBase: 0) ?? 0 }
                guard let r = applyFunction(name, scalars) else { throw Unresolvable() }
                return .linear(scalar: r, percent: 0)
            }
            return .function(name, values)
        }
    }

    /// True for an expression that is a `<number>` by type (no units at all).
    static func isNumberNode(_ node: Node) -> Bool {
        type(of: node, percentAs: nil) == .number
    }

    static func scale(_ v: CSSCalcValue, _ k: Double) -> CSSCalcValue {
        switch v {
        case .linear(let s, let p): return .linear(scalar: s * k, percent: p * k)
        case .sum(let terms): return .sum(terms.map { scale($0, k) })
        case .scaled(let inner, let k2): return k * k2 == 1 ? inner : .scaled(inner, k * k2)
        case .function: return k == 1 ? v : .scaled(v, k)
        }
    }

    /// The numeric semantics of the comparison and stepped-value functions.
    static func applyFunction(_ name: String, _ v: [Double]) -> Double? {
        switch name {
        case "min": return v.min()
        case "max": return v.max()
        case "clamp":
            guard v.count == 3 else { return nil }
            // §10.4: clamp(MIN, VAL, MAX) = max(MIN, min(VAL, MAX)).
            return Swift.max(v[0], Swift.min(v[1], v[2]))
        case "abs": return v.first.map { Swift.abs($0) }
        case "sign":
            guard let x = v.first else { return nil }
            return x > 0 ? 1 : (x < 0 ? -1 : 0)
        case "mod", "rem":
            guard v.count == 2, v[1] != 0 else { return nil }
            let r = v[0].truncatingRemainder(dividingBy: v[1])
            if name == "mod", r != 0, (r < 0) != (v[1] < 0) { return r + v[1] }
            return r
        default:
            guard name.hasPrefix("round-"), let a = v.first else { return nil }
            let step = v.count > 1 ? Swift.abs(v[1]) : 1
            guard step != 0 else { return nil }
            let q = a / step
            let r: Double
            switch name {
            case "round-up": r = q.rounded(.up)
            case "round-down": r = q.rounded(.down)
            case "round-to-zero": r = q.rounded(.towardZero)
            default:
                // "nearest": ties go towards +infinity (§10.5.1).
                r = (q + 0.5).rounded(.down)
            }
            return r * step
        }
    }

    // MARK: Entry points

    /// Parses, type-checks and reduces a math function in one go. Returns nil
    /// for anything invalid — a parse error, a type error, a division by zero,
    /// a result type outside `accepts`, or a unit `resolve` cannot convert.
    public static func evaluate(
        _ text: String,
        accepts: Set<CSSCalcType>,
        percentAs: CSSCalcType?,
        resolve: (Double, String) -> Double?
    ) -> (value: CSSCalcValue, type: CSSCalcType)? {
        guard let node = parse(text),
              let t = type(of: node, percentAs: percentAs),
              accepts.contains(t),
              let value = try? reduce(node, resolve: resolve) else { return nil }
        return (sanitized(value), t)
    }

    /// Values 4 §10.12: a top-level NaN becomes 0 and an infinity clamps to
    /// the largest value the property can hold. WebKit's layout units top out
    /// at 2^25 px.
    static let largestValue = 33_554_428.0

    static func sanitized(_ v: CSSCalcValue) -> CSSCalcValue {
        guard case .linear(let s, let p) = v else { return v }
        func fix(_ x: Double) -> Double {
            if x.isNaN { return 0 }
            return Swift.max(-largestValue, Swift.min(largestValue, x))
        }
        return .linear(scalar: fix(s), percent: fix(p))
    }
}
