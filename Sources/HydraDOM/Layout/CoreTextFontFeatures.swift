import Foundation
import CoreText
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Font features on CoreText attributes
//
// CSS Fonts 4 §6-§7 (`font-kerning`, `font-variant-*`, `font-feature-settings`),
// `text-rendering`, Text 3 §8.2 (letter-spacing turns optional ligatures off)
// and §2.6 `font-size-adjust`, applied where every run's attributes are built
// (`CoreTextMeasurer.layoutAttributes`) — the IFC, the intrinsic-width
// measurers and the inline text painter all take their runs from there, so
// layout and paint shape the same glyphs.
//
// Probed on CoreText (iOS 26 / macOS 26):
//   * an explicit `.kern` of 0 turns pair kerning off; a non-zero `.kern` keeps
//     it and adds the amount after every glyph — so `letter-spacing: 0` must not
//     set `.kern` (it did: `letter-spacing: 0` lost Helvetica's kerning, 94.2 vs
//     87.8), and kerning-off with letter-spacing uses `.kern` 0 + tracking;
//   * the OpenType tag `kern` 0 in the feature settings does nothing (nor does
//     it in WebKit: h)
//   * `liga`/`clig`/`tnum`/`pnum`/`smcp` settings work on OpenType and on
//     Apple's AAT system fonts alike (Helvetica Neue `pnum`: 35.6 → 23.0).

extension CoreTextMeasurer {

    /// Marks a run whose small capitals are synthesized (Fonts 4 §6.6/§7.1:
    /// the font has no `smcp`); `resolveWordSpacing` rewrites it.
    static let smallCapsSynthesisAttribute = NSAttributedString.Key("HydraSmallCapsSynthesis")

    /// WebKit's `smallCapsFontSizeMultiplier`.
    static let smallCapsSizeMultiplier: CGFloat = 0.7

    #if canImport(UIKit)
    final class SmallCapsSynthesis: NSObject {
        let font: UIFont
        let allCaps: Bool
        init(font: UIFont, allCaps: Bool) {
            self.font = font
            self.allCaps = allCaps
        }
    }
    #endif

    /// The inherited properties `applyFontFeatures` reads, gathered field by
    /// field (no `ResolvedStyle` copy on the layout thread's stack).
    struct FontFeatureInputs {
        var letterSpacing: CGFloat = 0
        var kerning: CSSFontKerning?
        var rendering: CSSTextRendering?
        var ligatures: CSSFontVariantLigatures?
        var caps: CSSFontVariantCaps?
        var numeric: [String]?
        var settings: [CSSFontFeatureSetting]?
        var synthesizeSmallCaps = true

        init(boxed: BoxedStyle?) {
            guard let boxed else { return }
            letterSpacing = boxed.style.letterSpacing ?? 0
            kerning = boxed.style.fontKerning
            rendering = boxed.style.textRendering
            ligatures = boxed.style.fontVariantLigatures
            caps = boxed.style.fontVariantCaps
            numeric = boxed.style.fontVariantNumeric
            settings = boxed.style.fontFeatureSettings
            synthesizeSmallCaps = (boxed.style.fontSynthesis ?? 7) & 4 != 0
        }

        init(style: ResolvedStyle) {
            letterSpacing = style.letterSpacing ?? 0
            kerning = style.fontKerning
            rendering = style.textRendering
            ligatures = style.fontVariantLigatures
            caps = style.fontVariantCaps
            numeric = style.fontVariantNumeric
            settings = style.fontFeatureSettings
            synthesizeSmallCaps = (style.fontSynthesis ?? 7) & 4 != 0
        }
    }

