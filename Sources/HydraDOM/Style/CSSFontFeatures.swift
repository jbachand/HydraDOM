import Foundation
import CoreGraphics
import CoreText
import Synchronization
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Font features
//
// CSS Fonts 4 §2.6 `font-size-adjust`, §6.4 `font-kerning`, §6.5 `font-variant-
// ligatures`, §6.6 `font-variant-caps`, §6.7 `font-variant-numeric`, §6.11 the
// `font-variant` shorthand, §7.2 `font-feature-settings`, and `text-rendering`
// (SVG 1.1 / WebKit: `optimizeSpeed` turns kerning and optional ligatures off).
//
// All of them are inherited. They are parsed here, carried by `ResolvedStyle`
// (`fontKerning` … `fontSizeAdjust`), inherited by `StyleResolver.inherit`
// (`inheritFontFeatures`), and turned into CoreText attributes by
// `CoreTextMeasurer.applyFontFeatures` (Layout/CoreTextFontFeatures.swift), which
// both layout and paint build their runs from.

/// `font-kerning` (Fonts 4 §6.4).
nonisolated public enum CSSFontKerning: Sendable, Hashable { case auto, normal, none }

/// `text-rendering`.
nonisolated public enum CSSTextRendering: Sendable, Hashable { case auto, optimizeSpeed, optimizeLegibility, geometricPrecision }

/// `font-variant-caps` (Fonts 4 §6.6).
nonisolated public enum CSSFontVariantCaps: Sendable, Hashable {
    case normal, smallCaps, allSmallCaps, petiteCaps, allPetiteCaps, unicase, titlingCaps
}

/// `font-variant-ligatures` (Fonts 4 §6.5). A nil member is the font's default.
nonisolated public struct CSSFontVariantLigatures: Sendable, Hashable {
    public var none = false
    public var common: Bool?
    public var discretionary: Bool?
    public var historical: Bool?
    public var contextual: Bool?
    public init() {}
}

/// One `font-feature-settings` entry (Fonts 4 §7.2): an OpenType tag and value.
nonisolated public struct CSSFontFeatureSetting: Sendable, Hashable {
    public var tag: String
    public var value: Int
    public init(tag: String, value: Int) { self.tag = tag; self.value = value }
}

/// `font-size-adjust` (Fonts 4 §2.6): `none`, or a font metric and the aspect
/// value it must have (`from-font`: the primary font's own, i.e. no change).
nonisolated public struct CSSFontSizeAdjust: Sendable, Hashable {
    public enum Metric: Sendable, Hashable { case exHeight, capHeight, chWidth, icWidth, icHeight }
    public var metric: Metric = .exHeight
    /// nil = `none` / `from-font`: the used size is the computed size.
    public var value: CGFloat?
    public init(metric: Metric = .exHeight, value: CGFloat?) { self.metric = metric; self.value = value }
}

