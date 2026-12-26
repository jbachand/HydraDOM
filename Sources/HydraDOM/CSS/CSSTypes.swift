import Foundation

/// A single CSS property-value declaration (e.g., "color: red").
///
/// Style perf fix (2026-09-29, "value traits"): the facts the cascade asks of a declaration for **every element it
/// applies to** — does the value hold a `var(` / `env(` / `currentcolor`, a `ch`/`ex`/`cap`/`lh` length, could it be a
/// CSS-wide keyword, does it need trimming; is the property a custom property / a font-selection longhand /
/// `line-height` / `all` — are computed once, when the declaration is made (`traits`, `kind`), by one pass over the
/// UTF-8 bytes. Before, each element re-asked them with Foundation's `range(of:options: .caseInsensitive)`, `contains`,
/// `trimmingCharacters` and `lowercased()` (≈ 20 % of the style thread on a product site / a reference article / a
/// search site). The two small fields sit in the struct's padding (stride 40 either way).
nonisolated public struct CSSDeclaration: Sendable {
    public let property: String
    public let value: String
    public let isImportant: Bool
    /// Byte-level facts about `value` (`CSSValueTraits.scan`).
    public let traits: CSSValueTraits
    /// What the cascade's passes need to know about `property`.
    public let kind: CSSDeclarationKind

    public init(property: String, value: String, isImportant: Bool) {
        self.property = property
        self.value = value
        self.isImportant = isImportant
        self.traits = CSSValueTraits.scan(value)
        self.kind = CSSDeclarationKind.of(property)
    }

    /// A declaration whose value/property facts the caller already knows (the
    /// cascade's per-element copies: same property, maybe a substituted value).
    public init(property: String, value: String, isImportant: Bool, traits: CSSValueTraits, kind: CSSDeclarationKind) {
        self.property = property
        self.value = value
        self.isImportant = isImportant
        self.traits = traits
        self.kind = kind
    }
}

