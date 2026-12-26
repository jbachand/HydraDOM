import Foundation
import CoreGraphics

// MARK: - CSS Grid 2 template grammar, line names and placement values
//
// The full value of every grid property that the layout needs lives here; `ResolvedStyle` carries it as ONE boxed
// reference (`gridExtras`), because `ResolvedStyle` is materialised on the stack of every recursive layout frame. The
// legacy flat fields (`gridTemplateColumns`, `gridColumn`, …) are still filled, as the percentage-free "indefinite"
// approximation, for the readers that only need a rough track list (the intrinsic-size measurement, the serialiser).

/// Grid 2 §7.2.1 `<track-breadth>` / `<inflexible-breadth>`.
nonisolated public enum CSSGridBreadth: Sendable, Hashable {
    case length(CGFloat)
    /// A percentage, as a 0…1 fraction of the grid container's content box in
    /// that axis; treated as `auto` while that size is indefinite (§7.2.1).
    case percent(CGFloat)
    /// A math function that still holds a percentage.
    case calc(CSSCalcValue)
    /// `<flex>` — `fr`.
    case flex(CGFloat)
    case minContent, maxContent, auto

    /// The px of a `<length-percentage>` breadth, `nil` for every other kind or
    /// when a percentage has no definite basis.
    public func px(base: CGFloat?) -> CGFloat? {
        switch self {
        case .length(let v): return v
        case .percent(let f): return base.map { $0 * f }
        case .calc(let c):
            guard let base else { return nil }
            return c.evaluate(percentBase: Double(base)).map { Swift.max(0, CGFloat($0)) }
        default: return nil
        }
    }

    /// `<fixed-breadth>` = `<length-percentage>`.
    public var isFixed: Bool {
        switch self { case .length, .percent, .calc: return true; default: return false }
    }
}

/// One `<track-size>` (§7.2): a single breadth, `minmax()` or `fit-content()`.
nonisolated public struct CSSGridTrackSize: Sendable, Hashable {
    /// Min and max track sizing functions (§11.1). A lone `<flex>` has an
    /// `auto` minimum.
    public var min: CSSGridBreadth
    public var max: CSSGridBreadth
    /// `fit-content(<length-percentage>)`: `min` is `auto`, `max` is
    /// `max-content` clamped to this argument.
    public var fitContent: CSSGridBreadth?
    /// Written as `minmax()` (the legacy track keeps that distinction).
    public var isMinmax: Bool

    public init(min: CSSGridBreadth, max: CSSGridBreadth,
                fitContent: CSSGridBreadth? = nil, isMinmax: Bool = false) {
        self.min = min; self.max = max; self.fitContent = fitContent; self.isMinmax = isMinmax
    }

    public static let auto = CSSGridTrackSize(min: .auto, max: .auto)
    public static func fixed(_ px: CGFloat) -> CSSGridTrackSize {
        CSSGridTrackSize(min: .length(px), max: .length(px))
    }

    /// `<fixed-size>` (§7.2.3): what an auto repeat and its neighbours need.
    public var isFixedSize: Bool { fitContent == nil && (min.isFixed || max.isFixed) }

    /// The legacy `CSSGridTrack` the §12 sizing code consumes, with every
    /// percentage resolved against `base` (nil = indefinite: a percentage
    /// breadth behaves as `auto`, §7.2.1).
    public func legacyTrack(base: CGFloat?) -> CSSGridTrack {
        if fitContent != nil { return .contentSized }
        if !isMinmax {
            switch max {
            case .length, .percent, .calc:
                return max.px(base: base).map { .fixed($0) } ?? .auto
            case .flex(let f): return .fractional(f)
            case .auto: return .auto
            case .minContent, .maxContent: return .contentSized
            }
        }
        let minPx = min.px(base: base) ?? 0
        switch max {
        case .length, .percent, .calc:
            if let maxPx = max.px(base: base) { return .minmax(minPx, .fixed(maxPx)) }
            return .minmax(minPx, .auto)
        case .flex(let f): return .minmax(minPx, .fractional(f))
        case .auto, .minContent, .maxContent: return .minmax(minPx, .auto)
        }
    }
}

/// `grid-template-columns` / `grid-template-rows` (§7.2), line names included.
nonisolated public struct CSSGridTemplate: Sendable, Hashable {
    /// The explicit track list **without** the auto repeat.
    public var tracks: [CSSGridTrackSize] = []
    /// Line names, `tracks.count + 1` entries. When there is an auto repeat,
    /// `names[autoRepeatIndex]` holds the names written *after* it.
    public var names: [[String]] = [[]]
    public var autoRepeat: CSSGridAutoRepeat = .none
    /// Where the repetitions go in `tracks` (0…tracks.count).
    public var autoRepeatIndex: Int = 0
    /// Names written just *before* the auto repeat.
    public var autoRepeatLeadNames: [String] = []
    public var repeatTracks: [CSSGridTrackSize] = []
    /// `repeatTracks.count + 1` entries.
    public var repeatNames: [[String]] = []
    /// `subgrid <line-name-list>?` (§9).
    public var isSubgrid: Bool = false
    /// The subgrid's own line names, one entry per line from its first line.
    public var subgridNames: [[String]] = []
    /// The track list as written — names, sizes, integer and auto `repeat()`s unexpanded — for the computed value of a
    /// box that is not a grid container (Grid 2 §7.2.6 / CSSOM: "as specified"). nil = built outside the `<track-list>`
    /// grammar (the `grid-template` areas form): serialised from `tracks` / `names` instead.
    public var specifiedEntries: [CSSGridTrackListEntry]?

    public init() {}

    /// The track list with the auto repeat expanded `count` times, its line
    /// names (tracks.count + 1) and the range of repeated tracks.
    public func expanded(repeatCount count: Int)
        -> (tracks: [CSSGridTrackSize], names: [[String]], repeatRange: Range<Int>?) {
        guard autoRepeat != .none, !repeatTracks.isEmpty else { return (tracks, names, nil) }
        var outTracks: [CSSGridTrackSize] = []
        var outNames: [[String]] = []
        func merge(_ a: [String], _ b: [String]) -> [String] { a + b.filter { !a.contains($0) } }
        for i in 0..<autoRepeatIndex {
            outNames.append(names[i]); outTracks.append(tracks[i])
        }
        let start = outTracks.count
        let n = Swift.max(1, count)
        var carry = autoRepeatLeadNames
        for _ in 0..<n {
            outNames.append(merge(carry, repeatNames.first ?? []))
            for j in repeatTracks.indices {
                outTracks.append(repeatTracks[j])
                if j < repeatTracks.count - 1 { outNames.append(repeatNames[j + 1]) }
            }
            carry = repeatNames.last ?? []
        }
        let range = start..<outTracks.count
        outNames.append(merge(carry, names[autoRepeatIndex]))
        for i in autoRepeatIndex..<tracks.count {
            outTracks.append(tracks[i])
            outNames.append(names[i + 1])
        }
        return (outTracks, outNames, range)
    }

    /// The flat list the legacy readers get: the auto repeat once, every
    /// percentage as `auto`.
    public var legacyTracks: [CSSGridTrack] {
        expanded(repeatCount: 1).tracks.map { $0.legacyTrack(base: nil) }
    }
}