nonisolated extension CSSValueParser {

    /// The properties `applyFontFeatureProperty` owns.
    static let fontFeatureProperties: Set<String> = [
        "font-kerning", "-webkit-font-kerning", "text-rendering",
        "font-variant-caps", "font-variant-ligatures", "-webkit-font-variant-ligatures",
        "font-variant-numeric", "font-feature-settings", "-webkit-font-feature-settings",
        "font-size-adjust", "font-variant",
    ]

    /// Applies one of `fontFeatureProperties`; false (writing nothing) when the
    /// value does not match the grammar.
    static func applyFontFeatureProperty(_ property: String, _ rawValue: String,
                                         to style: inout ResolvedStyle) -> Bool {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch property {
        case "font-kerning", "-webkit-font-kerning":
            switch value {
            case "auto": style.fontKerning = .auto
            case "normal": style.fontKerning = .normal
            case "none": style.fontKerning = CSSFontKerning.none
            default: return false
            }
        case "text-rendering":
            switch value {
            case "auto": style.textRendering = .auto
            case "optimizespeed": style.textRendering = .optimizeSpeed
            case "optimizelegibility": style.textRendering = .optimizeLegibility
            case "geometricprecision": style.textRendering = .geometricPrecision
            default: return false
            }
        case "font-variant-caps":
            guard let caps = parseFontVariantCaps(value) else { return false }
            style.fontVariantCaps = caps
        case "font-variant-ligatures", "-webkit-font-variant-ligatures":
            guard let lig = parseFontVariantLigatures(value) else { return false }
            style.fontVariantLigatures = lig
        case "font-variant-numeric":
            guard let tags = parseFontVariantNumeric(value) else { return false }
            style.fontVariantNumeric = tags
        case "font-feature-settings", "-webkit-font-feature-settings":
            // Tags are case-sensitive: parse the original text.
            guard let list = parseFontFeatureSettings(rawValue) else { return false }
            style.fontFeatureSettings = list
        case "font-size-adjust":
            guard let adjust = parseFontSizeAdjust(value) else { return false }
            style.fontSizeAdjust = adjust
        case "font-variant":
            return applyFontVariantShorthand(value, to: &style)
        default:
            return false
        }
        return true
    }

    static func parseFontVariantCaps(_ v: String) -> CSSFontVariantCaps? {
        switch v {
        case "normal": return .normal
        case "small-caps": return .smallCaps
        case "all-small-caps": return .allSmallCaps
        case "petite-caps": return .petiteCaps
        case "all-petite-caps": return .allPetiteCaps
        case "unicase": return .unicase
        case "titling-caps": return .titlingCaps
        default: return nil
        }
    }

    /// `normal | none | [ <common-lig-values> || <discretionary-lig-values> ||
    /// <historical-lig-values> || <contextual-alt-values> ]`
    static func parseFontVariantLigatures(_ v: String) -> CSSFontVariantLigatures? {
        var out = CSSFontVariantLigatures()
        if v == "normal" { return out }
        if v == "none" { out.none = true; return out }
        for word in v.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }) {
            switch word {
            case "common-ligatures", "no-common-ligatures":
                guard out.common == nil else { return nil }
                out.common = word == "common-ligatures"
            case "discretionary-ligatures", "no-discretionary-ligatures":
                guard out.discretionary == nil else { return nil }
                out.discretionary = word == "discretionary-ligatures"
            case "historical-ligatures", "no-historical-ligatures":
                guard out.historical == nil else { return nil }
                out.historical = word == "historical-ligatures"
            case "contextual", "no-contextual":
                guard out.contextual == nil else { return nil }
                out.contextual = word == "contextual"
            default:
                return nil
            }
        }
        return out
    }

    /// `normal | [ <numeric-figure-values> || <numeric-spacing-values> ||
    /// <numeric-fraction-values> || ordinal || slashed-zero ]` as the OpenType
    /// tags it turns on (empty for `normal`).
    static func parseFontVariantNumeric(_ v: String) -> [String]? {
        if v == "normal" { return [] }
        var figure: String?, spacing: String?, fraction: String?
        var ordinal = false, zero = false
        for word in v.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }) {
            switch word {
            case "lining-nums", "oldstyle-nums":
                guard figure == nil else { return nil }
                figure = word == "lining-nums" ? "lnum" : "onum"
            case "proportional-nums", "tabular-nums":
                guard spacing == nil else { return nil }
                spacing = word == "proportional-nums" ? "pnum" : "tnum"
            case "diagonal-fractions", "stacked-fractions":
                guard fraction == nil else { return nil }
                fraction = word == "diagonal-fractions" ? "frac" : "afrc"
            case "ordinal":
                guard !ordinal else { return nil }
                ordinal = true
            case "slashed-zero":
                guard !zero else { return nil }
                zero = true
            default:
                return nil
            }
        }
        var tags: [String] = []
        if let figure { tags.append(figure) }
        if let spacing { tags.append(spacing) }
        if let fraction { tags.append(fraction) }
        if ordinal { tags.append("ordn") }
        if zero { tags.append("zero") }
        return tags
    }

    /// `normal | <feature-tag-value>#`, `<feature-tag-value> = <opentype-tag>
    /// [ <integer [0,∞]> | on | off ]?` (Fonts 4 §7.2); `[]` for `normal`.
    static func parseFontFeatureSettings(_ raw: String) -> [CSSFontFeatureSetting]? {
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.lowercased() == "normal" { return [] }
        var out: [CSSFontFeatureSetting] = []
        for item in splitTopLevelCommaList(v) {
            let s = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let q = s.first, q == "\"" || q == "'" else { return nil }
            let body = s.dropFirst()
            guard let close = body.firstIndex(of: q) else { return nil }
            let tag = String(body[body.startIndex..<close])
            // Exactly four printable ASCII characters (U+20–7E).
            guard tag.unicodeScalars.count == 4,
                  tag.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) else { return nil }
            let rest = body[body.index(after: close)...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value: Int
            switch rest {
            case "", "on": value = 1
            case "off": value = 0
            default:
                guard let n = Int(rest), n >= 0 else { return nil }
                value = n
            }
            out.append(CSSFontFeatureSetting(tag: tag, value: value))
        }
        return out.isEmpty ? nil : out
    }

    /// `none | [ ex-height | cap-height | ch-width | ic-width | ic-height ]?
    /// [ from-font | <number [0,∞]> ]` (Fonts 4 §2.6).
    static func parseFontSizeAdjust(_ v: String) -> CSSFontSizeAdjust? {
        if v == "none" { return CSSFontSizeAdjust(value: nil) }
        let words = v.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
        guard words.count == 1 || words.count == 2 else { return nil }
        var metric = CSSFontSizeAdjust.Metric.exHeight
        if words.count == 2 {
            switch words[0] {
            case "ex-height": metric = .exHeight
            case "cap-height": metric = .capHeight
            case "ch-width": metric = .chWidth
            case "ic-width": metric = .icWidth
            case "ic-height": metric = .icHeight
            default: return nil
            }
        }
        let last = words[words.count - 1]
        if last == "from-font" { return CSSFontSizeAdjust(metric: metric, value: nil) }
        guard let n = Double(last), n >= 0, n.isFinite else { return nil }
        return CSSFontSizeAdjust(metric: metric, value: CGFloat(n))
    }

    /// The `font-variant` shorthand (Fonts 4 §6.11): `normal`, `none` (ligatures
    /// `none`, the rest `normal`) or any combination of the ligature, caps and
    /// numeric longhands' keywords (the East Asian / position / emoji ones are
    /// accepted and ignored). Resets every longhand it does not mention.
    static func applyFontVariantShorthand(_ v: String, to style: inout ResolvedStyle) -> Bool {
        var ligatures = CSSFontVariantLigatures()
        var caps = CSSFontVariantCaps.normal
        var numericWords: [String] = []
        var ligatureWords: [String] = []
        if v == "none" {
            ligatures.none = true
        } else if v != "normal" {
            let ignored: Set<String> = [
                "jis78", "jis83", "jis90", "jis04", "simplified", "traditional", "full-width",
                "proportional-width", "ruby", "sub", "super", "text", "emoji", "unicode",
            ]
            var sawCaps = false
            for word in v.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init) {
                if let c = parseFontVariantCaps(word), word != "normal" {
                    guard !sawCaps else { return false }
                    sawCaps = true
                    caps = c
                } else if parseFontVariantLigatures(word) != nil, word != "normal", word != "none" {
                    ligatureWords.append(word)
                } else if let n = parseFontVariantNumeric(word), !n.isEmpty {
                    numericWords.append(word)
                } else if !ignored.contains(word) {
                    return false
                }
            }
            if !ligatureWords.isEmpty {
                guard let l = parseFontVariantLigatures(ligatureWords.joined(separator: " ")) else { return false }
                ligatures = l
            }
        }
        let numeric = numericWords.isEmpty ? [] : parseFontVariantNumeric(numericWords.joined(separator: " "))
        guard let numeric else { return false }
        style.fontVariantLigatures = ligatures
        style.fontVariantCaps = caps
        style.fontVariantNumeric = numeric
        return true
    }
}

