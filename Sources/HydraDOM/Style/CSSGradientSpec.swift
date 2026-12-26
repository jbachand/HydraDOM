import Foundation
import CoreGraphics
import SwiftUI

// MARK: - CSS Images 3 gradients, as specified
//
// `CSSLinearGradient` (ResolvedStyle.swift) models a gradient the way
// `CAGradientLayer` wants it: stops normalised to 0…1 and a start/end point in
// the unit square. That loses everything the box size decides — the gradient
// line of a non-axis angle (Images 3 §3.1.1: |W sin a| + |H cos a|), the
// "magic corner" angle of `to top right`, stop positions given as lengths,
// colour hints (§3.4.2), repeating gradients (§3.2), the radial ending shape
// and its `at` position (§3.1.2), and conic gradients (§3.3). This file keeps
// the gradient **as specified**; `HydraDOM/Core/CSSGradientRenderer.swift` resolves
// it against a concrete tile size and paints it with CoreGraphics.
//
// `cssText` is WebKit's computed-value serialisation (colours as `rgb()`), read
// by the computed-style instrument.

/// A gradient colour in sRGB, 0…1 per channel, non-premultiplied.
nonisolated public struct CSSGradientRGBA: Sendable, Hashable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double
}

/// A colour-stop or colour-hint position.
nonisolated public enum CSSGradientLength: Sendable, Hashable {
    /// A `<percentage>` as a 0…1 fraction (of the gradient line / ray, or of a
    /// full turn for a conic gradient).
    case fraction(Double)
    /// A `<length>` in px.
    case px(Double)
    /// An `<angle>` in degrees (conic gradients only).
    case degrees(Double)
    /// A math function that still holds a percentage.
    case calc(CSSCalcValue)

    /// The position as a fraction of `length` — the gradient line (linear), the
    /// gradient ray (radial), or 360 (conic, in degrees).
    public func fraction(of length: Double) -> Double {
        switch self {
        case .fraction(let f): return f
        case .px(let v): return length > 0 ? v / length : 0
        case .degrees(let d): return d / 360
        case .calc(let c):
            let v = c.evaluate(percentBase: length) ?? 0
            return length > 0 ? v / length : 0
        }
    }

    var css: String {
        switch self {
        case .fraction(let f): return CSSGradientSpec.fmt(f * 100) + "%"
        case .px(let v): return CSSGradientSpec.fmt(v) + "px"
        case .degrees(let d): return CSSGradientSpec.fmt(d) + "deg"
        case .calc(let c): return c.serialized(unit: "px")
        }
    }
}

/// One entry of a `<color-stop-list>`.
nonisolated public enum CSSGradientItem: Sendable, Hashable {
    case stop(CSSGradientRGBA, CSSGradientLength?)
    case hint(CSSGradientLength)
}

/// `closest-side | closest-corner | farthest-side | farthest-corner`.
nonisolated public enum CSSRadialExtent: String, Sendable, Hashable {
    case closestSide = "closest-side"
    case closestCorner = "closest-corner"
    case farthestSide = "farthest-side"
    case farthestCorner = "farthest-corner"
}