/// Byte-level facts about a declaration value (see `CSSDeclaration`).
/// `HYDRADOM_STYLE_VALUE_SCAN_LEGACY=1`: the resolver ignores them and scans every
/// value per element with Foundation, as before (A/B).
nonisolated public struct CSSValueTraits: OptionSet, Sendable, Hashable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    /// `var(` anywhere, ASCII case-insensitive (= `range(of: "var(", options: .caseInsensitive) != nil`).
    public static let hasVar = CSSValueTraits(rawValue: 1 << 0)
    /// `env(` anywhere, case-sensitive (= `contains("env(")`).
    public static let hasEnv = CSSValueTraits(rawValue: 1 << 1)
    /// `currentcolor` anywhere, ASCII case-insensitive.
    public static let hasCurrentColor = CSSValueTraits(rawValue: 1 << 2)
    /// `FontMetrics.usesFontRelativeUnits` (a `ch` / `ex` length).
    public static let chOrEx = CSSValueTraits(rawValue: 1 << 3)
    /// `StyleResolver.usesCapOrLineHeightUnit` (a `cap` / `lh` / `rlh` length).
    public static let capOrLh = CSSValueTraits(rawValue: 1 << 4)
    /// The first or last byte is white space or non-ASCII: trimming may change the value.
    public static let mayNeedTrim = CSSValueTraits(rawValue: 1 << 5)
    /// The value may be a CSS-wide keyword (`inherit` / `initial` / `unset` /
    /// `revert` / `revert-layer`, any case, around white space); a superset —
    /// the resolver still compares the trimmed value exactly.
    public static let maybeCSSWideKeyword = CSSValueTraits(rawValue: 1 << 6)

    /// A `var` so `HYDRADOM_STYLE_BENCH_COMPARE` can flip it in-process (measurement only).
    nonisolated(unsafe) public static var legacy = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_VALUE_SCAN_LEGACY"] == "1"

    public static func scan(_ value: String) -> CSSValueTraits {
        var v = value
        return v.withUTF8 { scan($0) }
    }

    @inline(__always)
    private static func isSpace(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }

    public static func scan(_ b: UnsafeBufferPointer<UInt8>) -> CSSValueTraits {
        var t = CSSValueTraits()
        let n = b.count
        guard n > 0 else { return t }
        if isSpace(b[0]) || b[0] >= 0x80 || isSpace(b[n - 1]) || b[n - 1] >= 0x80 { t.insert(.mayNeedTrim) }
        // CSS-wide keyword candidates: 5...12 bytes once ASCII white space is stripped.
        var lo = 0, hi = n
        while lo < hi, isSpace(b[lo]) { lo += 1 }
        while hi > lo, isSpace(b[hi - 1]) { hi -= 1 }
        if lo < hi {
            if b[lo] >= 0x80 || b[hi - 1] >= 0x80 {
                t.insert(.maybeCSSWideKeyword)
            } else if hi - lo >= 5, hi - lo <= 12 {
                let first = b[lo] | 0x20
                if first == 0x69 || first == 0x75 || first == 0x72 {   // i / u / r
                    for keyword in cssWideKeywords where keyword.count == hi - lo {
                        var same = true
                        for k in 0..<keyword.count where b[lo + k] | 0x20 != keyword[k] { same = false; break }
                        if same { t.insert(.maybeCSSWideKeyword); break }
                    }
                }
            }
        }
        @inline(__always) func isDigitOrDot(_ c: UInt8) -> Bool { (c >= 0x30 && c <= 0x39) || c == 0x2E }
        @inline(__always) func isIdent(_ c: UInt8) -> Bool {
            (c >= 0x30 && c <= 0x39) || (c | 0x20 >= 0x61 && c | 0x20 <= 0x7A) || c == 0x2D || c == 0x5F || c >= 0x80
        }
        var i = 0
        while i < n {
            let c = b[i]
            let l = c | 0x20
            if l == 0x76, i + 3 < n, b[i + 1] | 0x20 == 0x61, b[i + 2] | 0x20 == 0x72, b[i + 3] == 0x28 {   // var(
                t.insert(.hasVar)
            } else if c == 0x65, i + 3 < n, b[i + 1] == 0x6E, b[i + 2] == 0x76, b[i + 3] == 0x28 {        // env(
                t.insert(.hasEnv)
            } else if l == 0x63, i + 11 < n, matchesLower(b, i, currentColorBytes) {                     // currentcolor
                t.insert(.hasCurrentColor)
            }
            // `FontMetrics.usesFontRelativeUnits`: `ch` / `ex` after a digit or dot, not
            // followed by an identifier byte (value ≥ 3 bytes, pair at i ≥ 1).
            if n >= 3, i >= 1, i + 1 < n, isDigitOrDot(b[i - 1]) {
                let a = l, d = b[i + 1] | 0x20
                if (a == 0x63 && d == 0x68) || (a == 0x65 && d == 0x78), i + 2 >= n || !isIdent(b[i + 2]) {
                    t.insert(.chOrEx)
                }
            }
            // `StyleResolver.usesCapOrLineHeightUnit`: `cap` / `rlh` / `lh` after a digit or dot.
            if n >= 3, i >= 1, isDigitOrDot(b[i - 1]) {
                var len = 0
                if i + 2 < n, l == 0x63, b[i + 1] | 0x20 == 0x61, b[i + 2] | 0x20 == 0x70 { len = 3 }
                else if i + 2 < n, l == 0x72, b[i + 1] | 0x20 == 0x6C, b[i + 2] | 0x20 == 0x68 { len = 3 }
                else if i + 1 < n, l == 0x6C, b[i + 1] | 0x20 == 0x68 { len = 2 }
                if len > 0, i + len >= n || !isIdent(b[i + len]) { t.insert(.capOrLh) }
            }
            i += 1
        }
        return t
    }

    /// `s.lowercased().contains(word)` for an ASCII lowercase `word`, on the
    /// bytes (Unicode lowercasing never produces an ASCII letter from a
    /// non-ASCII one that could complete such a word).
    public static func containsASCIICaseInsensitive(_ s: String, _ word: [UInt8]) -> Bool {
        guard !word.isEmpty else { return true }
        var s = s
        return s.withUTF8 { b in
            guard b.count >= word.count else { return false }
            let first = word[0]
            var i = 0
            while i + word.count <= b.count {
                if b[i] | 0x20 == first, matchesLower(b, i, word) { return true }
                i += 1
            }
            return false
        }
    }

    private static let cssWideKeywords: [[UInt8]] = ["inherit", "initial", "unset", "revert", "revert-layer"].map { Array($0.utf8) }
    private static let currentColorBytes: [UInt8] = Array("currentcolor".utf8)

    @inline(__always)
    private static func matchesLower(_ b: UnsafeBufferPointer<UInt8>, _ at: Int, _ word: [UInt8]) -> Bool {
        guard at + word.count <= b.count else { return false }
        for k in 0..<word.count where b[at + k] | 0x20 != word[k] { return false }
        return true
    }
}