nonisolated extension StyleResolver {

    /// The inherited properties of this file, for `isInheritedProperty`.
    static let fontFeatureInheritedProperties: Set<String> = CSSValueParser.fontFeatureProperties

    /// Inheritance (every one of them is inherited): a property the element's
    /// own cascade did not set takes the parent's computed value.
    static func inheritFontFeatures(from parent: ResolvedStyle, to child: inout ResolvedStyle) {
        if child.fontKerning == nil { child.fontKerning = parent.fontKerning }
        if child.textRendering == nil { child.textRendering = parent.textRendering }
        if child.fontVariantCaps == nil { child.fontVariantCaps = parent.fontVariantCaps }
        if child.fontVariantLigatures == nil { child.fontVariantLigatures = parent.fontVariantLigatures }
        if child.fontVariantNumeric == nil { child.fontVariantNumeric = parent.fontVariantNumeric }
        if child.fontFeatureSettings == nil { child.fontFeatureSettings = parent.fontFeatureSettings }
        if child.fontSizeAdjust == nil { child.fontSizeAdjust = parent.fontSizeAdjust }
    }

    /// `inherit` / `initial` / `unset` for the properties of this file; false
    /// for any other property.
    static func copyFontFeatureProperty(_ property: String, from source: ResolvedStyle,
                                        to target: inout ResolvedStyle) -> Bool {
        switch property {
        case "font-kerning", "-webkit-font-kerning": target.fontKerning = source.fontKerning ?? .auto
        case "text-rendering": target.textRendering = source.textRendering ?? .auto
        case "font-variant-caps": target.fontVariantCaps = source.fontVariantCaps ?? .normal
        case "font-variant-ligatures", "-webkit-font-variant-ligatures":
            target.fontVariantLigatures = source.fontVariantLigatures ?? CSSFontVariantLigatures()
        case "font-variant-numeric": target.fontVariantNumeric = source.fontVariantNumeric ?? []
        case "font-feature-settings", "-webkit-font-feature-settings":
            target.fontFeatureSettings = source.fontFeatureSettings ?? []
        case "font-size-adjust": target.fontSizeAdjust = source.fontSizeAdjust ?? CSSFontSizeAdjust(value: nil)
        case "font-variant":
            target.fontVariantCaps = source.fontVariantCaps ?? .normal
            target.fontVariantLigatures = source.fontVariantLigatures ?? CSSFontVariantLigatures()
            target.fontVariantNumeric = source.fontVariantNumeric ?? []
        default:
            return false
        }
        return true
    }

    /// Part of `inheritedValuesMatch`.
    static func fontFeaturesMatch(_ a: ResolvedStyle, _ b: ResolvedStyle) -> Bool {
        a.fontKerning == b.fontKerning && a.textRendering == b.textRendering
            && a.fontVariantCaps == b.fontVariantCaps && a.fontVariantLigatures == b.fontVariantLigatures
            && a.fontVariantNumeric == b.fontVariantNumeric && a.fontFeatureSettings == b.fontFeatureSettings
            && a.fontSizeAdjust == b.fontSizeAdjust
    }
}