    #if canImport(UIKit)
    /// Letter-spacing, kerning, ligatures, caps, numerics and
    /// `font-feature-settings` on `attrs`, whose `.font` is `font`.
    ///
    /// WebKit's `FontCascade::computeTypesettingFeatures`: kerning and
    /// ligatures start on; `text-rendering: optimizeSpeed` turns both off,
    /// `font-kerning: none|normal` and `font-variant-ligatures` override; a
    /// non-zero `letter-spacing` turns the optional ligatures off (Text 3 §8.2).
    static func applyFontFeatures(_ attrs: inout [NSAttributedString.Key: Any], font: UIFont,
                                  inputs: FontFeatureInputs) {
        let spacing = inputs.letterSpacing
        let speed = inputs.rendering == .optimizeSpeed
        let kerningOff = inputs.kerning == CSSFontKerning.none || (speed && inputs.kerning != .normal)
        if kerningOff {
            attrs[.kern] = CGFloat(0)
            if spacing != 0 { attrs[NSAttributedString.Key(kCTTrackingAttributeName as String)] = spacing }
        } else if spacing != 0 {
            attrs[.kern] = spacing
        }
        let lig = inputs.ligatures
        var settings: [(String, Int)] = []
        let commonOff = lig?.none == true || lig?.common == false
            || (lig?.common != true && (speed || spacing != 0))
        if commonOff {
            // Perf fix (font cache): the `liga`/`clig` 0 settings below ride on the cached `featuredFont`; the
            // `.ligature` attribute made CoreText copy the font for *every* line it typeset
            // (`TAttributes::CopyOfFontWithLigatureSetting`), and each copy of a variable face re-opened the font file
            // (`__getattrlist`: 640 ms of layout on a product site, whose text is all letter-spaced). Same glyphs
            // either way (SF, SF wght 500, Helvetica, Times, Hoefler, Zapfino, Georgia, Didot, Baskerville, Palatino,
            // Avenir Next; ±letter-spacing).
            if legacyLigatureAttribute { attrs[.ligature] = 0 }
            settings.append(("liga", 0))
            settings.append(("clig", 0))
        }
        if let lig {
            if lig.none {
                settings.append(("dlig", 0)); settings.append(("hlig", 0)); settings.append(("calt", 0))
            }
            if let d = lig.discretionary { settings.append(("dlig", d ? 1 : 0)) }
            if let h = lig.historical { settings.append(("hlig", h ? 1 : 0)) }
            if let c = lig.contextual { settings.append(("calt", c ? 1 : 0)) }
            if lig.common == true { settings.append(("liga", 1)); settings.append(("clig", 1)) }
        }
        for tag in inputs.numeric ?? [] { settings.append((tag, 1)) }
        // §6.6: a font's own small capitals when it has them, else (§7.1)
        // capitals at 0.7× unless `font-synthesis` forbids it.
        var synthesize: Bool?   // nil: no synthesis; else all-caps flag
        switch inputs.caps ?? .normal {
        case .normal:
            break
        case .smallCaps:
            if fontSupports(font, "smcp") { settings.append(("smcp", 1)) }
            else if inputs.synthesizeSmallCaps { synthesize = false }
        case .allSmallCaps:
            if fontSupports(font, "smcp"), fontSupports(font, "c2sc") {
                settings.append(("smcp", 1)); settings.append(("c2sc", 1))
            } else if inputs.synthesizeSmallCaps { synthesize = true }
        case .petiteCaps:
            if fontSupports(font, "pcap") { settings.append(("pcap", 1)) }
            else if fontSupports(font, "smcp") { settings.append(("smcp", 1)) }
            else if inputs.synthesizeSmallCaps { synthesize = false }
        case .allPetiteCaps:
            if fontSupports(font, "pcap"), fontSupports(font, "c2pc") {
                settings.append(("pcap", 1)); settings.append(("c2pc", 1))
            } else if fontSupports(font, "smcp"), fontSupports(font, "c2sc") {
                settings.append(("smcp", 1)); settings.append(("c2sc", 1))
            } else if inputs.synthesizeSmallCaps { synthesize = true }
        case .unicase:
            settings.append(("unic", 1))
        case .titlingCaps:
            settings.append(("titl", 1))
        }
        // §7.2: `font-feature-settings` last, so it wins.
        for s in inputs.settings ?? [] { settings.append((s.tag, s.value)) }
        var used = font
        if !settings.isEmpty {
            used = featuredFont(font, settings)
            attrs[.font] = used
        }
        if let allCaps = synthesize {
            let small = CTFontCreateCopyWithAttributes(used as CTFont, font.pointSize * smallCapsSizeMultiplier,
                                                       nil, nil) as UIFont
            attrs[smallCapsSynthesisAttribute] = SmallCapsSynthesis(font: small, allCaps: allCaps)
        }
    }