/// What the cascade's passes ask of a declaration's property (see `CSSDeclaration`).
nonisolated public struct CSSDeclarationKind: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// `--*` (a custom property).
    public static let custom = CSSDeclarationKind(rawValue: 1 << 0)
    /// `font`, `font-size`, `font-family`, `font-weight`, `font-style` (`StyleResolver.isFontSelectionProperty`).
    public static let fontSelection = CSSDeclarationKind(rawValue: 1 << 1)
    /// `font` or `font-size`.
    public static let fontSizing = CSSDeclarationKind(rawValue: 1 << 2)
    /// `line-height`.
    public static let lineHeight = CSSDeclarationKind(rawValue: 1 << 3)
    /// `all`.
    public static let all = CSSDeclarationKind(rawValue: 1 << 4)
    /// `font` (the shorthand).
    public static let fontShorthand = CSSDeclarationKind(rawValue: 1 << 5)
    /// `font-weight`.
    public static let fontWeight = CSSDeclarationKind(rawValue: 1 << 6)
    /// `animation*` / `-webkit-animation*`.
    public static let animation = CSSDeclarationKind(rawValue: 1 << 7)

    public static func of(_ property: String) -> CSSDeclarationKind {
        if property.utf8.first == 0x2D, property.utf8.dropFirst().first == 0x2D { return .custom }
        switch property {
        case "font": return [.fontSelection, .fontSizing, .fontShorthand]
        case "font-size": return [.fontSelection, .fontSizing]
        case "font-family", "font-style": return .fontSelection
        case "font-weight": return [.fontSelection, .fontWeight]
        case "line-height": return .lineHeight
        case "all": return .all
        default:
            return property.hasPrefix("animation") || property.hasPrefix("-webkit-animation") ? .animation : []
        }
    }
}

nonisolated public struct CSSViewport: Sendable {
    public enum ColorScheme: Sendable {
        case light, dark
    }

    public enum Orientation: Sendable {
        case portrait, landscape
    }

    public let width: Double
    public let height: Double
    public var colorScheme: ColorScheme
    public var prefersReducedMotion: Bool
    /// Device pixel ratio (e.g. 2.0 for Retina, 3.0 for Super Retina).
    public var devicePixelRatio: Double
    /// The *layout* viewport, which `vw`/`vh`/`dvw`/… resolve against
    /// (CSS Values 4 §6.1). `width`/`height` are the values `@media` is
    /// evaluated with — with a device profile selected those are the simulated
    /// device's, not the window's, and the two must not be confused.
    public var layoutViewportSize: (width: Double, height: Double)?
    public var layoutWidth: Double { layoutViewportSize?.width ?? width }
    public var layoutHeight: Double { layoutViewportSize?.height ?? height }

    public var orientation: Orientation {
        height >= width ? .portrait : .landscape
    }

    public init(
        width: Double,
        height: Double,
        colorScheme: ColorScheme = .light,
        prefersReducedMotion: Bool = false,
        devicePixelRatio: Double = 2.0,
        layoutViewportSize: (width: Double, height: Double)? = nil
    ) {
        self.width = width
        self.height = height
        self.colorScheme = colorScheme
        self.prefersReducedMotion = prefersReducedMotion
        self.devicePixelRatio = devicePixelRatio
        self.layoutViewportSize = layoutViewportSize
    }
}