/// One component of a `<track-list>` as written (§7.2): what the computed value of a non-grid box keeps.
nonisolated public indirect enum CSSGridTrackListEntry: Sendable, Hashable {
    case names([String])
    case track(CSSGridTrackSize)
    /// `repeat(<integer>, …)` with its body.
    case repeatCount(Int, [CSSGridTrackListEntry])
    /// `repeat(auto-fill | auto-fit, …)` with its body.
    case autoRepeat(CSSGridAutoRepeat, [CSSGridTrackListEntry])
}

/// One `<grid-line>` (§8.3).
nonisolated public enum CSSGridLine: Sendable, Hashable {
    case auto
    /// `<integer> && <custom-ident>?` (the integer is never 0).
    case line(Int, String?)
    /// `<custom-ident>` alone: `<name>-start`/`-end` first, else the first `<name>` line.
    case name(String)
    /// `span && [<integer [1,∞]> || <custom-ident>]`.
    case span(Int, String?)

    public var isAuto: Bool { if case .auto = self { return true }; return false }
    public var isSpan: Bool { if case .span = self { return true }; return false }
}

/// Everything grid that does not fit the legacy flat fields; immutable and
/// boxed so `ResolvedStyle` carries one reference.
nonisolated public final class CSSGridExtras: Sendable, Hashable {
    public struct Fields: Sendable, Hashable {
        public var columns: CSSGridTemplate?
        public var rows: CSSGridTemplate?
        /// `grid-auto-columns` / `grid-auto-rows` (§7.6), nil = `auto`.
        public var autoColumns: [CSSGridTrackSize]?
        public var autoRows: [CSSGridTrackSize]?
        public var columnStart: CSSGridLine = .auto
        public var columnEnd: CSSGridLine = .auto
        public var rowStart: CSSGridLine = .auto
        public var rowEnd: CSSGridLine = .auto

        public init() {}
        var isEmpty: Bool { self == Fields() }
    }

    public let fields: Fields
    public init(_ fields: Fields) { self.fields = fields }

    public static func == (a: CSSGridExtras, b: CSSGridExtras) -> Bool { a.fields == b.fields }
    public func hash(into hasher: inout Hasher) { hasher.combine(fields) }
}

nonisolated extension ResolvedStyle {
    /// Copy-on-write update of the boxed grid values.
    mutating func updateGridExtras(_ change: (inout CSSGridExtras.Fields) -> Void) {
        var f = gridExtras?.fields ?? CSSGridExtras.Fields()
        change(&f)
        gridExtras = f.isEmpty ? nil : CSSGridExtras(f)
    }

    var gridFields: CSSGridExtras.Fields { gridExtras?.fields ?? CSSGridExtras.Fields() }

    /// This grid's columns / rows are `subgrid` (§9).
    var isColumnSubgrid: Bool { gridExtras?.fields.columns?.isSubgrid == true }
    var isRowSubgrid: Bool { gridExtras?.fields.rows?.isSubgrid == true }
}

// MARK: - Grammar

