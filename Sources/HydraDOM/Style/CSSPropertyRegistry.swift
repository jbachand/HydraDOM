import Foundation

/// CSS Properties and Values API 1: registered custom properties — `@property` rules (§3) and `CSS.registerProperty()`
/// (§4). Tailwind v4 declares every `--tw-*` property this way and relies on the registration's `initial-value` (a
/// registered property is never the guaranteed-invalid value when it has one) and `inherits: false`.
///
/// Consumed by `StyleResolver.computeCustomProperties`; filled by
/// `CSSParser` (`@property`) and the JS `CSS.registerProperty` bridge;
/// cleared with the other at-rule registries by `CSSValueParser.clearCaches()`.
nonisolated public struct CSSRegisteredProperty: Sendable, Equatable {
    public var name: String
    /// The `syntax` descriptor, unquoted (`*`, `<length>`, `<color> | none`, …).
    public var syntax: String
    public var inherits: Bool
    /// The `initial-value` descriptor; nil only for the universal syntax.
    public var initialValue: String?

    /// Properties & Values 1 §5.4: does `value` match the registered syntax?
    /// The universal syntax accepts anything. The common data types are
    /// checked token by token; a syntax this checker does not know accepts
    /// the value (never worse than an unregistered property).
    public func accepts(_ value: String) -> Bool {
        let syntax = self.syntax.trimmingCharacters(in: .whitespaces)
        if syntax == "*" { return true }
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { return false }
        for alternative in syntax.split(separator: "|") {
            var a = alternative.trimmingCharacters(in: .whitespaces)
            var list = false
            if a.hasSuffix("+") || a.hasSuffix("#") { list = true; a.removeLast() }
            let components: [String]
            if list {
                components = v.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init).filter { !$0.isEmpty }
            } else {
                components = [v]
            }
            guard let kind = Self.DataType(rawValue: a) else {
                if !a.hasPrefix("<") && a.lowercased() == v.lowercased() { return true }   // an ident alternative
                if a.hasPrefix("<") { return true }   // unknown data type: permissive
                continue
            }
            if components.allSatisfy({ kind.matches($0) }) { return true }
        }
        return false
    }

    enum DataType: String {
        case length = "<length>", number = "<number>", percentage = "<percentage>"
        case lengthPercentage = "<length-percentage>", integer = "<integer>", color = "<color>"
        case angle = "<angle>", time = "<time>", customIdent = "<custom-ident>", url = "<url>"
        case image = "<image>", transformFunction = "<transform-function>", transformList = "<transform-list>"
        case resolution = "<resolution>", string = "<string>"

        func matches(_ raw: String) -> Bool {
            let v = raw.lowercased()
            if v.hasPrefix("calc(") || v.hasPrefix("min(") || v.hasPrefix("max(") || v.hasPrefix("clamp(") {
                return self != .color && self != .customIdent && self != .url && self != .string
            }
            switch self {
            case .length: return Self.isDimension(v, units: Self.lengthUnits) || v == "0"
            case .number: return Double(v) != nil
            case .integer: return Int(v) != nil
            case .percentage: return v.hasSuffix("%") && Double(v.dropLast()) != nil
            case .lengthPercentage:
                return Self.isDimension(v, units: Self.lengthUnits) || v == "0"
                    || (v.hasSuffix("%") && Double(v.dropLast()) != nil)
            case .angle: return Self.isDimension(v, units: ["deg", "rad", "grad", "turn"]) || v == "0"
            case .time: return Self.isDimension(v, units: ["s", "ms"])
            case .resolution: return Self.isDimension(v, units: ["dpi", "dpcm", "dppx", "x"])
            case .color:
                return v.hasPrefix("#") || v.hasPrefix("rgb") || v.hasPrefix("hsl") || v.hasPrefix("hwb")
                    || v.hasPrefix("lab(") || v.hasPrefix("lch(") || v.hasPrefix("oklab(") || v.hasPrefix("oklch(")
                    || v.hasPrefix("color(") || v.hasPrefix("color-mix(") || v == "currentcolor"
                    || v == "transparent" || v.allSatisfy { $0.isLetter || $0 == "-" }
            case .customIdent:
                return !v.isEmpty && v.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
                    && !(v.first?.isNumber ?? true)
            case .url: return v.hasPrefix("url(")
            case .string: return v.hasPrefix("\"") || v.hasPrefix("'")
            case .image: return v.hasPrefix("url(") || v.contains("gradient(") || v.hasPrefix("image-set(")
            case .transformFunction, .transformList: return v.contains("(") || v == "none" && self == .transformList
            }
        }

        static let lengthUnits = ["px", "em", "rem", "ex", "ch", "vw", "vh", "vmin", "vmax", "svh", "lvh", "dvh",
                                  "svw", "lvw", "dvw", "cm", "mm", "q", "in", "pt", "pc", "lh", "rlh", "cap", "ic"]

        static func isDimension(_ v: String, units: [String]) -> Bool {
            for u in units.sorted(by: { $0.count > $1.count }) where v.hasSuffix(u) {
                return Double(v.dropLast(u.count)) != nil
            }
            return false
        }
    }
}