    /// Fonts 4 §2.6: `font` at the used size `font-size-adjust` gives it —
    /// computed size × value / the font's own aspect value for the metric
    /// (x-height is the `x` glyph's top, as for `ex`). `none`/`from-font`
    /// keep the computed size.
    static func sizeAdjusted(_ font: UIFont, adjust: CSSFontSizeAdjust?) -> UIFont {
        guard let adjust, let value = adjust.value else { return font }
        let size = font.pointSize
        guard size > 0 else { return font }
        let metric: CGFloat
        switch adjust.metric {
        case .exHeight: metric = FontMetrics.relativeUnits(of: font).ex
        case .chWidth: metric = FontMetrics.relativeUnits(of: font).ch
        case .capHeight: metric = CTFontGetCapHeight(font as CTFont)
        case .icWidth, .icHeight:
            var ch: UniChar = 0x6C34
            var glyph: CGGlyph = 0
            var advance = CGSize.zero
            if CTFontGetGlyphsForCharacters(font as CTFont, &ch, &glyph, 1) {
                CTFontGetAdvancesForGlyphs(font as CTFont, .horizontal, &glyph, &advance, 1)
            }
            metric = advance.width > 0 ? advance.width : size
        }
        guard metric > 0 else { return font }
        let used = size * value / (metric / size)
        guard used.isFinite, used > 0, abs(used - size) > 0.0001 else { return font }
        return CTFontCreateCopyWithAttributes(font as CTFont, used, nil, nil) as UIFont
    }

    /// `HYDRADOM_FONT_LIGATURE_ATTR=1`: the old `.ligature` 0 attribute (A/B).
    static let legacyLigatureAttribute = ProcessInfo.processInfo.environment["HYDRADOM_FONT_LIGATURE_ATTR"] == "1"

    // MARK: Caches

    nonisolated(unsafe) private static var featuredFonts: [String: (base: UIFont, font: UIFont)] = [:]
    nonisolated(unsafe) private static var featureSupport: [String: Set<String>] = [:]
    private static let featureLock = NSLock()

    /// `font` with the OpenType feature settings applied (cached; the entry
    /// holds the base font so its identity cannot be reused while cached).
    static func featuredFont(_ font: UIFont, _ settings: [(String, Int)]) -> UIFont {
        var key = "\(ObjectIdentifier(font).hashValue)|\(font.pointSize)"
        for (tag, value) in settings { key += "|\(tag)=\(value)" }
        featureLock.lock()
        if let hit = featuredFonts[key], hit.base === font {
            featureLock.unlock()
            return hit.font
        }
        featureLock.unlock()
        let list = settings.map {
            [kCTFontOpenTypeFeatureTag: $0.0, kCTFontOpenTypeFeatureValue: $0.1] as [CFString: Any]
        }
        let descriptor = CTFontDescriptorCreateWithAttributes(
            [kCTFontFeatureSettingsAttribute: list] as CFDictionary)
        let result = CTFontCreateCopyWithAttributes(font as CTFont, 0, nil, descriptor) as UIFont
        featureLock.lock()
        if featuredFonts.count > 4000 { featuredFonts.removeAll(keepingCapacity: true) }
        featuredFonts[key] = (font, result)
        featureLock.unlock()
        return result
    }

    /// Whether the face has an OpenType feature (by tag) or its AAT
    /// equivalent — WebKit's `supportsOpenTypeFeature` (`CTFontCopyFeatures`).
    static func fontSupports(_ font: UIFont, _ tag: String) -> Bool {
        let key = font.fontName
        featureLock.lock()
        let cached = featureSupport[key]
        featureLock.unlock()
        if let cached { return cached.contains(tag) }
        var tags: Set<String> = []
        let features = (CTFontCopyFeatures(font as CTFont) as? [[String: Any]]) ?? []
        for feature in features {
            let type = feature[kCTFontFeatureTypeIdentifierKey as String] as? Int ?? -1
            let selectors = feature[kCTFontFeatureTypeSelectorsKey as String] as? [[String: Any]] ?? []
            for sel in selectors {
                if let t = sel[kCTFontOpenTypeFeatureTag as String] as? String { tags.insert(t) }
                let s = sel[kCTFontFeatureSelectorIdentifierKey as String] as? Int ?? -1
                // AAT: kLowerCaseType(37)/kLowerCaseSmallCapsSelector(1),
                // kUpperCaseType(38)/kUpperCaseSmallCapsSelector(1),
                // kLowerCasePetiteCapsSelector(2)/kUpperCasePetiteCapsSelector(2).
                if type == 37, s == 1 { tags.insert("smcp") }
                if type == 38, s == 1 { tags.insert("c2sc") }
                if type == 37, s == 2 { tags.insert("pcap") }
                if type == 38, s == 2 { tags.insert("c2pc") }
            }
        }
        featureLock.lock()
        featureSupport[key] = tags
        featureLock.unlock()
        return tags.contains(tag)
    }