nonisolated extension CSSValueParser {

    enum GridToken: Equatable {
        case names([String])
        case string(String)
        case slash
        case other(String)
    }

    /// Splits a grid value into `[names]`, quoted strings, `/` and everything
    /// else (a function call stays one token). `nil` on unbalanced brackets.
    static func gridTokens(_ s: String) -> [GridToken]? {
        var out: [GridToken] = []
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace { i += 1; continue }
            if ch == "/" { out.append(.slash); i += 1; continue }
            if ch == "[" {
                guard let close = chars[i...].firstIndex(of: "]") else { return nil }
                let inner = String(chars[(i + 1)..<close])
                let idents = inner.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                for id in idents where !isGridCustomIdent(id) { return nil }
                out.append(.names(idents))
                i = close + 1
                continue
            }
            if ch == "\"" || ch == "'" {
                var j = i + 1
                var text = ""
                while j < chars.count, chars[j] != ch {
                    if chars[j] == "\\", j + 1 < chars.count { j += 1 }
                    text.append(chars[j]); j += 1
                }
                guard j < chars.count else { return nil }
                out.append(.string(text))
                i = j + 1
                continue
            }
            if ch == "]" || ch == ")" { return nil }
            var j = i
            var depth = 0
            while j < chars.count {
                let c = chars[j]
                if c == "(" { depth += 1 } else if c == ")" {
                    depth -= 1
                    if depth < 0 { return nil }
                } else if depth == 0, c.isWhitespace || c == "[" || c == "/" || c == "\"" || c == "'" {
                    break
                }
                j += 1
            }
            guard depth == 0 else { return nil }
            out.append(.other(String(chars[i..<j])))
            i = j
        }
        return out
    }

    /// A `<custom-ident>` usable as a grid line name (§7.2.2: not `span`/`auto`,
    /// nor a CSS-wide keyword).
    static func isGridCustomIdent(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first else { return false }
        let lower = s.lowercased()
        if ["span", "auto", "inherit", "initial", "unset", "default", "revert", "revert-layer"]
            .contains(lower) { return false }
        func isNameStart(_ u: Unicode.Scalar) -> Bool {
            (u >= "a" && u <= "z") || (u >= "A" && u <= "Z") || u == "_" || u.value >= 0x80
        }
        func isName(_ u: Unicode.Scalar) -> Bool {
            isNameStart(u) || (u >= "0" && u <= "9") || u == "-"
        }
        let scalars = Array(s.unicodeScalars)
        if first == "-" {
            guard scalars.count > 1, isNameStart(scalars[1]) || scalars[1] == "-" else { return false }
        } else if !isNameStart(first) {
            return false
        }
        return scalars.allSatisfy { isName($0) || $0 == "\\" }
    }

    /// Splits `a, b` at top-level commas.
    static func gridSplitCommas(_ s: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        for ch in s {
            if ch == "(" { depth += 1 } else if ch == ")" { depth -= 1 }
            if ch == ",", depth == 0 {
                parts.append(current.trimmingCharacters(in: .whitespacesAndNewlines)); current = ""
            } else {
                current.append(ch)
            }
        }
        parts.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
        return parts
    }

    /// The argument text of `name(…)` when `token` is exactly that call.
    static func gridFunctionArgs(_ token: String, _ name: String) -> String? {
        let lower = token.lowercased()
        guard lower.hasPrefix(name + "("), lower.hasSuffix(")") else { return nil }
        return String(token.dropFirst(name.count + 1).dropLast())
    }

    func parseGridBreadth(_ token: String, allowFlex: Bool) -> CSSGridBreadth? {
        let lower = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "auto": return .auto
        case "min-content": return .minContent
        case "max-content": return .maxContent
        default: break
        }
        if lower.hasSuffix("fr"), let (n, unit) = Self.scanNumeric(lower), unit == "fr" {
            return allowFlex && n >= 0 ? .flex(CGFloat(n)) : nil
        }
        switch parseLengthPercentage(lower, allowNegative: false) {
        case .px(let px)?: return .length(px)
        case .percent(let f)?: return .percent(f)
        case .calc(let c)?: return .calc(c)
        case nil: return nil
        }
    }

    /// `<track-size>` (§7.2).
    func parseGridTrackSize(_ token: String) -> CSSGridTrackSize? {
        if let inner = Self.gridFunctionArgs(token, "minmax") {
            let args = Self.gridSplitCommas(inner)
            guard args.count == 2,
                  let lo = parseGridBreadth(args[0], allowFlex: false),
                  let hi = parseGridBreadth(args[1], allowFlex: true) else { return nil }
            return CSSGridTrackSize(min: lo, max: hi, isMinmax: true)
        }
        if let inner = Self.gridFunctionArgs(token, "fit-content") {
            guard let arg = parseGridBreadth(inner, allowFlex: false), arg.isFixed else { return nil }
            return CSSGridTrackSize(min: .auto, max: .maxContent, fitContent: arg)
        }
        guard let b = parseGridBreadth(token, allowFlex: true) else { return nil }
        if case .flex = b { return CSSGridTrackSize(min: .auto, max: b) }
        return CSSGridTrackSize(min: b, max: b)
    }

    /// Accumulates a track list with its line names (§7.2.2: adjacent names
    /// merge; a line never repeats a name).
    struct GridTrackListBuilder {
        var tracks: [CSSGridTrackSize] = []
        var names: [[String]] = [[]]
        mutating func addNames(_ n: [String]) {
            for name in n where !names[names.count - 1].contains(name) {
                names[names.count - 1].append(name)
            }
        }
        mutating func addTrack(_ t: CSSGridTrackSize) { tracks.append(t); names.append([]) }
    }

    /// `[ <line-names>? <track-size> ]+ <line-names>?` with `repeat()`; the
    /// body of an integer repeat (`fixedOnly` for an auto repeat's body).
    private func parseGridTrackRun(_ tokens: [GridToken], allowRepeat: Bool,
                                   into b: inout GridTrackListBuilder,
                                   autoRepeat: inout CSSGridTemplate?,
                                   entries: inout [CSSGridTrackListEntry]) -> Bool {
        var lastWasNames = false
        for tok in tokens {
            switch tok {
            case .names(let n):
                if lastWasNames { return false }
                b.addNames(n)
                entries.append(.names(n))
                lastWasNames = true
            case .string, .slash:
                return false
            case .other(let s):
                lastWasNames = false
                if let inner = Self.gridFunctionArgs(s, "repeat") {
                    guard allowRepeat else { return false }
                    let comma = Self.gridSplitCommas(inner)
                    guard comma.count >= 2 else { return false }
                    let countText = comma[0].lowercased()
                    let body = comma.dropFirst().joined(separator: ",")
                    guard let bodyTokens = Self.gridTokens(body) else { return false }
                    var inner = GridTrackListBuilder()
                    var none: CSSGridTemplate? = nil
                    var innerEntries: [CSSGridTrackListEntry] = []
                    guard parseGridTrackRun(bodyTokens, allowRepeat: false, into: &inner,
                                            autoRepeat: &none, entries: &innerEntries),
                          !inner.tracks.isEmpty else { return false }
                    if countText == "auto-fill" || countText == "auto-fit" {
                        // §7.2.3.2: one auto repeat per list, of <fixed-size>s only.
                        guard autoRepeat == nil, inner.tracks.allSatisfy(\.isFixedSize) else { return false }
                        var t = CSSGridTemplate()
                        t.autoRepeat = countText == "auto-fit" ? .autoFit : .autoFill
                        t.autoRepeatIndex = b.tracks.count
                        t.autoRepeatLeadNames = b.names[b.names.count - 1]
                        t.repeatTracks = inner.tracks
                        t.repeatNames = inner.names
                        autoRepeat = t
                        b.names[b.names.count - 1] = []
                        entries.append(.autoRepeat(t.autoRepeat, innerEntries))
                    } else {
                        guard let (n, unit) = Self.scanNumeric(countText), unit.isEmpty,
                              n >= 1, n == n.rounded() else { return false }
                        // WebKit clamps the repetitions of a huge integer repeat.
                        let reps = Swift.min(Int(n), Swift.max(1, 1000 / inner.tracks.count))
                        entries.append(.repeatCount(Int(Swift.min(n, 1_000_000)), innerEntries))
                        for _ in 0..<reps {
                            b.addNames(inner.names[0])
                            for j in inner.tracks.indices {
                                b.addTrack(inner.tracks[j])
                                b.addNames(inner.names[j + 1])
                            }
                        }
                    }
                } else {
                    guard let t = parseGridTrackSize(s) else { return false }
                    b.addTrack(t)
                    entries.append(.track(t))
                }
            }
        }
        return true
    }

    /// `grid-template-columns` / `-rows`: `none` → an empty template (nil
    /// tracks), `nil` when invalid (§7.2).
    func parseGridTemplateValue(_ value: String, allowRepeat: Bool = true) -> CSSGridTemplate?? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "none" { return .some(nil) }
        guard let tokens = Self.gridTokens(trimmed), !tokens.isEmpty else { return nil }
        if case .other(let first) = tokens[0], first.lowercased() == "subgrid" {
            var entries: [CSSGridTrackListEntry] = []
            guard allowRepeat, let names = parseSubgridNames(Array(tokens.dropFirst()), entries: &entries) else { return nil }
            var t = CSSGridTemplate()
            t.isSubgrid = true
            t.subgridNames = names
            t.names = []
            t.specifiedEntries = entries
            return .some(t)
        }
        var b = GridTrackListBuilder()
        var auto: CSSGridTemplate? = nil
        var entries: [CSSGridTrackListEntry] = []
        guard parseGridTrackRun(tokens, allowRepeat: allowRepeat, into: &b, autoRepeat: &auto,
                                entries: &entries) else { return nil }
        var t = auto ?? CSSGridTemplate()
        // §7.2.3.2 <auto-track-list>: with an auto repeat every other track is a <fixed-size>.
        if t.autoRepeat != .none {
            guard b.tracks.allSatisfy(\.isFixedSize) else { return nil }
        } else if b.tracks.isEmpty {
            return nil
        }
        t.tracks = b.tracks
        t.names = b.names
        t.specifiedEntries = entries
        return .some(t)
    }

    /// `subgrid`'s `<line-name-list>`: `[ <line-names> | <name-repeat> ]+`.
    private func parseSubgridNames(_ tokens: [GridToken], entries: inout [CSSGridTrackListEntry]) -> [[String]]? {
        var out: [[String]] = []
        for tok in tokens {
            switch tok {
            case .names(let n): out.append(n); entries.append(.names(n))
            case .other(let s):
                guard let inner = Self.gridFunctionArgs(s, "repeat") else { return nil }
                let parts = Self.gridSplitCommas(inner)
                guard parts.count >= 2, let body = Self.gridTokens(parts.dropFirst().joined(separator: ",")),
                      !body.isEmpty else { return nil }
                var lines: [[String]] = []
                for t in body {
                    guard case .names(let n) = t else { return nil }
                    lines.append(n)
                }
                let countText = parts[0].lowercased()
                if countText == "auto-fill" {
                    out.append(contentsOf: lines)   // one repetition (approximation)
                    entries.append(.autoRepeat(.autoFill, lines.map { .names($0) }))
                } else {
                    guard let (n, unit) = Self.scanNumeric(countText), unit.isEmpty, n >= 1,
                          n == n.rounded() else { return nil }
                    for _ in 0..<Swift.min(Int(n), 1000) { out.append(contentsOf: lines) }
                    entries.append(.repeatCount(Int(Swift.min(n, 1_000_000)), lines.map { .names($0) }))
                }
            default: return nil
            }
        }
        return out
    }

    /// `<track-size>+` (`grid-auto-columns` / `-rows`, §7.6).
    func parseGridAutoTrackList(_ value: String) -> [CSSGridTrackSize]? {
        guard let tokens = Self.gridTokens(value), !tokens.isEmpty else { return nil }
        var out: [CSSGridTrackSize] = []
        for tok in tokens {
            guard case .other(let s) = tok, let t = parseGridTrackSize(s) else { return nil }
            out.append(t)
        }
        return out
    }

    /// One `grid-template-areas` string (§7.3): named cells, null cells (a run
    /// of `.`), `nil` on a trash token.
    static func gridAreaRow(_ s: String) -> [String]? {
        var cells: [String] = []
        var current = ""
        var dots = false
        func flush() {
            if dots { cells.append(".") } else if !current.isEmpty { cells.append(current) }
            current = ""; dots = false
        }
        for u in s.unicodeScalars {
            if u == " " || u == "\t" || u == "\n" || u == "\r" || u == "\u{0C}" {
                flush()
            } else if u == "." {
                if !dots { flush() }
                dots = true
            } else if (u >= "a" && u <= "z") || (u >= "A" && u <= "Z") || (u >= "0" && u <= "9")
                        || u == "-" || u == "_" || u.value >= 0x80 {
                if dots { flush() }
                current.unicodeScalars.append(u)
            } else {
                return nil
            }
        }
        flush()
        return cells
    }

    /// §7.3: every row the same (non-zero) length, every named area a filled rectangle.
    static func gridAreasAreValid(_ rows: [[String]]) -> Bool {
        guard let width = rows.first?.count, width > 0, rows.allSatisfy({ $0.count == width }) else {
            return false
        }
        var boxes: [String: (r0: Int, c0: Int, r1: Int, c1: Int, n: Int)] = [:]
        for (r, row) in rows.enumerated() {
            for (c, name) in row.enumerated() where name != "." {
                if var b = boxes[name] {
                    b.r0 = Swift.min(b.r0, r); b.c0 = Swift.min(b.c0, c)
                    b.r1 = Swift.max(b.r1, r); b.c1 = Swift.max(b.c1, c); b.n += 1
                    boxes[name] = b
                } else {
                    boxes[name] = (r, c, r, c, 1)
                }
            }
        }
        for (_, b) in boxes where (b.r1 - b.r0 + 1) * (b.c1 - b.c0 + 1) != b.n { return false }
        return true
    }

    /// `grid-template-areas: none | <string>+`; `.some([])` for `none`.
    static func parseGridTemplateAreasStrict(_ value: String) -> [[String]]? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "none" { return [] }
        guard let tokens = gridTokens(trimmed), !tokens.isEmpty else { return nil }
        var rows: [[String]] = []
        for tok in tokens {
            guard case .string(let s) = tok, let row = gridAreaRow(s) else { return nil }
            rows.append(row)
        }
        return gridAreasAreValid(rows) ? rows : nil
    }

    /// The parsed `grid-template` shorthand (§7.4).
    struct GridTemplateShorthand {
        var rows: CSSGridTemplate?
        var columns: CSSGridTemplate?
        var areas: [[String]] = []
    }

    func parseGridTemplateShorthand(_ value: String) -> GridTemplateShorthand? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "none" { return GridTemplateShorthand() }
        guard let tokens = Self.gridTokens(trimmed), !tokens.isEmpty else { return nil }
        let slashIndices = tokens.indices.filter { tokens[$0] == .slash }
        guard slashIndices.count <= 1 else { return nil }
        let left = Array(tokens[..<(slashIndices.first ?? tokens.count)])
        let right = slashIndices.first.map { Array(tokens[($0 + 1)...]) }
        let hasStrings = left.contains { if case .string = $0 { return true }; return false }

        if !hasStrings {
            // <'grid-template-rows'> / <'grid-template-columns'>
            guard let right, !left.isEmpty, !right.isEmpty,
                  let rows = parseGridTemplateValue(Self.gridTokensText(left)),
                  let cols = parseGridTemplateValue(Self.gridTokensText(right)) else { return nil }
            return GridTemplateShorthand(rows: rows, columns: cols, areas: [])
        }
        // [ <line-names>? <string> <track-size>? <line-names>? ]+ [ / <explicit-track-list> ]?
        var b = GridTrackListBuilder()
        var areas: [[String]] = []
        var rowOpen = false        // a string whose size has not been given yet
        var namesSinceString = 0
        for tok in left {
            switch tok {
            case .names(let n):
                if rowOpen { b.addTrack(.auto); rowOpen = false }
                namesSinceString += 1
                if namesSinceString > 2 { return nil }
                b.addNames(n)
            case .string(let s):
                if rowOpen { b.addTrack(.auto) }
                guard let row = Self.gridAreaRow(s) else { return nil }
                areas.append(row)
                rowOpen = true
                namesSinceString = 0
            case .other(let s):
                guard rowOpen, Self.gridFunctionArgs(s, "repeat") == nil,
                      let t = parseGridTrackSize(s) else { return nil }
                b.addTrack(t)
                rowOpen = false
            case .slash:
                return nil
            }
        }
        if rowOpen { b.addTrack(.auto) }
        guard Self.gridAreasAreValid(areas) else { return nil }
        var rows = CSSGridTemplate()
        rows.tracks = b.tracks
        rows.names = b.names
        var cols: CSSGridTemplate? = nil
        if let right {
            guard !right.isEmpty,
                  let parsed = parseGridTemplateValue(Self.gridTokensText(right), allowRepeat: false),
                  let c = parsed else { return nil }
            cols = c
        }
        return GridTemplateShorthand(rows: rows, columns: cols, areas: areas)
    }

    /// Re-serialises tokens (for re-parsing one side of a `/`).
    static func gridTokensText(_ tokens: [GridToken]) -> String {
        tokens.map { tok -> String in
            switch tok {
            case .names(let n): return "[" + n.joined(separator: " ") + "]"
            case .string(let s): return "\"" + s + "\""
            case .slash: return "/"
            case .other(let s): return s
            }
        }.joined(separator: " ")
    }

    /// `<grid-line>` (§8.3): `auto | <custom-ident> | [<integer> && <custom-ident>?]
    /// | [span && [<integer [1,∞]> || <custom-ident>]]`.
    static func parseGridLine(_ value: String) -> CSSGridLine? {
        let parts = value.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        if parts.count == 1, parts[0].lowercased() == "auto" { return .auto }
        var span = false
        var integer: Int?
        var ident: String?
        for p in parts {
            let lower = p.lowercased()
            if lower == "span" {
                guard !span else { return nil }
                span = true
            } else if let (n, unit) = scanNumeric(lower), unit.isEmpty {
                guard integer == nil, n == n.rounded(), n != 0, abs(n) < 100_000 else { return nil }
                integer = Int(n)
            } else if isGridCustomIdent(p) {
                guard ident == nil else { return nil }
                ident = p
            } else {
                return nil
            }
        }
        // `span` must come first or last, never between the integer and the name.
        if span, parts.count == 3, parts[1].lowercased() == "span" { return nil }
        if span {
            guard integer != nil || ident != nil else { return nil }
            if let integer, integer < 1 { return nil }
            return .span(integer ?? 1, ident)
        }
        if let integer { return .line(integer, ident) }
        if let ident { return .name(ident) }
        return nil
    }

    /// `grid-row` / `grid-column`: `<grid-line> [ / <grid-line> ]?`; a lone
    /// `<custom-ident>` start is copied to the end (§8.4).
    static func parseGridLinePair(_ value: String) -> (CSSGridLine, CSSGridLine)? {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard (1...2).contains(parts.count), let start = parseGridLine(parts[0]) else { return nil }
        if parts.count == 2 {
            guard let end = parseGridLine(parts[1]) else { return nil }
            return (start, end)
        }
        if case .name = start { return (start, start) }
        return (start, .auto)
    }

    /// `grid-area`: up to four `<grid-line>`s — row-start / column-start /
    /// row-end / column-end, the missing ones copied from a `<custom-ident>`
    /// counterpart or `auto` (§8.4).
    static func parseGridAreaLines(_ value: String) -> [CSSGridLine]? {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard (1...4).contains(parts.count) else { return nil }
        var lines: [CSSGridLine] = []
        for p in parts {
            guard let l = parseGridLine(p) else { return nil }
            lines.append(l)
        }
        func copy(_ l: CSSGridLine) -> CSSGridLine { if case .name = l { return l }; return .auto }
        if lines.count < 2 { lines.append(copy(lines[0])) }
        if lines.count < 3 { lines.append(copy(lines[0])) }
        if lines.count < 4 { lines.append(copy(lines[1])) }
        return lines
    }

    /// The legacy numeric summary of a line pair (`ResolvedStyle.gridColumn`).
    static func legacyPlacement(_ start: CSSGridLine, _ end: CSSGridLine) -> CSSGridPlacement? {
        var p = CSSGridPlacement()
        if case .line(let n, nil) = start { p.start = n }
        if case .line(let n, nil) = end { p.end = n }
        if case .span(let n, nil) = start { p.span = n }
        if case .span(let n, nil) = end { p.span = n }
        if p.start == nil, p.end == nil, p.span == nil { return nil }
        return p
    }

    // MARK: Applying (called from `applyProperty`; false = invalid, nothing written)

    func applyGridTemplateAxis(_ value: String, columns: Bool, to style: inout ResolvedStyle) -> Bool {
        guard let parsed = parseGridTemplateValue(value) else { return false }
        setGridTemplateAxis(parsed, columns: columns, style: &style)
        return true
    }

    private func setGridTemplateAxis(_ template: CSSGridTemplate?, columns: Bool, style: inout ResolvedStyle) {
        let legacy = template.map { $0.isSubgrid ? [] : $0.legacyTracks } ?? []
        if columns {
            style.gridTemplateColumns = legacy
            style.gridColumnsAutoRepeat = template?.autoRepeat ?? .none
            style.gridColumnsAutoRepeatTracks = template?.repeatTracks.map { $0.legacyTrack(base: nil) } ?? []
            style.updateGridExtras { $0.columns = template }
        } else {
            style.gridTemplateRows = legacy
            style.updateGridExtras { $0.rows = template }
        }
    }

    func applyGridAutoTracks(_ value: String, columns: Bool, to style: inout ResolvedStyle) -> Bool {
        guard let list = parseGridAutoTrackList(value) else { return false }
        let legacy = list.map { $0.legacyTrack(base: nil) }
        if columns {
            style.gridAutoColumns = legacy
            style.updateGridExtras { $0.autoColumns = list }
        } else {
            style.gridAutoRows = legacy
            style.updateGridExtras { $0.autoRows = list }
        }
        return true
    }

    func applyGridTemplateAreas(_ value: String, to style: inout ResolvedStyle) -> Bool {
        guard let areas = Self.parseGridTemplateAreasStrict(value) else { return false }
        style.gridTemplateAreas = areas
        return true
    }

    func applyGridTemplateShorthand(_ value: String, to style: inout ResolvedStyle) -> Bool {
        guard let t = parseGridTemplateShorthand(value) else { return false }
        setGridTemplateAxis(t.rows, columns: false, style: &style)
        setGridTemplateAxis(t.columns, columns: true, style: &style)
        style.gridTemplateAreas = t.areas
        return true
    }

    /// `grid-auto-flow: [ row | column ] || dense`.
    static func parseGridAutoFlow(_ value: String) -> CSSGridAutoFlow? {
        let parts = value.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard (1...2).contains(parts.count), Set(parts).count == parts.count else { return nil }
        var column = false, dense = false, axisSeen = false
        for p in parts {
            switch p {
            case "row": guard !axisSeen else { return nil }; axisSeen = true
            case "column": guard !axisSeen else { return nil }; axisSeen = true; column = true
            case "dense": dense = true
            default: return nil
            }
        }
        return column ? (dense ? .columnDense : .column) : (dense ? .rowDense : .row)
    }

    /// The `grid` shorthand (§7.8): a `grid-template`, or one axis explicit and
    /// the other `auto-flow [dense] <auto tracks>?`. Resets every sub-property.
    func applyGridShorthand(_ value: String, to style: inout ResolvedStyle) -> Bool {
        let lower = value.lowercased()
        if !lower.contains("auto-flow") {
            guard let t = parseGridTemplateShorthand(value) else { return false }
            setGridTemplateAxis(t.rows, columns: false, style: &style)
            setGridTemplateAxis(t.columns, columns: true, style: &style)
            style.gridTemplateAreas = t.areas
            style.gridAutoRows = []; style.gridAutoColumns = []
            style.updateGridExtras { $0.autoRows = nil; $0.autoColumns = nil }
            style.gridAutoFlow = .row
            return true
        }
        let halves = value.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard halves.count == 2 else { return false }
        func flowPart(_ s: String) -> (dense: Bool, tracks: [CSSGridTrackSize])? {
            var words = s.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            var sawFlow = false, dense = false
            // `[ auto-flow && dense? ]` comes first, in either order.
            while let w = words.first?.lowercased(), w == "auto-flow" || w == "dense" {
                if w == "auto-flow" {
                    guard !sawFlow else { return nil }
                    sawFlow = true
                } else {
                    guard !dense else { return nil }
                    dense = true
                }
                words.removeFirst()
            }
            guard sawFlow else { return nil }
            if words.isEmpty { return (dense, []) }
            guard let list = parseGridAutoTrackList(words.joined(separator: " ")) else { return nil }
            return (dense, list)
        }
        let leftIsFlow = halves[0].lowercased().contains("auto-flow")
        let rightIsFlow = halves[1].lowercased().contains("auto-flow")
        guard leftIsFlow != rightIsFlow else { return false }
        if leftIsFlow {
            guard let flow = flowPart(halves[0]), let cols = parseGridTemplateValue(halves[1]) else { return false }
            setGridTemplateAxis(nil, columns: false, style: &style)
            setGridTemplateAxis(cols, columns: true, style: &style)
            style.gridAutoRows = flow.tracks.map { $0.legacyTrack(base: nil) }
            style.gridAutoColumns = []
            style.updateGridExtras { $0.autoRows = flow.tracks.isEmpty ? nil : flow.tracks; $0.autoColumns = nil }
            style.gridAutoFlow = flow.dense ? .rowDense : .row
        } else {
            guard let flow = flowPart(halves[1]), let rows = parseGridTemplateValue(halves[0]) else { return false }
            setGridTemplateAxis(rows, columns: false, style: &style)
            setGridTemplateAxis(nil, columns: true, style: &style)
            style.gridAutoColumns = flow.tracks.map { $0.legacyTrack(base: nil) }
            style.gridAutoRows = []
            style.updateGridExtras { $0.autoColumns = flow.tracks.isEmpty ? nil : flow.tracks; $0.autoRows = nil }
            style.gridAutoFlow = flow.dense ? .columnDense : .column
        }
        style.gridTemplateAreas = []
        return true
    }

    /// `grid-row` / `grid-column` / their longhands / `grid-area`.
    func applyGridPlacement(_ property: String, _ value: String, to style: inout ResolvedStyle) -> Bool {
        switch property {
        case "grid-area":
            guard let l = Self.parseGridAreaLines(value) else { return false }
            style.updateGridExtras {
                $0.rowStart = l[0]; $0.columnStart = l[1]; $0.rowEnd = l[2]; $0.columnEnd = l[3]
            }
            style.gridAreaName = nil
            if case .name(let n) = l[0], l[1] == l[0], l[2] == l[0], l[3] == l[0] { style.gridAreaName = n }
        case "grid-row", "grid-column":
            guard let (s, e) = Self.parseGridLinePair(value) else { return false }
            if property == "grid-row" {
                style.updateGridExtras { $0.rowStart = s; $0.rowEnd = e }
            } else {
                style.updateGridExtras { $0.columnStart = s; $0.columnEnd = e }
            }
        case "grid-row-start", "grid-row-end", "grid-column-start", "grid-column-end":
            guard let l = Self.parseGridLine(value) else { return false }
            style.updateGridExtras {
                switch property {
                case "grid-row-start": $0.rowStart = l
                case "grid-row-end": $0.rowEnd = l
                case "grid-column-start": $0.columnStart = l
                default: $0.columnEnd = l
                }
            }
        default:
            return true
        }
        let f = style.gridFields
        style.gridRow = Self.legacyPlacement(f.rowStart, f.rowEnd)
        style.gridColumn = Self.legacyPlacement(f.columnStart, f.columnEnd)
        return true
    }
}