nonisolated public final class CSSPropertyRegistry: @unchecked Sendable {
    public static let shared = CSSPropertyRegistry()

    private let lock = NSLock()
    private var registered: [String: CSSRegisteredProperty] = [:]
    private var version = 0

    public var all: [String: CSSRegisteredProperty] {
        lock.lock(); defer { lock.unlock() }
        return registered
    }

    /// Bumped on every change, so a resolver can cache `all` per pass.
    public var generation: Int {
        lock.lock(); defer { lock.unlock() }
        return version
    }

    /// §3: the last valid `@property` rule for a name wins; §4.1: a
    /// `registerProperty()` of an already registered name throws (the JS
    /// side reports that — this returns false).
    @discardableResult
    public func register(_ property: CSSRegisteredProperty, fromScript: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if fromScript, registered[property.name] != nil { return false }
        // Style perf fix: re-registering an identical rule changes nothing — no new generation (every parse of a cached
        // sheet replays its `@property` rules; search results page' inserted `<style>`s repeat theirs, and each bump
        // refused the sheet delta: a whole-document cascade).
        if !Self.identicalBumpsLegacy, registered[property.name] == property { return true }
        registered[property.name] = property
        version += 1
        return true
    }

    /// `HYDRADOM_STYLE_PROPERTY_REREGISTER_LEGACY=1`: every registration bumps the generation (A/B).
    static let identicalBumpsLegacy = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_PROPERTY_REREGISTER_LEGACY"] == "1"

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        if !registered.isEmpty { registered.removeAll(); version += 1 }
    }

    /// Parses one `@property <name> { descriptors }` rule (§3). Invalid rules
    /// (missing `syntax` / `inherits`, a non-universal syntax without an
    /// `initial-value`, an initial value that does not match the syntax or is
    /// not computationally independent) are ignored.
    public static func parseAtRule(prelude: String, body: String) -> CSSRegisteredProperty? {
        let name = prelude.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.hasPrefix("--"), name.count > 2 else { return nil }
        var syntax: String?
        var inherits: Bool?
        var initial: String?
        for raw in body.split(separator: ";") {
            guard let colon = raw.firstIndex(of: ":") else { continue }
            let key = raw[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = raw[raw.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            switch key {
            case "syntax":
                var v = value
                if let f = v.first, f == "\"" || f == "'", v.count >= 2 { v = String(v.dropFirst().dropLast()) }
                syntax = v.trimmingCharacters(in: .whitespaces)
            case "inherits":
                switch value.lowercased() {
                case "true": inherits = true
                case "false": inherits = false
                default: return nil
                }
            case "initial-value":
                initial = value
            default: break
            }
        }
        guard let syntax, let inherits else { return nil }
        let property = CSSRegisteredProperty(name: name, syntax: syntax, inherits: inherits, initialValue: initial)
        if syntax != "*" {
            guard let initial, property.accepts(initial) else { return nil }
            // §3.3: computationally independent — no relative lengths / var().
            let lower = initial.lowercased()
            if lower.contains("var(") { return nil }
            for unit in ["em", "ex", "ch", "lh", "vw", "vh", "vmin", "vmax", "cap"] where
                lower.range(of: "[0-9.]\(unit)\\b", options: .regularExpression) != nil { return nil }
        }
        return property
    }
}
