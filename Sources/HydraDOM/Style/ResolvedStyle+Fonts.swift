import SwiftUI

/// Font rules the style resolver applies itself because they depend on the
/// *parent's* computed style (relative weights) or stand for a whole group of
/// longhands (system font keywords), which a context-free value parser cannot
/// know.
nonisolated extension ResolvedStyle {

    // MARK: - Fonts 4 §2.4 relative weights

    /// `bolder` / `lighter` computed from the **inherited** weight, per the
    /// Fonts 4 §2.4 table:
    ///
    /// | inherited      | bolder | lighter |
    /// |----------------|--------|---------|
    /// | w < 100        | 400    | w       |
    /// | 100 ≤ w < 350  | 400    | 100     |
    /// | 350 ≤ w < 550  | 700    | 100     |
    /// | 550 ≤ w < 750  | 900    | 400     |
    /// | 750 ≤ w < 900  | 900    | 700     |
    /// | 900 ≤ w        | w      | 700     |
    ///
    /// Returns nil for any other keyword.
    static func relativeFontWeight(_ keyword: String, inheritedWeight w: Int) -> Int? {
        switch keyword {
        case "bolder":
            if w < 350 { return 400 }
            if w < 550 { return 700 }
            if w < 900 { return 900 }
            return w
        case "lighter":
            if w < 100 { return w }
            if w < 550 { return 100 }
            if w < 750 { return 400 }
            return 700
        default:
            return nil
        }
    }

    /// The numeric CSS weight this model stores as a `Font.Weight`, using the
    /// same mapping the font registry resolves faces with (`.thin` = 100,
    /// `.ultraLight` = 200).
    static func cssFontWeightNumber(_ weight: Font.Weight?) -> Int {
        guard let weight else { return 400 }
        switch weight {
        case .thin: return 100
        case .ultraLight: return 200
        case .light: return 300
        case .regular: return 400
        case .medium: return 500
        case .semibold: return 600
        case .bold: return 700
        case .heavy: return 800
        case .black: return 900
        default: return 400
        }
    }

    /// The computed numeric `font-weight`: the exact value the cascade set (350, 450…) while it still belongs to
    /// `fontWeight`'s bucket, else the bucket's own number.
    var cssFontWeight: Int {
        if let n = fontWeightNumber, Self.fontWeight(fromCSSNumber: Int(n)) == (fontWeight ?? .regular) {
            return Int(n)
        }
        return Self.cssFontWeightNumber(fontWeight)
    }

    /// Computed `font-stretch` percentage (Fonts 4 §2.5), 100 = `normal`.
    var cssFontStretch: CGFloat { fontStretch ?? 100 }

    /// Fonts 4 §7.1 `font-synthesis`: may the UA embolden / slant a face?
    var synthesizesWeight: Bool { (fontSynthesis ?? 7) & 1 != 0 }
    var synthesizesStyle: Bool { (fontSynthesis ?? 7) & 2 != 0 }

    /// Fonts 4 §2.5 `font-stretch` keyword → percentage.
    static let fontStretchKeywords: [String: CGFloat] = [
        "ultra-condensed": 50, "extra-condensed": 62.5, "condensed": 75, "semi-condensed": 87.5,
        "normal": 100, "semi-expanded": 112.5, "expanded": 125, "extra-expanded": 150,
        "ultra-expanded": 200,
    ]

    /// `font-stretch: <keyword> | <percentage [0,∞]>` → percentage, nil when invalid.
    static func parseFontStretch(_ value: String) -> CGFloat? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let k = fontStretchKeywords[v] { return k }
        if v.hasSuffix("%"), let n = Double(v.dropLast()), n >= 0 { return CGFloat(n) }
        return nil
    }

    /// `font-synthesis: none | [weight || style || small-caps]` → bits, nil when invalid.
    static func parseFontSynthesis(_ value: String) -> UInt8? {
        let tokens = value.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        if tokens == ["none"] { return 0 }
        var bits: UInt8 = 0
        for t in tokens {
            switch t {
            case "weight": bits |= 1
            case "style": bits |= 2
            case "small-caps": bits |= 4
            default: return nil
            }
        }
        return tokens.isEmpty ? nil : bits
    }

    /// Fonts 4 §2.5 absolute-size keyword index (1 = `xx-small` … 8 = `xxx-large`).
    static func fontSizeKeywordIndex(_ value: String) -> Int8? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "xx-small": return 1
        case "x-small": return 2
        case "small": return 3
        case "medium": return 4
        case "large": return 5
        case "x-large": return 6
        case "xx-large": return 7
        case "xxx-large", "-webkit-xxx-large": return 8
        default: return nil
        }
    }

    /// The inverse of `cssFontWeightNumber` for the nine named weights (a
    /// relative weight always lands on one of them, or on the inherited value).
    static func fontWeight(fromCSSNumber n: Int) -> Font.Weight {
        switch n {
        case ..<150: return .thin
        case ..<250: return .ultraLight
        case ..<350: return .light
        case ..<450: return .regular
        case ..<550: return .medium
        case ..<650: return .semibold
        case ..<750: return .bold
        case ..<850: return .heavy
        default: return .black
        }
    }

    /// The `bolder`/`lighter` token among the pre-size components of a `font`
    /// shorthand value, if any (`font: bolder 12px serif`). Family names come
    /// after the size and are never read.
    static func relativeWeightKeyword(inFontShorthand value: String) -> String? {
        let preSize: Set<String> = [
            "normal", "italic", "oblique", "small-caps", "bold", "bolder", "lighter",
            "ultra-condensed", "extra-condensed", "condensed", "semi-condensed",
            "semi-expanded", "expanded", "extra-expanded", "ultra-expanded",
        ]
        for token in value.lowercased().split(whereSeparator: \.isWhitespace) {
            let t = String(token)
            if t == "bolder" || t == "lighter" { return t }
            if preSize.contains(t) || Int(t) != nil { continue }
            return nil
        }
        return nil
    }

    // MARK: - Fonts 4 §2.8 system font keywords

    /// `font: caption | icon | menu | message-box | small-caption | status-bar`
    /// sets every font longhand at once to the platform's font for that UI
    /// element (Fonts 4 §2.8, §3.9). The family and size are what iOS
    /// WKWebView's `getComputedStyle` reports for each keyword, measured on the
    /// simulator; style, weight and line-height all go back to `normal`.
    /// Returns the equivalent ordinary shorthand, or nil for any other value.
    static func systemFontShorthand(_ value: String) -> String? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "caption", "icon", "message-box": return "13px system-ui"
        case "small-caption": return "12px system-ui"
        case "menu": return "14px -apple-menu"
        case "status-bar": return "17px -apple-status-bar"
        default: return appleSystemTextStyle(value)
        }
    }

    /// WebKit's `font: -apple-system-<text style>` keywords (the iOS Dynamic Type styles, at the default "Large"
    /// content size). Family, size and weight are what iOS WKWebView's `getComputedStyle` reports, measured on the
    /// simulator; like the CSS system fonts they reset style and line-height to `normal`. WebKit's headline weight is
    /// 590 and title4's 860; this model stores named weights, so they are 600 and 900 here. Unknown names (e.g.
    /// `-apple-system-callout`) are invalid in WebKit too.
    static let appleSystemTextStyles: [String: (family: String, size: Int, weight: Int)] = [
        "-apple-system-body": ("UICTFontTextStyleBody", 17, 400),
        "-apple-system-headline": ("UICTFontTextStyleHeadline", 17, 600),
        "-apple-system-subheadline": ("UICTFontTextStyleSubhead", 15, 400),
        "-apple-system-footnote": ("UICTFontTextStyleFootnote", 13, 400),
        "-apple-system-caption1": ("UICTFontTextStyleCaption1", 12, 400),
        "-apple-system-caption2": ("UICTFontTextStyleCaption2", 11, 400),
        "-apple-system-short-body": ("UICTFontTextStyleShortBody", 17, 400),
        "-apple-system-short-headline": ("UICTFontTextStyleShortHeadline", 17, 600),
        "-apple-system-short-subheadline": ("UICTFontTextStyleShortSubhead", 15, 400),
        "-apple-system-short-footnote": ("UICTFontTextStyleShortFootnote", 13, 400),
        "-apple-system-short-caption1": ("UICTFontTextStyleShortCaption1", 12, 400),
        "-apple-system-tall-body": ("UICTFontTextStyleTallBody", 17, 400),
        "-apple-system-title0": ("UICTFontTextStyleTitle0", 34, 400),
        "-apple-system-title1": ("UICTFontTextStyleTitle1", 28, 400),
        "-apple-system-title2": ("UICTFontTextStyleTitle2", 22, 400),
        "-apple-system-title3": ("UICTFontTextStyleTitle3", 20, 400),
        "-apple-system-title4": ("UICTFontTextStyleTitle4", 38, 900),
    ]

    static func appleSystemTextStyle(_ value: String) -> String? {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let s = appleSystemTextStyles[key] else { return nil }
        return "\(s.weight) \(s.size)px \(s.family)"
    }
}