    /// Rewrites the runs marked `smallCapsSynthesisAttribute` (in place, same
    /// length): each lowercase character becomes its capital in the 0.7× font
    /// (with `allCaps`, capitals get the small font too). A character whose
    /// capital has another length (ß → SS) keeps its own form in the small
    /// font, so string indices stay valid for the formatter.
    static func applySmallCapsSynthesis(_ m: NSMutableAttributedString) {
        let full = NSRange(location: 0, length: m.length)
        let ns = NSString(string: m.string)
        var spans: [(NSRange, SmallCapsSynthesis)] = []
        m.enumerateAttribute(smallCapsSynthesisAttribute, in: full) { value, range, _ in
            if let info = value as? SmallCapsSynthesis { spans.append((range, info)) }
        }
        for (range, info) in spans {
            var i = range.location
            let end = NSMaxRange(range)
            while i < end {
                let r = ns.rangeOfComposedCharacterSequence(at: i)
                let cluster = ns.substring(with: r)
                let upper = cluster.uppercased()
                if upper != cluster {
                    // WebKit maps with `u_toupper` (simple case mapping): a
                    // character whose capital is longer (ß → SS) is left as is.
                    if (upper as NSString).length == r.length {
                        m.replaceCharacters(in: r, with: upper)
                        m.addAttribute(.font, value: info.font, range: r)
                    }
                } else if info.allCaps, cluster.lowercased() != cluster {
                    m.addAttribute(.font, value: info.font, range: r)
                }
                i = NSMaxRange(r)
            }
        }
        m.removeAttribute(smallCapsSynthesisAttribute, range: full)
    }
    #endif
}

// MARK: - Hyphenation

extension CoreTextMeasurer {
    #if canImport(UIKit)
    /// The hyphen WebKit shows at a hyphenation break (`RenderStyle::hyphenString`):
    /// U+2010 when the font has it, else U+002D.
    static func hyphenString(for font: UIFont) -> String {
        var ch: UniChar = 0x2010
        var glyph: CGGlyph = 0
        return CTFontGetGlyphsForCharacters(font as CTFont, &ch, &glyph, 1) && glyph != 0 ? "\u{2010}" : "-"
    }

    /// The advance of that hyphen in the run attributes' font.
    static func hyphenWidth(_ attrs: [NSAttributedString.Key: Any]) -> CGFloat {
        guard let font = attrs[.font] as? UIFont else { return 0 }
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: hyphenString(for: font), attributes: [.font: font]))
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }
    #endif
}

extension CSSLayoutEngine {

    nonisolated(unsafe) private static var hyphenationCache: [String: [Int]] = [:]
    nonisolated(unsafe) private static var hyphenationLocales: [String: CFLocale?] = [:]
    private static let hyphenationLock = NSLock()

    /// Text 3 §5.4 for one text node's (collapsed, transformed) text, shared by
    /// the formatter and the painter so both index the same string:
    /// `hyphens: none` removes U+00AD (neither an opportunity nor rendered);
    /// `hyphens: auto` inserts U+00AD at every hyphenation opportunity the
    /// content language's dictionary gives (`CFStringGetHyphenationLocation
    /// BeforeIndex`, as WebKit on Apple platforms). The line breaker then
    /// takes the last one that fits, hyphen included — WebKit's "hyphenate the
    /// word that overflows" — and shows a hyphen there. No `lang` on the node
    /// or an ancestor, or no dictionary for it: no automatic hyphenation
    /// (WebKit does not hyphenate without a language).
    static func applyingHyphens(_ text: String, hyphens: CSSHyphens?, node: HNode) -> String {
        switch hyphens {
        case .some(.none):
            return text.contains("\u{00AD}") ? text.replacingOccurrences(of: "\u{00AD}", with: "") : text
        case .some(.auto):
            guard let lang = contentLanguage(of: node), let locale = hyphenationLocale(lang) else { return text }
            return insertingSoftHyphens(text, locale: locale, lang: lang)
        default:
            return text
        }
    }

