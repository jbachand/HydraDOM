import Foundation
import CoreText
#if canImport(UIKit)
import UIKit
#endif

/// Font-relative length metrics (CSS Values 4 §6.1.1) for the style layer.
///
/// Style must not depend on Layout or Renderer: `Scripts/run_boot_harness.sh` compiles JS/Network/DOM/CSS/Style plus
/// the engine only. So this file uses nothing but Foundation/CoreText/UIKit. The one thing it cannot do on its own is
/// pick the *face* a family list resolves to — that is `WebFontRegistry.resolveFont` (Renderer), the same face paint
/// uses. The rendering layer installs it as `faceResolver` (`CoreTextMeasurer.init`, which `PageEngine` runs before any
/// style resolution); without one (the boot harness) the system font of the right weight stands in.
///
/// Measurements are per resolved face + size and cached, so a late-loading web
/// font gets its own entry.
nonisolated enum FontMetrics {

    #if canImport(UIKit)
    /// Resolves a CSS `font-family` list, numeric CSS weight, italic flag and
    /// size to the face that will be painted.
    typealias FaceResolver = @Sendable (_ familyList: String?, _ cssWeight: Int,
                                        _ italic: Bool, _ size: CGFloat) -> UIFont

    nonisolated(unsafe) private static var faceResolver: FaceResolver?
    #endif
    nonisolated(unsafe) private static var unitCache: [String: (ch: CGFloat, ex: CGFloat)] = [:]
    private static let lock = NSLock()

    #if canImport(UIKit)
    /// Installed once by the rendering layer.
    static func installFaceResolver(_ resolver: @escaping FaceResolver) {
        lock.lock()
        faceResolver = resolver
        lock.unlock()
    }

    /// The face for a family list / weight / style / size: the installed
    /// resolver's, else the system font (boot harness only).
    static func resolveFace(familyList: String?, cssWeight: Int, italic: Bool, size: CGFloat) -> UIFont {
        lock.lock()
        let resolver = faceResolver
        lock.unlock()
        if let resolver { return resolver(familyList, cssWeight, italic, size) }
        let weight: UIFont.Weight
        switch cssWeight {
        case ..<150: weight = .ultraLight
        case ..<250: weight = .thin
        case ..<350: weight = .light
        case ..<450: weight = .regular
        case ..<550: weight = .medium
        case ..<650: weight = .semibold
        case ..<750: weight = .bold
        case ..<850: weight = .heavy
        default: weight = .black
        }
        return UIFont.systemFont(ofSize: size, weight: weight)
    }

    /// `ch` and `ex` of the face a family list resolves to.
    static func relativeUnits(familyList: String?, cssWeight: Int, italic: Bool,
                              size: CGFloat) -> (ch: CGFloat, ex: CGFloat) {
        guard size > 0 else { return (ch: size * 0.5, ex: size * 0.5) }
        return relativeUnits(of: resolveFace(familyList: familyList, cssWeight: cssWeight,
                                             italic: italic, size: size))
    }

    /// `ch` and `ex` of a face at its point size: `ch` is the advance of the
    /// `0` glyph, `ex` the top of the `x` glyph's bounding box rather than the
    /// font's declared x-height, which is what WebKit measures (Courier 16 px:
    /// `x` top 7.21875, declared 7.30; WKWebView's `10ex` is 72.1875). A
    /// missing `x` glyph falls back to `CTFontGetXHeight`; either metric
    /// missing entirely falls back to the spec's 0.5em.
    static func relativeUnits(of font: UIFont) -> (ch: CGFloat, ex: CGFloat) {
        let size = font.pointSize
        let fallback = (ch: size * 0.5, ex: size * 0.5)
        guard size > 0 else { return fallback }
        let key = "\(font.fontName)|\(font.pointSize)|\(font.fontDescriptor.symbolicTraits.rawValue)"
        lock.lock()
        let cached = unitCache[key]
        lock.unlock()
        if let cached { return cached }

        let ctFont = font as CTFont
        var chars: [UniChar] = [0x30, 0x78]   // "0", "x"
        var glyphs = [CGGlyph](repeating: 0, count: 2)
        CTFontGetGlyphsForCharacters(ctFont, &chars, &glyphs, 2)
        var ch = fallback.ch
        var ex = fallback.ex
        if glyphs[0] != 0 {
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyphs, &advance, 1)
            if advance.width > 0 { ch = advance.width }
        }
        if glyphs[1] != 0 {
            var glyph = glyphs[1]
            var rect = CGRect.zero
            CTFontGetBoundingRectsForGlyphs(ctFont, .horizontal, &glyph, &rect, 1)
            if rect.maxY > 0 { ex = rect.maxY }
        } else if CTFontGetXHeight(ctFont) > 0 {
            ex = CTFontGetXHeight(ctFont)
        }
        let units = (ch: ch, ex: ex)
        lock.lock()
        unitCache[key] = units
        lock.unlock()
        return units
    }
    #else
    static func relativeUnits(familyList: String?, cssWeight: Int, italic: Bool,
                              size: CGFloat) -> (ch: CGFloat, ex: CGFloat) {
        (ch: size * 0.5, ex: size * 0.5)
    }
    #endif

    // MARK: - WebKit's vertical font metrics

    /// WebKit iOS `Font::platformInit` (FontCocoa): "We need to adjust Times,
    /// Helvetica, and Courier to closely match the vertical metrics of their
    /// Microsoft counterparts": for the *installed* Times and Helvetica families
    /// (not Courier on iOS, not a web font, not a colour-bitmap face) the ascent
    /// grows by `ceil((ascent + descent) × 0.15)`, and the line spacing by the
    /// same amount. Measured on iOS WKWebView: Helvetica 13/14/16/17/25/30 px
    /// content areas 16/18/20/21/30/36 (CoreText's ascent + descent alone gives
    /// 14/15/17/18/26/31); Arial, Courier, Times New Roman get nothing.
    static func webKitAscentAdjustment(_ font: CTFont) -> CGFloat {
        guard let family = CTFontCopyFamilyName(font) as String? else { return 0 }
        guard family.caseInsensitiveCompare("Helvetica") == .orderedSame
                || family.caseInsensitiveCompare("Times") == .orderedSame else { return 0 }
        // `kLineHeightAdjustment` is the *float* 0.15f promoted to double
        // (0.15000000596…): at 20 px (ascent + descent = 20) the product is
        // 3.0000001 and ceils to 4 — WKWebView's Helvetica 20 px box is 25.
        return ceil((CTFontGetAscent(font) + CTFontGetDescent(font)) * CGFloat(Float(0.15)))
    }

    /// WebKit's integral ascent / descent of a face — `ceil`ed, plus the
    /// Helvetica/Times adjustment — i.e. the content area of an inline box
    /// (CSS 2.2 §10.6.1).
    static func contentAscent(_ font: CTFont) -> CGFloat {
        verticalMetrics(font).ascent
    }

    static func contentDescent(_ font: CTFont) -> CGFloat {
        verticalMetrics(font).descent
    }

    /// `line-height: normal` (CSS 2.2 §10.8.1): WebKit's `lineSpacing` =
    /// `ceil(ascent) + adjustment + ceil(descent) + ceil(lineGap)`.
    static func normalLineSpacing(_ font: CTFont) -> CGFloat {
        verticalMetrics(font).lineSpacing
    }

    /// The three vertical metrics of one font object, computed once (perf fix:
    /// font cache — every line box and inline box asked again, each time
    /// copying the family name for the Helvetica/Times adjustment). Keyed by
    /// identity; the entry holds the font, so an identity cannot be reused
    /// while cached.
    private struct VerticalMetrics {
        let font: CTFont
        let ascent: CGFloat
        let descent: CGFloat
        let lineSpacing: CGFloat
    }

    nonisolated(unsafe) private static var verticalMetricsCache: [ObjectIdentifier: VerticalMetrics] = [:]

    private static func verticalMetrics(_ font: CTFont) -> VerticalMetrics {
        let id = ObjectIdentifier(font)
        lock.lock()
        if let hit = verticalMetricsCache[id], hit.font === font {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let ascent = ceil(CTFontGetAscent(font)) + webKitAscentAdjustment(font)
        let descent = ceil(CTFontGetDescent(font))
        let metrics = VerticalMetrics(font: font, ascent: ascent, descent: descent,
                                      lineSpacing: ascent + descent + ceil(CTFontGetLeading(font)))
        lock.lock()
        if verticalMetricsCache.count > 2_048 { verticalMetricsCache.removeAll(keepingCapacity: true) }
        verticalMetricsCache[id] = metrics
        lock.unlock()
        return metrics
    }

    // MARK: - Average character width

    nonisolated(unsafe) private static var avgCharWidthCache: [String: CGFloat] = [:]

    /// WebKit `Font::platformCharWidthInit` + `Font::initCharWidths`: the OS/2
    /// table's `xAvgCharWidth` scaled by size / unitsPerEm when the table is
    /// there and the value is positive; else the advance of the `0` glyph; else
    /// the x-height. (Menlo 16 px: 1233/2048 → 9.63; Georgia 901/2048 → 7.04
    /// against a 9.82 `0`; Courier has no OS/2 table → its `0`, 9.60.)
    static func averageCharWidth(_ font: CTFont) -> CGFloat {
        let size = CTFontGetSize(font)
        guard size > 0 else { return 0 }
        let key = "\(CTFontCopyPostScriptName(font) as String)|\(size)"
        lock.lock()
        let cached = avgCharWidthCache[key]
        lock.unlock()
        if let cached { return cached }

        var width: CGFloat = 0
        let upm = CGFloat(CTFontGetUnitsPerEm(font))
        if upm > 0, let table = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []) {
            let data = table as Data
            if data.count >= 4 {
                let raw = Int16(bitPattern: UInt16(data[data.startIndex + 2]) << 8 | UInt16(data[data.startIndex + 3]))
                width = CGFloat(raw) / upm * size
            }
        }
        if width <= 0 {
            var ch: UniChar = 0x30
            var glyph: CGGlyph = 0
            if CTFontGetGlyphsForCharacters(font, &ch, &glyph, 1), glyph != 0 {
                width = CGFloat(CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, nil, 1))
            }
        }
        if width <= 0 { width = max(0, CTFontGetXHeight(font)) }
        lock.lock()
        if avgCharWidthCache.count > 4_096 { avgCharWidthCache.removeAll(keepingCapacity: false) }
        avgCharWidthCache[key] = width
        lock.unlock()
        return width
    }

    /// The families whose OS/2 `xAvgCharWidth` WebKit distrusts
    /// (`FontCascade::hasValidAverageCharWidth`, compared with the first
    /// family *as written*).
    private static let familiesWithInvalidAverageCharWidth: Set<String> = [
        "American Typewriter", "Arial Hebrew", "Chalkboard", "Cochin", "Corsiva Hebrew", "Courier",
        "Euphemia UCAS", "Geneva", "Gill Sans", "Hei", "Helvetica", "Hoefler Text", "InaiMathi", "Kai",
        "Lucida Grande", "Marker Felt", "Monaco", "Mshtakan", "New Peninim MT", "Osaka", "Raanana",
        "STHeiti", "Symbol", "Times", "Apple Braille", "Apple LiGothic", "Apple LiSung", "Apple Symbols",
        "AppleGothic", "AppleMyungjo", "#GungSeo", "#HeadLineA", "#PCMyungjo", "#PilGi",
    ]

    /// The first entry of a `font-family` list, unquoted, identifiers joined
    /// by one space (Fonts 4 §2.1), as written. Generic keywords come back as
    /// themselves (`monospace`, `ResolvedStyle.latinMonospaceToken`), which is
    /// what WebKit's `firstFamily()` compares too: never a listed family.
    static func firstFamilyName(_ familyList: String?) -> String? {
        guard let list = familyList else { return nil }
        var name = ""
        var idents: [String] = []
        var current = ""
        var chars = list.makeIterator()
        var sawQuote = false
        while let c = chars.next() {
            if c == "\"" || c == "'" {
                sawQuote = true
                while let q = chars.next(), q != c { name.append(q) }
                continue
            }
            if c == "," { break }
            if c.isWhitespace {
                if !current.isEmpty { idents.append(current); current = "" }
            } else {
                current.append(c)
            }
        }
        if !current.isEmpty { idents.append(current) }
        if !sawQuote { name = idents.joined(separator: " ") }
        return name.isEmpty ? nil : name
    }

    /// WebKit `FontCascade::hasValidAverageCharWidth`: false when the first
    /// family is empty, when the primary font is the system UI font (its OS/2
    /// entry is not meaningful), or when the first family is in WebKit's list.
    static func hasValidAverageCharWidth(familyList: String?, primaryFont font: CTFont) -> Bool {
        guard let first = firstFamilyName(familyList) else { return false }
        let postScript = CTFontCopyPostScriptName(font) as String
        let family = CTFontCopyFamilyName(font) as String
        if postScript.hasPrefix(".") || family.hasPrefix(".") { return false }
        return !familiesWithInvalidAverageCharWidth.contains(first)
    }

    /// `RenderTextControl::getAverageCharWidth`'s fast path
    /// (`FontCascade::fastAverageCharWidthIfAvailable`): the **rounded**
    /// average character width when it is valid, nil otherwise — then the
    /// caller measures a `0` as a text run in the control's font (with its
    /// spacing), like WebKit. Text fields are `size` of these wide, textareas
    /// `cols` (HTML §15.5: "average character width").
    static func textControlAverageCharWidth(familyList: String?, primaryFont font: CTFont) -> CGFloat? {
        guard hasValidAverageCharWidth(familyList: familyList, primaryFont: font) else { return nil }
        return averageCharWidth(font).rounded()
    }

    /// True when `value` contains a `ch` or `ex` dimension (`10ch`, `.5EX`),
    /// i.e. when resolving it needs `relativeUnits`.
    static func usesFontRelativeUnits(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count >= 3 else { return false }
        func isDigitOrDot(_ b: UInt8) -> Bool { (b >= 0x30 && b <= 0x39) || b == 0x2E }
        func isIdent(_ b: UInt8) -> Bool {
            (b >= 0x30 && b <= 0x39) || (b | 0x20 >= 0x61 && b | 0x20 <= 0x7A) || b == 0x2D || b == 0x5F || b >= 0x80
        }
        var i = 1
        while i + 1 < bytes.count {
            let a = bytes[i] | 0x20, b = bytes[i + 1] | 0x20
            if ((a == 0x63 && b == 0x68) || (a == 0x65 && b == 0x78)),   // "ch" / "ex"
               isDigitOrDot(bytes[i - 1]),
               i + 2 >= bytes.count || !isIdent(bytes[i + 2]) {
                return true
            }
            i += 1
        }
        return false
    }
}