/// A gradient image as specified (Images 3 §3). Immutable and boxed, so a
/// `CSSLinearGradient` carrying one stays small inside `ResolvedStyle`.
nonisolated public final class CSSGradientSpec: Sendable {
    public enum Kind: Sendable, Hashable { case linear, radial, conic }

    public let kind: Kind
    public let repeating: Bool
    public let items: [CSSGradientItem]
    /// Linear: the direction in CSS degrees (0 = to top, clockwise). Ignored
    /// when `cornerX`/`cornerY` name a corner (`to top right`), whose angle
    /// depends on the box (§3.1.1 "magic corners").
    public let angle: Double
    /// -1 left / +1 right, 0 none.
    public let cornerX: Int
    /// -1 top / +1 bottom, 0 none.
    public let cornerY: Int
    /// Radial: the ending shape.
    public let circle: Bool
    /// Radial: an extent keyword, or nil when explicit radii are given.
    public let extent: CSSRadialExtent?
    public let radiusX: CSSGradientLength?
    public let radiusY: CSSGradientLength?
    /// Radial / conic: the centre (`at <position>`, default `center`).
    public let center: CSSBackgroundPosition
    /// Conic: `from <angle>` in degrees.
    public let fromDegrees: Double
    /// WebKit's computed-value serialisation.
    public let cssText: String

    init(kind: Kind, repeating: Bool, items: [CSSGradientItem], angle: Double, cornerX: Int, cornerY: Int,
         circle: Bool, extent: CSSRadialExtent?, radiusX: CSSGradientLength?, radiusY: CSSGradientLength?,
         center: CSSBackgroundPosition, fromDegrees: Double, cssText: String) {
        self.kind = kind
        self.repeating = repeating
        self.items = items
        self.angle = angle
        self.cornerX = cornerX
        self.cornerY = cornerY
        self.circle = circle
        self.extent = extent
        self.radiusX = radiusX
        self.radiusY = radiusY
        self.center = center
        self.fromDegrees = fromDegrees
        self.cssText = cssText
    }

    /// The stop colours in order (hints skipped), for the legacy
    /// `CSSLinearGradient.colors` consumers.
    public var stopColors: [CSSGradientRGBA] {
        items.compactMap { if case .stop(let c, _) = $0 { return c } else { return nil } }
    }

    static func fmt(_ v: Double) -> String {
        if !v.isFinite { return "0" }
        if abs(v.rounded() - v) < 1e-6 { return String(Int(v.rounded())) }
        var s = String(format: "%.6g", v)
        if s.contains("e") { s = String(format: "%.4f", v) }
        while s.contains("."), s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    static func colorCSS(_ c: CSSGradientRGBA) -> String {
        func ch(_ x: Double) -> Int { Int((max(0, min(1, x)) * 255).rounded()) }
        if c.a >= 0.999 { return "rgb(\(ch(c.r)), \(ch(c.g)), \(ch(c.b)))" }
        return "rgba(\(ch(c.r)), \(ch(c.g)), \(ch(c.b)), \(fmt(max(0, c.a))))"
    }

    static func positionCSS(_ v: CSSBackgroundPosition.Value) -> String {
        switch v {
        case .percentage(let p): return fmt(Double(p) * 100) + "%"
        case .pixels(let px): return fmt(Double(px)) + "px"
        case .offset(let p, let px):
            return "calc(\(fmt(Double(p) * 100))% \(px < 0 ? "-" : "+") \(fmt(Double(abs(px))))px)"
        case .calc(let c): return c.serialized(unit: "px")
        }
    }
}

// MARK: - Parsing

nonisolated extension CSSValueParser {

    /// Splits `s` on top-level whitespace (parentheses kept whole).
    static func splitGradientTokens(_ s: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var depth = 0
        for ch in s {
            if ch == "(" { depth += 1 }
            if ch == ")" { depth = max(0, depth - 1) }
            if ch.isWhitespace && depth == 0 {
                if !current.isEmpty { tokens.append(current); current = "" }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    /// Parses one gradient function — `linear-`, `radial-` or `conic-gradient`,
    /// their `repeating-` forms and the `-webkit-` prefixed legacy syntax — into
    /// its specified form. `text` is the function (`name(args)`), nothing else.
    /// nil when the value is not a valid gradient; callers then keep the
    /// `CAGradientLayer` approximation.
    func parseGradientSpec(_ text: String) -> CSSGradientSpec? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let open = t.firstIndex(of: "("), t.hasSuffix(")") else { return nil }
        var name = t[..<open].lowercased()
        let inner = String(t[t.index(after: open)..<t.index(before: t.endIndex)])
        var legacy = false
        if name.hasPrefix("-webkit-") { legacy = true; name.removeFirst(8) }
        var repeating = false
        if name.hasPrefix("repeating-") { repeating = true; name.removeFirst(10) }
        let kind: CSSGradientSpec.Kind
        switch name {
        case "linear-gradient": kind = .linear
        case "radial-gradient": kind = .radial
        case "conic-gradient": kind = legacy ? .linear : .conic
        default: return nil
        }
        if legacy && kind != .linear { return nil }

        var args = Self.splitTopLevelCommaList(inner)
        guard !args.isEmpty else { return nil }

        var angle: Double = 180
        var cornerX = 0, cornerY = 0
        var directionCSS: String? = nil
        var circle = false
        var extent: CSSRadialExtent? = .farthestCorner
        var radiusX: CSSGradientLength? = nil
        var radiusY: CSSGradientLength? = nil
        var center = CSSBackgroundPosition(x: .percentage(0.5), y: .percentage(0.5))
        var fromDegrees: Double = 0
        var prelude: [String] = []

        let first = args[0].lowercased()
        let firstTokens = Self.splitGradientTokens(first)
        switch kind {
        case .linear:
            if firstTokens.first == "to", !legacy {
                var h = 0, v = 0
                for tok in firstTokens.dropFirst() {
                    switch tok {
                    case "left": guard h == 0 else { return nil }; h = -1
                    case "right": guard h == 0 else { return nil }; h = 1
                    case "top": guard v == 0 else { return nil }; v = -1
                    case "bottom": guard v == 0 else { return nil }; v = 1
                    default: return nil
                    }
                }
                guard h != 0 || v != 0, firstTokens.count <= 3 else { return nil }
                if h != 0 && v != 0 {
                    cornerX = h; cornerY = v
                    directionCSS = "to \(h < 0 ? "left" : "right") \(v < 0 ? "top" : "bottom")"
                } else {
                    angle = h == 1 ? 90 : h == -1 ? 270 : v == -1 ? 0 : 180
                    if !(v == 1 && h == 0) { directionCSS = "to " + (h == 1 ? "right" : h == -1 ? "left" : "top") }
                }
                args.removeFirst()
            } else if legacy, firstTokens.allSatisfy({ ["left", "right", "top", "bottom", "center"].contains($0) }) {
                // `-webkit-linear-gradient(top, …)`: the keyword names the
                // *starting* side.
                var h = 0, v = 0
                for tok in firstTokens {
                    if tok == "left" { h = 1 } else if tok == "right" { h = -1 }
                    else if tok == "top" { v = 1 } else if tok == "bottom" { v = -1 }
                }
                if h != 0 && v != 0 { cornerX = h; cornerY = v }
                else { angle = h == 1 ? 90 : h == -1 ? 270 : v == -1 ? 0 : 180 }
                directionCSS = first
                args.removeFirst()
            } else if firstTokens.count == 1, let deg = Self.gradientAngle(firstTokens[0]) {
                // Legacy angles run counter-clockwise from east.
                angle = legacy ? 90 - deg : deg
                directionCSS = Self.angleCSS(firstTokens[0])
                args.removeFirst()
            }
        case .radial:
            if parseGradientStopTokens(firstTokens, conic: false) == nil {
                // `[<shape> || <size>]? [at <position>]?`
                var sizeTokens: [String] = []
                var posTokens: [String]? = nil
                for tok in firstTokens {
                    if posTokens != nil { posTokens!.append(tok) }
                    else if tok == "at" { posTokens = [] }
                    else { sizeTokens.append(tok) }
                }
                var shape: String? = nil
                var lengths: [CSSGradientLength] = []
                var keyword: CSSRadialExtent? = nil
                for tok in sizeTokens {
                    if tok == "circle" || tok == "ellipse" {
                        guard shape == nil else { return nil }
                        shape = tok
                    } else if let k = CSSRadialExtent(rawValue: tok) {
                        guard keyword == nil, lengths.isEmpty else { return nil }
                        keyword = k
                    } else if let l = gradientLengthPercentage(tok), keyword == nil {
                        lengths.append(l)
                    } else {
                        return nil
                    }
                }
                guard lengths.count <= 2 else { return nil }
                if lengths.count == 1 {
                    guard shape != "ellipse", case .px = lengths[0] else { return nil }
                    circle = true
                    extent = nil
                    radiusX = lengths[0]
                } else if lengths.count == 2 {
                    guard shape != "circle" else { return nil }
                    circle = false
                    extent = nil
                    radiusX = lengths[0]
                    radiusY = lengths[1]
                } else {
                    circle = shape == "circle"
                    extent = keyword ?? .farthestCorner
                }
                // WebKit's serialisation: `circle` only when the shape is not
                // implied by a single length; the default extent is omitted.
                if !lengths.isEmpty {
                    prelude.append(lengths.map(\.css).joined(separator: " "))
                } else {
                    var parts: [String] = []
                    if circle { parts.append("circle") }
                    if let e = extent, e != .farthestCorner { parts.append(e.rawValue) }
                    if !parts.isEmpty { prelude.append(parts.joined(separator: " ")) }
                }
                if let posTokens {
                    guard !posTokens.isEmpty, let p = parseBackgroundPositionStrict(posTokens) else { return nil }
                    center = p
                    prelude.append("at " + CSSGradientSpec.positionCSS(p.x) + " " + CSSGradientSpec.positionCSS(p.y))
                }
                args.removeFirst()
            }
        case .conic:
            if firstTokens.first == "from" || firstTokens.first == "at" {
                var i = 0
                if firstTokens[i] == "from" {
                    guard firstTokens.count > 1, let d = Self.gradientAngle(firstTokens[1]) else { return nil }
                    fromDegrees = d
                    prelude.append("from " + Self.angleCSS(firstTokens[1]))
                    i = 2
                }
                if i < firstTokens.count {
                    guard firstTokens[i] == "at", firstTokens.count > i + 1,
                          let p = parseBackgroundPositionStrict(Array(firstTokens[(i + 1)...])) else { return nil }
                    center = p
                    prelude.append("at " + CSSGradientSpec.positionCSS(p.x) + " " + CSSGradientSpec.positionCSS(p.y))
                }
                args.removeFirst()
            }
        }

        // `<color-stop-list>`: stops with 0-2 positions, single-position hints
        // strictly between two stops.
        var items: [CSSGradientItem] = []
        var itemCSS: [String] = []
        for arg in args {
            let tokens = Self.splitGradientTokens(arg.lowercased())
            guard !tokens.isEmpty else { return nil }
            if tokens.count == 1, let hint = gradientPosition(tokens[0], conic: kind == .conic) {
                guard case .stop? = items.last else { return nil }
                items.append(.hint(hint))
                itemCSS.append(hint.css)
                continue
            }
            guard let stop = parseGradientStopTokens(tokens, conic: kind == .conic) else { return nil }
            let color = CSSGradientSpec.colorCSS(stop.color)
            if stop.positions.isEmpty {
                items.append(.stop(stop.color, nil))
                itemCSS.append(color)
            }
            for p in stop.positions {
                items.append(.stop(stop.color, p))
                itemCSS.append(color + " " + p.css)
            }
        }
        let stopCount = items.filter { if case .stop = $0 { return true } else { return false } }.count
        guard stopCount >= 2, case .stop? = items.last else { return nil }

        var head = (legacy ? "-webkit-" : "") + (repeating ? "repeating-" : "")
        head += kind == .linear ? "linear-gradient(" : kind == .radial ? "radial-gradient(" : "conic-gradient("
        var parts: [String] = []
        if let directionCSS { parts.append(directionCSS) }
        if !prelude.isEmpty { parts.append(prelude.joined(separator: " ")) }
        parts += itemCSS
        let css = head + parts.joined(separator: ", ") + ")"

        return CSSGradientSpec(kind: kind, repeating: repeating, items: items, angle: angle,
                               cornerX: cornerX, cornerY: cornerY, circle: circle, extent: extent,
                               radiusX: radiusX, radiusY: radiusY, center: center,
                               fromDegrees: fromDegrees, cssText: css)
    }

    /// `<angle>` in degrees; a unitless `0` is an angle too.
    static func gradientAngle(_ tok: String) -> Double? {
        let a = tok.lowercased()
        if a == "0" { return 0 }
        guard a.hasSuffix("deg") || a.hasSuffix("rad") || a.hasSuffix("turn") || a.hasSuffix("grad") else { return nil }
        return parseAngleDegrees(a)
    }

    static func angleCSS(_ tok: String) -> String {
        let a = tok.lowercased()
        if a.hasSuffix("deg"), let v = Double(a.dropLast(3)) { return CSSGradientSpec.fmt(v) + "deg" }
        if a == "0" { return "0deg" }
        return a
    }

    /// A `<length-percentage>` for a stop, hint or radius.
    private func gradientLengthPercentage(_ tok: String) -> CSSGradientLength? {
        switch parseLengthPercentage(tok, allowNegative: true) {
        case .px(let v)?: return .px(Double(v))
        case .percent(let f)?: return .fraction(Double(f))
        case .calc(let c)?: return .calc(c)
        case nil: return nil
        }
    }

    /// A stop / hint position: a `<length-percentage>`, or for a conic
    /// gradient an `<angle-percentage>`.
    private func gradientPosition(_ tok: String, conic: Bool) -> CSSGradientLength? {
        if conic {
            if tok.hasSuffix("%"), let v = Double(tok.dropLast()) { return .fraction(v / 100) }
            return Self.gradientAngle(tok).map { .degrees($0) }
        }
        return gradientLengthPercentage(tok)
    }

    /// `<color> <position>{0,2}` (either order).
    private func parseGradientStopTokens(_ tokens: [String], conic: Bool)
        -> (color: CSSGradientRGBA, positions: [CSSGradientLength])? {
        guard !tokens.isEmpty, tokens.count <= 3 else { return nil }
        var color: CSSGradientRGBA? = nil
        var positions: [CSSGradientLength] = []
        for tok in tokens {
            if color == nil, let c = Self.parseColorRGBA(tok) {
                color = CSSGradientRGBA(r: c.r, g: c.g, b: c.b, a: c.a)
            } else if let p = gradientPosition(tok, conic: conic) {
                positions.append(p)
            } else {
                return nil
            }
        }
        guard let color, positions.count <= 2 else { return nil }
        return (color, positions)
    }
}

// MARK: - <bg-position> (Backgrounds 3 §2.5), shared by `background-position`,
// `object-position` and the gradients' `at <position>`.

nonisolated extension CSSValueParser {

    /// Parses a 1-4 value `<bg-position>` from its (paren-aware) tokens. Edge
    /// offsets (`right 10px bottom 5px`) are measured from the named edge, so a
    /// `right`/`bottom` offset becomes `100% - offset`; math functions keep
    /// their percentage, resolved later against (area − image). nil = invalid.
    func parseBackgroundPositionStrict(_ rawTokens: [String]) -> CSSBackgroundPosition? {
        let tokens = rawTokens.map { $0.lowercased() }
        guard (1...4).contains(tokens.count) else { return nil }
        enum Axis { case h, v, either }
        func keyword(_ t: String) -> (axis: Axis, fraction: CGFloat)? {
            switch t {
            case "left": return (.h, 0)
            case "right": return (.h, 1)
            case "top": return (.v, 0)
            case "bottom": return (.v, 1)
            case "center": return (.either, 0.5)
            default: return nil
            }
        }
        func length(_ t: String) -> CSSBackgroundPosition.Value? {
            switch parseLengthPercentage(t, allowNegative: true) {
            case .px(let v)?: return .pixels(v)
            case .percent(let f)?: return .percentage(f)
            case .calc(let c)?: return .calc(c)
            case nil: return nil
            }
        }
        /// `edge offset`: from the start edge the offset is the value itself,
        /// from the end edge it is `100% - offset`.
        func fromEdge(_ fraction: CGFloat, _ offset: CSSBackgroundPosition.Value?) -> CSSBackgroundPosition.Value {
            guard let offset else { return .percentage(fraction) }
            if fraction == 0 { return offset }
            switch offset {
            case .pixels(let px): return .offset(percent: 1, px: -px)
            case .percentage(let p): return .percentage(1 - p)
            case .offset(let p, let px): return .offset(percent: 1 - p, px: -px)
            case .calc(let c): return .calc(.sum([.linear(scalar: 0, percent: 100), .scaled(c, -1)]))
            }
        }

        if tokens.count <= 2 {
            let a = tokens[0]
            let b = tokens.count == 2 ? tokens[1] : nil
            let ka = keyword(a), kb = b.flatMap(keyword)
            let la = ka == nil ? length(a) : nil
            let lb = b != nil && kb == nil ? length(b!) : nil
            if ka == nil && la == nil { return nil }
            if let b, kb == nil && lb == nil { _ = b; return nil }
            guard let b else {
                if let ka {
                    if ka.axis == .v { return CSSBackgroundPosition(x: .percentage(0.5), y: .percentage(ka.fraction)) }
                    return CSSBackgroundPosition(x: .percentage(ka.fraction), y: .percentage(0.5))
                }
                return CSSBackgroundPosition(x: la!, y: .percentage(0.5))
            }
            _ = b
            // Keyword pairs may come in either order (`top left`).
            if let ka, let kb {
                if ka.axis == .v || kb.axis == .h {
                    guard ka.axis != .h, kb.axis != .v else { return nil }
                    return CSSBackgroundPosition(x: .percentage(kb.fraction), y: .percentage(ka.fraction))
                }
                return CSSBackgroundPosition(x: .percentage(ka.fraction), y: .percentage(kb.fraction))
            }
            // With a length the first is horizontal, the second vertical.
            if let ka, ka.axis == .v { return nil }
            if let kb, kb.axis == .h { return nil }
            let x = ka.map { CSSBackgroundPosition.Value.percentage($0.fraction) } ?? la!
            let y = kb.map { CSSBackgroundPosition.Value.percentage($0.fraction) } ?? lb!
            return CSSBackgroundPosition(x: x, y: y)
        }

        // 3 or 4 values: `<keyword> <offset>?` twice.
        var pairs: [(axis: Axis, fraction: CGFloat, offset: CSSBackgroundPosition.Value?)] = []
        var i = 0
        while i < tokens.count {
            guard let k = keyword(tokens[i]) else { return nil }
            var off: CSSBackgroundPosition.Value? = nil
            if i + 1 < tokens.count, keyword(tokens[i + 1]) == nil {
                guard k.axis != .either, let l = length(tokens[i + 1]) else { return nil }
                off = l
                i += 1
            }
            pairs.append((k.axis, k.fraction, off))
            i += 1
        }
        guard pairs.count == 2 else { return nil }
        var h = pairs[0], v = pairs[1]
        if h.axis == .v || v.axis == .h { swap(&h, &v) }
        guard h.axis != .v, v.axis != .h else { return nil }
        return CSSBackgroundPosition(x: fromEdge(h.fraction, h.offset), y: fromEdge(v.fraction, v.offset))
    }
}

nonisolated extension CSSValueParser {
    /// `conic-gradient()` / `repeating-conic-gradient()` as a background layer:
    /// the legacy fields carry the stop colours only (nothing but the spec
    /// painter can draw it).
    func conicGradientLayer(_ text: String) -> CSSLinearGradient? {
        guard let r = text.range(of: "conic-gradient(", options: .caseInsensitive) else { return nil }
        var start = r.lowerBound
        if let p = text.range(of: "repeating-", options: [.caseInsensitive, .backwards],
                              range: text.startIndex..<start), p.upperBound == start {
            start = p.lowerBound
        }
        var depth = 1
        var cursor = r.upperBound
        while cursor < text.endIndex {
            if text[cursor] == "(" { depth += 1 }
            if text[cursor] == ")" { depth -= 1; if depth == 0 { break } }
            cursor = text.index(after: cursor)
        }
        guard cursor < text.endIndex, let spec = parseGradientSpec(String(text[start...cursor])),
              spec.kind == .conic else { return nil }
        let colors = spec.stopColors.map { Color(.sRGB, red: $0.r, green: $0.g, blue: $0.b, opacity: $0.a) }
        let n = CGFloat(max(1, colors.count - 1))
        var g = CSSLinearGradient(colors: colors, locations: colors.indices.map { CGFloat($0) / n }, kind: .conic)
        g.spec = spec
        return g
    }
}