nonisolated public struct CSSMediaQuery: Sendable {
    public enum MediaType: Sendable {
        case all
        case screen
        case print
        case unknown
    }

    public enum PrefersColorScheme: Sendable {
        case light, dark
    }

    public enum MediaOrientation: Sendable {
        case portrait, landscape
    }

    public let mediaType: MediaType
    public let minWidth: Double?
    public let maxWidth: Double?
    public let minHeight: Double?
    public let maxHeight: Double?
    public let prefersColorScheme: PrefersColorScheme?
    public let orientation: MediaOrientation?
    public let prefersReducedMotion: Bool?
    /// Minimum device pixel ratio (from `-webkit-min-device-pixel-ratio` or `min-resolution` in dppx).
    public let minResolution: Double?
    /// Media Queries 4 §2.1: a leading `not` negates the *whole* query, after
    /// the media type and every feature has been evaluated.
    public let negated: Bool
    /// The query's `<media-condition>` (`CSS/CSSMediaQueries.swift`), evaluated with
    /// three-valued logic after the media type. Set by `CSSParser.parseSingleMediaQuery`;
    /// the min/max fields above are then unused (kept for hand-built queries).
    let condition: CSSMediaCondition?
    /// Set on the query an `@container` prelude became (`CSSParser.parseNestedAtRule`): the condition is a container
    /// size query, `matches(viewport)` is only its viewport fallback, and the cascade evaluates it against the
    /// element's query container (`Style/CSSContainerQueries.swift`).
    public var container: CSSContainerCondition? = nil

    public init(
        mediaType: MediaType = .all,
        minWidth: Double? = nil,
        maxWidth: Double? = nil,
        minHeight: Double? = nil,
        maxHeight: Double? = nil,
        prefersColorScheme: PrefersColorScheme? = nil,
        orientation: MediaOrientation? = nil,
        prefersReducedMotion: Bool? = nil,
        minResolution: Double? = nil,
        negated: Bool = false,
        condition: CSSMediaCondition? = nil
    ) {
        self.mediaType = mediaType
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.prefersColorScheme = prefersColorScheme
        self.orientation = orientation
        self.prefersReducedMotion = prefersReducedMotion
        self.minResolution = minResolution
        self.negated = negated
        self.condition = condition
    }

    /// A query that never matches: MQ4 §3.2 turns a malformed query into `not all`.
    static let neverMatches = CSSMediaQuery(mediaType: .unknown)

    public func matches(_ viewport: CSSViewport) -> Bool {
        // MQ4 §3.3: an unknown result stays unknown under `not`, and unknown is false.
        guard let result = matchesIgnoringNegation(viewport) else { return false }
        return negated ? !result : result
    }

    private func matchesIgnoringNegation(_ viewport: CSSViewport) -> Bool? {
        if mediaType == .print || mediaType == .unknown {
            return false
        }
        if let condition { return condition.evaluate(viewport) }
        if let minWidth, viewport.width < minWidth { return false }
        if let maxWidth, viewport.width > maxWidth { return false }
        if let minHeight, viewport.height < minHeight { return false }
        if let maxHeight, viewport.height > maxHeight { return false }

        if let prefersColorScheme {
            switch prefersColorScheme {
            case .light: if viewport.colorScheme != .light { return false }
            case .dark: if viewport.colorScheme != .dark { return false }
            }
        }

        if let orientation {
            switch orientation {
            case .portrait: if viewport.orientation != .portrait { return false }
            case .landscape: if viewport.orientation != .landscape { return false }
            }
        }

        if let prefersReducedMotion {
            if prefersReducedMotion != viewport.prefersReducedMotion { return false }
        }

        if let minResolution, viewport.devicePixelRatio < minResolution {
            return false
        }

        return true
    }
}