    /// The `lang` (or `xml:lang`) of the nearest element at or above `node`.
    static func contentLanguage(of node: HNode) -> String? {
        var current: HNode? = node.nodeType == .element ? node : node.parent
        var guardCount = 0
        while let n = current, guardCount < 256 {
            guardCount += 1
            if let lang = n.attributes["lang"] ?? n.attributes["xml:lang"] {
                let trimmed = lang.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            current = n.parent
        }
        return nil
    }

    private static func hyphenationLocale(_ lang: String) -> CFLocale? {
        hyphenationLock.lock()
        if let cached = hyphenationLocales[lang] {
            hyphenationLock.unlock()
            return cached
        }
        hyphenationLock.unlock()
        let locale = CFLocaleCreate(nil, CFLocaleIdentifier(rawValue: lang as CFString))
        let usable: CFLocale? = (locale.map { CFStringIsHyphenationAvailableForLocale($0) } ?? false) ? locale : nil
        hyphenationLock.lock()
        hyphenationLocales[lang] = usable
        hyphenationLock.unlock()
        return usable
    }

    /// `text` with U+00AD at each word's hyphenation locations (a word is a
    /// maximal run of letters and combining marks).
    private static func insertingSoftHyphens(_ text: String, locale: CFLocale, lang: String) -> String {
        let units = Array(text.utf16)
        guard units.count >= 4 else { return text }
        func isWordUnit(_ i: Int) -> Bool {
            let u = units[i]
            if UTF16.isLeadSurrogate(u) || UTF16.isTrailSurrogate(u) { return false }
            guard let scalar = Unicode.Scalar(u) else { return false }
            return CharacterSet.letters.contains(scalar) || CharacterSet.nonBaseCharacters.contains(scalar)
        }
        var out: [UInt16] = []
        out.reserveCapacity(units.count + 8)
        var i = 0
        var changed = false
        while i < units.count {
            guard isWordUnit(i) else { out.append(units[i]); i += 1; continue }
            var j = i
            while j < units.count, isWordUnit(j) { j += 1 }
            let word = Array(units[i..<j])
            let locations = hyphenationLocations(word, locale: locale, lang: lang)
            var next = 0
            for (k, u) in word.enumerated() {
                if next < locations.count, locations[next] == k {
                    out.append(0xAD)
                    changed = true
                    next += 1
                }
                out.append(u)
            }
            i = j
        }
        return changed ? String(decoding: out, as: UTF16.self) : text
    }

    /// Ascending hyphenation locations inside `word` (UTF-16 offsets, never 0
    /// or the end), cached per word and language.
    private static func hyphenationLocations(_ word: [UInt16], locale: CFLocale, lang: String) -> [Int] {
        guard word.count >= 4 else { return [] }
        let string = String(decoding: word, as: UTF16.self)
        let key = lang + "\u{1}" + string
        hyphenationLock.lock()
        if let cached = hyphenationCache[key] {
            hyphenationLock.unlock()
            return cached
        }
        hyphenationLock.unlock()
        let cf = string as CFString
        let length = CFStringGetLength(cf)
        var found: [Int] = []
        var before = length
        while before > 1 {
            let loc = CFStringGetHyphenationLocationBeforeIndex(cf, before, CFRange(location: 0, length: length),
                                                                0, locale, nil)
            if loc == kCFNotFound || loc <= 0 || loc >= before { break }
            if loc < length { found.append(loc) }
            before = loc
        }
        found.reverse()
        hyphenationLock.lock()
        if hyphenationCache.count > 20_000 { hyphenationCache.removeAll(keepingCapacity: true) }
        hyphenationCache[key] = found
        hyphenationLock.unlock()
        return found
    }
}