// MARK: - Computed-value serialisation (CSSOM)
//
// The strings `getComputedStyle` hands back for the grid properties of a box, in WebKit's form (measured against
// WKWebView): `repeat()` kept for a non-grid box, `minmax(auto, 1fr)` as `1fr`, lengths in px, percentages as
// percentages, `calc(10% + 5px)`, areas as one quoted string per row, `<grid-line>` as `2 foo` / `span 2` / `span foo`.
// The *resolved* `grid-template-*` of a grid container (used px per track) is built in `ComputedStyleSerializer` from
// layout; everything here is the computed value.
nonisolated public enum CSSGridSerialization {

    /// WebKit's number formatting (integers bare, else 6 significant digits).
    static func num(_ v: Double) -> String {
        if !v.isFinite { return "0" }
        if abs(v.rounded() - v) < 1e-6 { return String(Int(v.rounded())) }
        var s = String(format: "%.6g", v)
        if s.contains("e") { s = String(format: "%.4f", v) }
        while s.contains("."), s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s == "-0" ? "0" : s
    }

    public static func breadth(_ b: CSSGridBreadth) -> String {
        switch b {
        case .length(let v): return num(Double(v)) + "px"
        case .percent(let f): return num(Double(f) * 100) + "%"
        case .calc(var c):
            // The grammar's `[0,∞]` clamp (`max(0px, …)`) is ours, not the author's.
            if case .function("max", let args) = c, args.count == 2,
               case .linear(0, 0) = args[0] { c = args[1] }
            // WebKit orders the percentage first: `calc(10% + 5px)`.
            if case .linear(let px, let pct) = c, px != 0, pct != 0 {
                return "calc(\(num(pct))% \(px < 0 ? "-" : "+") \(num(abs(px)))px)"
            }
            return c.serialized(unit: "px")
        case .flex(let f): return num(Double(f)) + "fr"
        case .minContent: return "min-content"
        case .maxContent: return "max-content"
        case .auto: return "auto"
        }
    }

    public static func trackSize(_ t: CSSGridTrackSize) -> String {
        if let fc = t.fitContent { return "fit-content(\(breadth(fc)))" }
        if t.isMinmax {
            // `minmax(auto, <flex>)` is what a lone `<flex>` means; WebKit prints the flex.
            if case .auto = t.min, case .flex = t.max { return breadth(t.max) }
            return "minmax(\(breadth(t.min)), \(breadth(t.max)))"
        }
        return breadth(t.max)
    }

    public static func lineNames(_ n: [String]) -> String { "[" + n.joined(separator: " ") + "]" }

    /// `keepEmptyNames`: a subgrid's `<line-name-list>` keeps its `[]`s.
    public static func entries(_ list: [CSSGridTrackListEntry], keepEmptyNames: Bool = false) -> String {
        list.compactMap { e -> String? in
            switch e {
            case .names(let n): return n.isEmpty && !keepEmptyNames ? nil : lineNames(n)
            case .track(let t): return trackSize(t)
            case .repeatCount(let n, let body):
                return "repeat(\(n), \(entries(body, keepEmptyNames: keepEmptyNames)))"
            case .autoRepeat(let kind, let body):
                return "repeat(\(kind == .autoFit ? "auto-fit" : "auto-fill"), \(entries(body, keepEmptyNames: keepEmptyNames)))"
            }
        }.joined(separator: " ")
    }

    /// `grid-template-columns` / `-rows` as specified (a box that is not a grid container).
    public static func specifiedTemplate(_ t: CSSGridTemplate?) -> String {
        guard let t else { return "none" }
        if t.isSubgrid {
            if let e = t.specifiedEntries, !e.isEmpty { return "subgrid " + entries(e, keepEmptyNames: true) }
            return (["subgrid"] + t.subgridNames.map(lineNames)).joined(separator: " ")
        }
        if let e = t.specifiedEntries, !e.isEmpty { return entries(e) }
        var parts: [String] = []
        for i in 0...t.tracks.count {
            if i < t.names.count, !t.names[i].isEmpty { parts.append(lineNames(t.names[i])) }
            if i < t.tracks.count { parts.append(trackSize(t.tracks[i])) }
        }
        return parts.isEmpty ? "none" : parts.joined(separator: " ")
    }

    /// `grid-auto-columns` / `-rows` (§7.6); nil / empty = `auto`.
    public static func autoTracks(_ list: [CSSGridTrackSize]?) -> String {
        guard let list, !list.isEmpty else { return "auto" }
        return list.map(trackSize).joined(separator: " ")
    }

    /// `grid-template-areas` (§7.3): `none`, or one quoted string per row.
    public static func areas(_ rows: [[String]]) -> String {
        guard !rows.isEmpty else { return "none" }
        return rows.map { "\"" + $0.joined(separator: " ") + "\"" }.joined(separator: " ")
    }

    public static func autoFlow(_ f: CSSGridAutoFlow) -> String {
        switch f {
        case .row: return "row"
        case .column: return "column"
        case .rowDense: return "row dense"
        case .columnDense: return "column dense"
        }
    }

    /// One `<grid-line>` (§8.3) as WebKit prints it: `auto`, `2`, `2 foo`,
    /// `foo`, `span 2`, `span foo`, `span 2 foo`.
    public static func line(_ l: CSSGridLine) -> String {
        switch l {
        case .auto: return "auto"
        case .line(let n, nil): return String(n)
        case .line(let n, let name?): return "\(n) \(name)"
        case .name(let name): return name
        case .span(let n, nil): return "span \(n)"
        case .span(let n, let name?): return n == 1 ? "span \(name)" : "span \(n) \(name)"
        }
    }

    /// The value a shorthand fills an omitted `<grid-line>` with (§8.4): a lone
    /// `<custom-ident>` is copied, anything else becomes `auto`.
    static func omittedCopy(_ l: CSSGridLine) -> CSSGridLine {
        if case .name = l { return l }
        return .auto
    }

    /// `grid-row` / `grid-column`: the end is left out when the shorthand
    /// would restore it.
    public static func linePair(_ start: CSSGridLine, _ end: CSSGridLine) -> String {
        end == omittedCopy(start) ? line(start) : "\(line(start)) / \(line(end))"
    }

    /// `grid-area`: row-start / column-start / row-end / column-end, trailing
    /// values the shorthand would restore left out.
    public static func area(_ f: CSSGridExtras.Fields) -> String {
        var parts = [f.rowStart, f.columnStart, f.rowEnd, f.columnEnd]
        if parts[3] == omittedCopy(parts[1]) {
            parts.removeLast()
            if parts[2] == omittedCopy(parts[0]) {
                parts.removeLast()
                if parts[1] == omittedCopy(parts[0]) { parts.removeLast() }
            }
        }
        return parts.map(line).joined(separator: " / ")
    }
}