/// A CSS rule: selector list + declarations.
nonisolated public struct CSSRule: Sendable {
    public let selectorList: CSSSelectorList
    public let declarations: [CSSDeclaration]
    public let mediaQueries: [CSSMediaQuery]
    /// Source order index within the stylesheet collection (used as cascade tiebreaker).
    public let sourceOrder: Int
    /// Some of `mediaQueries` are `@container` queries (evaluated per element by the cascade).
    public let hasContainerQueries: Bool

    public init(
        selectorList: CSSSelectorList,
        declarations: [CSSDeclaration],
        mediaQueries: [CSSMediaQuery] = [],
        sourceOrder: Int = 0
    ) {
        self.selectorList = selectorList
        self.declarations = declarations
        self.mediaQueries = mediaQueries
        self.sourceOrder = sourceOrder
        self.hasContainerQueries = mediaQueries.contains { $0.container != nil }
    }

    public func matchesViewport(_ viewport: CSSViewport) -> Bool {
        for query in mediaQueries {
            if !query.matches(viewport) {
                return false
            }
        }
        return true
    }

    /// `matchesViewport` with the `@container` queries left to the cascade (the rule index keeps such a rule when
    /// its plain media queries match).
    public func matchesViewportSkippingContainerQueries(_ viewport: CSSViewport) -> Bool {
        for query in mediaQueries where query.container == nil {
            if !query.matches(viewport) { return false }
        }
        return true
    }
}

// MARK: - @font-face

/// One `src` entry of a `@font-face` rule.
nonisolated public struct CSSFontFaceSource: Sendable, Hashable {
    /// Raw URL as written in the stylesheet (may be relative to the stylesheet URL).
    public let url: String
    /// Optional `format("woff2")` hint.
    public let format: String?

    public init(url: String, format: String?) {
        self.url = url
        self.format = format
    }
}

/// A parsed `@font-face` rule.
nonisolated public struct CSSFontFace: Sendable, Hashable {
    /// Family name exactly as declared (case preserved, quotes stripped).
    public let family: String
    /// Remote `url()` sources in declaration order.
    public let sources: [CSSFontFaceSource]
    /// `local()` names, if any.
    public let localNames: [String]
    /// CSS weight range covered by this face (`font-weight: 100 900` → 100...900).
    public let weightRange: ClosedRange<Int>
    /// `normal` or `italic`/`oblique`.
    public let style: String
    /// `font-display` value if declared (`swap`, `block`, ...).
    public let display: String?
    /// URL of the stylesheet this rule came from, when the caller passed one to
    /// `CSSParser.parse(_:sourceURL:)`. Relative `src` URLs resolve against it.
    public let sheetURL: URL?

    public init(
        family: String,
        sources: [CSSFontFaceSource],
        localNames: [String] = [],
        weightRange: ClosedRange<Int> = 400...400,
        style: String = "normal",
        display: String? = nil,
        sheetURL: URL? = nil
    ) {
        self.family = family
        self.sources = sources
        self.localNames = localNames
        self.weightRange = weightRange
        self.style = style
        self.display = display
        self.sheetURL = sheetURL
    }

    /// Returns a copy tagged with the stylesheet it came from.
    public func withSheetURL(_ url: URL?) -> CSSFontFace {
        CSSFontFace(family: family, sources: sources, localNames: localNames,
                    weightRange: weightRange, style: style, display: display, sheetURL: url)
    }

    /// Distance from a requested weight to this face's range (0 when covered).
    public func weightDistance(to weight: Int) -> Int {
        if weightRange.contains(weight) { return 0 }
        return weight < weightRange.lowerBound ? weightRange.lowerBound - weight : weight - weightRange.upperBound
    }
}

// MARK: - @keyframes

/// One keyframe selector block (`from`, `to`, `50%`) with its declarations.
nonisolated public struct CSSKeyframe: Sendable {
    /// Normalised offset 0...1.
    public let offset: Double
    public let declarations: [CSSDeclaration]

    public init(offset: Double, declarations: [CSSDeclaration]) {
        self.offset = offset
        self.declarations = declarations
    }
}

/// A parsed `@keyframes name { ... }` rule; frames sorted by offset.
nonisolated public struct CSSKeyframes: Sendable {
    public let name: String
    public let frames: [CSSKeyframe]

    public init(name: String, frames: [CSSKeyframe]) {
        self.name = name
        self.frames = frames.sorted { $0.offset < $1.offset }
    }
}