// MARK: - `cap`, `lh`, `rlh`

nonisolated extension StyleResolver {

    #if canImport(UIKit)
    /// The used `line-height: normal` of a face (WebKit's `lineSpacing`),
    /// installed by the layout layer (`CoreTextMeasurer.normalLineHeight`) so
    /// the `lh` unit agrees with the line boxes. Style cannot see Layout.
    nonisolated(unsafe) static var normalLineHeightOfFace: ((UIFont) -> CGFloat)?
    #endif

    /// The root element's computed line-height in px, for `rlh`; set when the
    /// root is resolved (before its descendants). Atomic (perf fix, style off
    /// the main thread): a background refresh cascade and a forced flush's
    /// cascade on the main thread can run at the same time.
    static var rootLineHeightForRlh: CGFloat {
        get { CGFloat(Double(bitPattern: rootLineHeightForRlhBits.load(ordering: .relaxed))) }
        set { rootLineHeightForRlhBits.store(Double(newValue).bitPattern, ordering: .relaxed) }
    }
    private static let rootLineHeightForRlhBits = Atomic<UInt64>(0)

    /// True when `value` has a `cap`, `lh` or `rlh` dimension (`2lh`, `.5CAP`).
    static func usesCapOrLineHeightUnit(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count >= 3 else { return false }
        func isDigitOrDot(_ b: UInt8) -> Bool { (b >= 0x30 && b <= 0x39) || b == 0x2E }
        func isIdent(_ b: UInt8) -> Bool {
            (b >= 0x30 && b <= 0x39) || (b | 0x20 >= 0x61 && b | 0x20 <= 0x7A) || b == 0x2D || b == 0x5F || b >= 0x80
        }
        func lower(_ i: Int) -> UInt8 { bytes[i] | 0x20 }
        var i = 1
        while i < bytes.count {
            guard isDigitOrDot(bytes[i - 1]) else { i += 1; continue }
            var len = 0
            if i + 2 < bytes.count, lower(i) == 0x63, lower(i + 1) == 0x61, lower(i + 2) == 0x70 { len = 3 }       // cap
            else if i + 2 < bytes.count, lower(i) == 0x72, lower(i + 1) == 0x6C, lower(i + 2) == 0x68 { len = 3 }  // rlh
            else if i + 1 < bytes.count, lower(i) == 0x6C, lower(i + 1) == 0x68 { len = 2 }                        // lh
            if len > 0, i + len >= bytes.count || !isIdent(bytes[i + len]) { return true }
            i += 1
        }
        return false
    }

    /// Values 4 §6.1.1 `cap`: the cap height of the face this family list /
    /// weight / style resolves to (`CTFontGetCapHeight`; Helvetica 16 px
    /// 11.48, LBox 11.2 — not 0.72em). nil without a face.
    static func capHeightOfFace(familyList: String?, cssWeight: Int, italic: Bool, size: CGFloat) -> CGFloat? {
        #if canImport(UIKit)
        guard size > 0 else { return nil }
        let face = FontMetrics.resolveFace(familyList: familyList, cssWeight: cssWeight, italic: italic, size: size)
        let cap = CTFontGetCapHeight(face as CTFont)
        return cap > 0 ? cap : nil
        #else
        return nil
        #endif
    }

    /// Values 4 §6.1.1 `lh` when the element's line-height is `normal`: the
    /// used normal line height of its first available font. `needed` false
    /// (no declaration uses `lh`) skips the measurement.
    static func normalLineHeightUnit(of style: ResolvedStyle, fallback: ResolvedStyle,
                                     size: CGFloat, needed: Bool) -> CGFloat {
        let estimate = size * CSSValueParser.normalLineHeightFactor
        #if canImport(UIKit)
        guard needed, size > 0, let hook = normalLineHeightOfFace else { return estimate }
        let fontStyle = style.fontStyle ?? fallback.fontStyle
        let face = FontMetrics.resolveFace(
            familyList: style.fontFamily ?? fallback.fontFamily,
            cssWeight: ResolvedStyle.cssFontWeightNumber(style.fontWeight ?? fallback.fontWeight),
            italic: fontStyle == "italic" || fontStyle == "oblique",
            size: size)
        let lh = hook(face)
        return lh > 0 ? lh : estimate
        #else
        return estimate
        #endif
    }
}