/// Process-wide store of at-rules that the renderer needs but that do not travel
/// with the style map: `@font-face` (web fonts) and `@keyframes` (animations).
/// `CSSParser.parse` registers into it as a side effect so external sheets that
/// are re-wrapped by the engine (`CSSStyleSheet(rules:)`) still contribute.
/// Cleared by `CSSValueParser.clearCaches()` on page teardown.
nonisolated public final class CSSAtRuleRegistry: @unchecked Sendable {
    public static let shared = CSSAtRuleRegistry()

    private let lock = NSLock()
    private var _fontFaces: [CSSFontFace] = []
    private var _fontFaceKeys: Set<String> = []
    private var _keyframes: [String: CSSKeyframes] = [:]

    public var fontFaces: [CSSFontFace] {
        lock.lock(); defer { lock.unlock() }
        return _fontFaces
    }

    public func keyframes(named name: String) -> CSSKeyframes? {
        lock.lock(); defer { lock.unlock() }
        return _keyframes[name] ?? _keyframes[name.lowercased()]
    }

    public func register(fontFaces: [CSSFontFace]) {
        guard !fontFaces.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        for face in fontFaces {
            let key = "\(face.family.lowercased())|\(face.style)|\(face.weightRange.lowerBound)-\(face.weightRange.upperBound)|\(face.sources.first?.url ?? "")"
            if _fontFaceKeys.insert(key).inserted {
                _fontFaces.append(face)
            }
        }
    }

    public func register(keyframes: [CSSKeyframes]) {
        guard !keyframes.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        for kf in keyframes {
            _keyframes[kf.name] = kf
            _keyframes[kf.name.lowercased()] = kf
        }
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        _fontFaces.removeAll()
        _fontFaceKeys.removeAll()
        _keyframes.removeAll()
    }

    /// Back/forward cache (BackForwardCache.swift): what a frozen page had registered, put back
    /// at its restore (its `@keyframes` win over same-named ones of the pages shown meanwhile).
    public struct Snapshot { fileprivate let fontFaces: [CSSFontFace]; fileprivate let keyframes: [CSSKeyframes] }
    public func exportState() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        let frames = _keyframes.filter { $0.key == $0.value.name }.map(\.value)
        return Snapshot(fontFaces: _fontFaces, keyframes: frames)
    }
    public func importState(_ s: Snapshot) {
        register(fontFaces: s.fontFaces)
        register(keyframes: s.keyframes)
    }
}

/// A parsed CSS stylesheet containing rules.
nonisolated public struct CSSStyleSheet: Sendable {
    public let rules: [CSSRule]
    /// `@font-face` rules found in this sheet.
    public var fontFaces: [CSSFontFace]
    /// `@keyframes` rules found in this sheet.
    public var keyframes: [CSSKeyframes]

    public init(rules: [CSSRule], fontFaces: [CSSFontFace] = [], keyframes: [CSSKeyframes] = []) {
        self.rules = rules
        self.fontFaces = fontFaces
        self.keyframes = keyframes
    }
}

/// Combines all stylesheets from the document.
nonisolated public struct CSSStyleSheetCollection: Sendable {
    public var sheets: [CSSStyleSheet]

    /// Extract all `<style>` blocks from the DOM and parse them.
    public static func extract(from document: HNode) -> CSSStyleSheetCollection {
        var sheets: [CSSStyleSheet] = []
        extractStyleElements(from: document, into: &sheets)
        return CSSStyleSheetCollection(sheets: sheets)
    }

    private static func extractStyleElements(from node: HNode, into sheets: inout [CSSStyleSheet]) {
        if node.tagName == "style" {
            let cssText = CSSOMSheetOverrides.cssText(ofStyleElement: node)
            let sheet = CSSParser.parse(cssText)
            sheets.append(sheet)
        }
        for child in node.children {
            extractStyleElements(from: child, into: &sheets)
        }
    }

    /// All rules across all sheets in document order.
    public var allRules: [CSSRule] {
        sheets.flatMap(\.rules)
    }

    /// All `@font-face` rules across all sheets.
    public var allFontFaces: [CSSFontFace] {
        sheets.flatMap(\.fontFaces)
    }

    /// All `@keyframes` rules across all sheets.
    public var allKeyframes: [CSSKeyframes] {
        sheets.flatMap(\.keyframes)
    }
}
