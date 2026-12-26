import Foundation
import CoreText
import CoreGraphics
#if canImport(UIKit)
import UIKit
import SwiftUI
#endif

// MARK: - Text Measurer Protocol

/// Protocol for measuring text dimensions, injectable for testing.
protocol TextMeasurer {
    /// Measure a single text string with the given style constraints.
    func measureText(_ text: String, style: ResolvedStyle, maxWidth: CGFloat) -> CGSize

    /// Lightweight measurement using a BoxedStyle reference (8 bytes)
    /// instead of copying the full ResolvedStyle struct (1712 bytes).
    func measureText(_ text: String, boxedStyle: BoxedStyle?, maxWidth: CGFloat) -> CGSize

    /// Measure a pre-built attributed string.
    func measureAttributedText(_ attrString: NSAttributedString, maxWidth: CGFloat) -> CGSize

    /// The **max-content** width of `text` (CSS Sizing 3 §4.1): the widest
    /// paragraph laid out on one line, *unrounded*. `measureText` ceils to a
    /// whole pixel because it sizes a `UILabel`; an intrinsic width must not —
    /// WebKit's max-content for `fit-content width` is 107.09 px and a ceiled
    /// 108 is 0.9 px wrong on every shrink-to-fit box.
    func maxContentWidth(_ text: String, boxedStyle: BoxedStyle?) -> CGFloat

    /// The same for an already-built run: the unrounded one-line advance, with
    /// the trailing collapsible whitespace reported separately so the caller can
    /// hang it when the run ends there and count it when more follows.
    func maxContentWidth(attributed attrString: NSAttributedString)
        -> (width: CGFloat, trailingWhitespace: CGFloat)
}

extension TextMeasurer {
    func maxContentWidth(_ text: String, boxedStyle: BoxedStyle?) -> CGFloat {
        measureText(text, boxedStyle: boxedStyle, maxWidth: CGFloat.greatestFiniteMagnitude).width
    }

    func maxContentWidth(attributed attrString: NSAttributedString)
        -> (width: CGFloat, trailingWhitespace: CGFloat) {
        (measureAttributedText(attrString, maxWidth: CGFloat.greatestFiniteMagnitude).width, 0)
    }
}

// MARK: - CoreText Measurer

/// Production text measurer using CoreText for accurate line-breaking measurement.
/// Uses the same font resolution logic as UIKitNodeRenderer.buildUIFont
/// to ensure pixel-identical measurements.
nonisolated final class CoreTextMeasurer: TextMeasurer {

    func measureText(_ text: String, style: ResolvedStyle, maxWidth: CGFloat) -> CGSize {
        guard !text.isEmpty else { return .zero }

        // `layoutAttributes` already carries `word-spacing` as
        // `wordSpacingAttribute`, and `measureAttributedText` turns that into
        // per-space `.kern` via `resolveWordSpacing`. Calling `applyWordSpacing`
        // here too made `resolveWordSpacing` add the value on top of the kern it
        // had just written, so every measured string was one `word-spacing`
        // per space too wide (CSSLayoutTest 175: 73 px against WebKit's 60.8).
        let attrs = layoutAttributes(for: style)
        let attrString = NSAttributedString(string: text, attributes: attrs)
        return measureAttributedText(
            attrString,
            maxWidth: Self.wrappingWidth(maxWidth, whiteSpace: style.whiteSpace)
        )
    }

    /// Lightweight measurement that reads only the fields it needs from a
    /// BoxedStyle reference (8 bytes) instead of copying the full
    /// ResolvedStyle struct (1712 bytes) onto the stack.
    func measureText(_ text: String, boxedStyle: BoxedStyle?, maxWidth: CGFloat) -> CGSize {
        guard !text.isEmpty else { return .zero }

        // See `measureText(_:style:maxWidth:)`: word-spacing rides on the
        // attributes already and is resolved inside `measureAttributedText`.
        let attrs = layoutAttributes(forBoxed: boxedStyle)
        let attrString = NSAttributedString(string: text, attributes: attrs)
        // `white-space: pre`/`nowrap` never wraps, whatever the caller passed.
        // Enforcing it here (rather than at each of the six call sites) is what
        // stops a `pre` inline-block from being measured at the container width
        // and reporting its *first line* as its max-content width.
        return measureAttributedText(
            attrString,
            maxWidth: Self.wrappingWidth(maxWidth, whiteSpace: boxedStyle?.style.whiteSpace)
        )
    }

    /// The width to hand CoreText's line breaker for a line box `width` wide.
    ///
    /// WebKit compares content with the available width in `LayoutUnit`s
    /// (1/64 px, truncating), so content that is less than 1/64 px wider than
    /// the line still fits. CoreText compares raw floats: Courier 10 px
    /// advances 6.0003 px, so six characters (36.0018) did not fit a 36 px line
    /// and every exactly-filled line broke one character early. Use this at
    /// every `CTTypesetterSuggestLineBreak` / framesetter constraint that stands
    /// for a CSS line box.
    static let layoutUnitFitSlack: CGFloat = 1.0 / 64.0 - 1.0 / 4096.0
    static func lineFitWidth(_ width: CGFloat) -> CGFloat {
        (width.isFinite && width < 1e7) ? width + layoutUnitFitSlack : width
    }

    /// `maxWidth` adjusted for white-space: non-wrapping modes measure unbounded.
    static func wrappingWidth(_ maxWidth: CGFloat, whiteSpace: CSSWhiteSpace?) -> CGFloat {
        switch whiteSpace {
        case .some(.nowrap), .some(.pre):
            return .greatestFiniteMagnitude
        default:
            return maxWidth
        }
    }

    /// Carries CSS `word-spacing` through an attributed string built by a caller
    /// that only sees uniform attributes (the layout engine's inline-run builder).
    /// `resolveWordSpacing` turns it into real `.kern` on the space glyphs.
    static let wordSpacingAttribute = NSAttributedString.Key("HydraWordSpacing")

    /// Marks text whose white space is *preserved* (`pre`, `pre-wrap`, `break-spaces`): its trailing spaces are
    /// content, not collapsible space that hangs, so max-content counts them (Text 3 §4.1.3; WebKit measures `pre-wrap`
    /// "aa " as 30 px, not 12)
    static let preservedSpaceAttribute = NSAttributedString.Key("HydraPreservedSpace")

    /// Text 3 §4.2 `tab-size`: a preserved tab advances to the next multiple of `tab-size` × the advance of U+0020
    /// (plus `letter-spacing` and `word-spacing`), or of the `<length>`. CoreText's default is a 28 pt interval. Tab
    /// stops are measured from the start of the line, which is the block's start edge for an unindented line.
    static func applyTabSize(_ paragraphStyle: NSMutableParagraphStyle, style: ResolvedStyle, font: UIFont) {
        let size = style.tabSize ?? 8
        let interval: CGFloat
        if style.tabSizeIsLength {
            interval = size
        } else {
            let ct = font as CTFont
            var ch: UniChar = 0x20
            var glyph: CGGlyph = 0
            var advance = CGSize.zero
            if CTFontGetGlyphsForCharacters(ct, &ch, &glyph, 1) {
                CTFontGetAdvancesForGlyphs(ct, .horizontal, &glyph, &advance, 1)
            }
            let space = advance.width + (style.letterSpacing ?? 0) + (style.wordSpacing ?? 0)
            interval = size * space
        }
        paragraphStyle.tabStops = []
        // A zero interval would make CoreText fall back to its default.
        paragraphStyle.defaultTabInterval = max(0.01, interval)
    }

    /// the width of the white space that *hangs* at the end of `line` — collapsible spaces and tabs (and the zero-width
    /// markers among them). `CTLineGetTrailingWhitespaceWidth` also counts U+00A0 (and U+2007, U+202F), which CSS never
    /// collapses or hangs: an inline-block holding only `&nbsp;&nbsp;` measured 0 wide (p08c; WebKit 16.7). `string` is
    /// the line's backing string.
    static func hangingWhitespaceWidth(_ line: CTLine, in string: NSString) -> CGFloat {
        let trailing = CGFloat(CTLineGetTrailingWhitespaceWidth(line))
        guard trailing > 0 else { return 0 }
        let r = CTLineGetStringRange(line)
        let end = min(string.length, r.location + r.length)
        var t = end
        while t > r.location {
            let c = string.character(at: t - 1)
            if c == 0x20 || c == 0x09 || c == 0x0A || c == 0xFEFF || c == 0x200B || c == 0x034F {
                t -= 1
            } else {
                break
            }
        }
        guard t > r.location, isNonCollapsibleSpace(string.character(at: t - 1)) else { return trailing }
        guard t < end else { return 0 }
        let typo = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        return max(0, typo - CSSLayoutEngine.glyphStartOffset(line, t))
    }

    /// Space characters CoreText treats as trailing white space but CSS does
    /// not collapse (Text 3 §4.1): no-break, figure and narrow no-break space.
    @inline(__always) static func isNonCollapsibleSpace(_ c: unichar) -> Bool {
        c == 0xA0 || c == 0x2007 || c == 0x202F
    }

    static func preservesSpaces(_ ws: CSSWhiteSpace?) -> Bool {
        ws == .pre || ws == .preWrap || ws == .breakSpaces
    }

    /// Converts any `wordSpacingAttribute` runs into per-space `.kern`, and synthesizes the small capitals of runs
    /// marked `smallCapsSynthesisAttribute` — the one step every CoreText line of layout and paint goes through.
    static func resolveWordSpacing(_ attrString: NSAttributedString) -> NSAttributedString {
        let full = NSRange(location: 0, length: attrString.length)
        var found = false
        attrString.enumerateAttribute(wordSpacingAttribute, in: full) { value, _, stop in
            if value != nil { found = true; stop.pointee = true }
        }
        var synthesizes = false
        attrString.enumerateAttribute(smallCapsSynthesisAttribute, in: full) { value, _, stop in
            if value != nil { synthesizes = true; stop.pointee = true }
        }
        guard found || synthesizes else { return attrString }

        let mutable = NSMutableAttributedString(attributedString: attrString)
        #if canImport(UIKit)
        if synthesizes { applySmallCapsSynthesis(mutable) }
        #endif
        guard found else { return mutable }
        let ns = mutable.string as NSString
        mutable.enumerateAttribute(wordSpacingAttribute, in: full) { value, range, _ in
            guard let extra = value as? CGFloat, extra != 0 else { return }
            var index = range.location
            while index < range.location + range.length {
                let c = ns.character(at: index)
                if c == 0x20 || c == 0xA0 {
                    let base = (mutable.attribute(.kern, at: index, effectiveRange: nil) as? CGFloat) ?? 0
                    mutable.addAttribute(.kern, value: base + extra, range: NSRange(location: index, length: 1))
                }
                index += 1
            }
        }
        mutable.removeAttribute(wordSpacingAttribute, range: full)
        return mutable
    }

    /// CSS `word-spacing`: extra advance on every word-separating space.
    /// AppKit/UIKit have no word-spacing attribute, so it rides on `.kern` of the
    /// space glyphs themselves (which is exactly what the property specifies).
    static func applyWordSpacing(
        _ attrString: NSAttributedString,
        wordSpacing: CGFloat?,
        letterSpacing: CGFloat?
    ) -> NSAttributedString {
        guard let wordSpacing, wordSpacing != 0, attrString.length > 0 else { return attrString }
        let mutable = NSMutableAttributedString(attributedString: attrString)
        let kern = (letterSpacing ?? 0) + wordSpacing
        let ns = mutable.string as NSString
        var index = 0
        while index < ns.length {
            let c = ns.character(at: index)
            // U+0020 and U+00A0 are the word separators CSS counts.
            if c == 0x20 || c == 0xA0 {
                mutable.addAttribute(.kern, value: kern, range: NSRange(location: index, length: 1))
            }
            index += 1
        }
        return mutable
    }

    /// Distance from the top of the first line box to its alphabetic baseline.
    /// Used for flex `align-self: baseline` and for inline `vertical-align`.
    func firstLineAscent(boxedStyle: BoxedStyle?) -> CGFloat {
        let attrs = layoutAttributes(forBoxed: boxedStyle)
        #if canImport(UIKit)
        guard let font = attrs[.font] as? UIFont else { return 0 }
        let m = Self.contentAreaMetrics(font)
        let lineHeight = boxedStyle?.style.lineHeight ?? Self.normalLineHeight(font)
        // Same half-leading split the inline formatter uses, so a baseline
        // computed here lands on the line box the formatter produced.
        return CSSLayoutEngine.inlineBoxExtent(
            ascent: m.0, descent: m.1, lineHeight: lineHeight).0
        #else
        return 0
        #endif
    }

    /// Unrounded typographic advance of a string in a boxed style's font.
    ///
    /// `measureText` ceils to a whole pixel (it exists to size a `UILabel`),
    /// which costs up to 1 px per call. A form control's intrinsic width is
    /// `size × avgCharWidth`, so a ceiled per-string measurement is wrong by
    /// almost a whole character: case 315's `<input size=4>` at a 6 px font
    /// came out 25 px against WebKit's 18.1.
    func advanceWidth(_ text: String, boxedStyle: BoxedStyle?) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let attrs = layoutAttributes(forBoxed: boxedStyle)
        let attrString = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(Self.resolveWordSpacing(attrString))
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    /// Max-content width: the widest hard-break-delimited paragraph's
    /// typographic advance, with trailing collapsible whitespace hung off the
    /// end the way a line box does (CSS Text §4.1.3) and **no** pixel rounding.
    func maxContentWidth(_ text: String, boxedStyle: BoxedStyle?) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let attrs = layoutAttributes(forBoxed: boxedStyle)
        // Preserved spaces are content.
        let keepTrailing = Self.preservesSpaces(boxedStyle?.style.whiteSpace)
        var widest: CGFloat = 0
        for paragraph in text.split(separator: "\n", omittingEmptySubsequences: false) {
            guard !paragraph.isEmpty else { continue }
            let attrString = NSAttributedString(string: String(paragraph), attributes: attrs)
            let line = CTLineCreateWithAttributedString(Self.resolveWordSpacing(attrString))
            let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            widest = max(widest, advance - (keepTrailing ? 0
                : Self.hangingWhitespaceWidth(line, in: attrString.string as NSString)))
        }
        return widest
    }

    func maxContentWidth(attributed attrString: NSAttributedString)
        -> (width: CGFloat, trailingWhitespace: CGFloat) {
        guard attrString.length > 0 else { return (0, 0) }
        let resolved = Self.resolveWordSpacing(attrString)
        let ns = resolved.string as NSString
        var widest: CGFloat = 0
        var lastTrailing: CGFloat = 0
        var start = 0
        while start <= ns.length {
            let searchRange = NSRange(location: start, length: ns.length - start)
            let breakRange = ns.range(of: "\n", options: [], range: searchRange)
            let end = breakRange.location == NSNotFound ? ns.length : breakRange.location
            if end > start {
                let paragraph = resolved.attributedSubstring(from: NSRange(location: start, length: end - start))
                let line = CTLineCreateWithAttributedString(paragraph)
                let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                var trailing = Self.hangingWhitespaceWidth(line, in: paragraph.string as NSString)
                // Preserved trailing spaces are content.
                if trailing > 0,
                   paragraph.attribute(Self.preservedSpaceAttribute, at: paragraph.length - 1,
                                       effectiveRange: nil) != nil {
                    trailing = 0
                }
                widest = max(widest, advance - trailing)
                lastTrailing = trailing
            } else {
                lastTrailing = 0
            }
            if breakRange.location == NSNotFound { break }
            start = end + 1
        }
        return (widest, lastTrailing)
    }

    /// Ascent of the first line of an already-built attributed string.
    func firstLineAscent(of attrString: NSAttributedString) -> CGFloat {
        guard attrString.length > 0 else { return 0 }
        let line = CTLineCreateWithAttributedString(attrString)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        return ascent
    }

    func measureAttributedText(_ attrString: NSAttributedString, maxWidth: CGFloat) -> CGSize {
        guard attrString.length > 0 else { return .zero }

        let attrString = Self.resolveWordSpacing(attrString)
        let constraintSize = CGSize(
            width: maxWidth > 0 ? maxWidth : CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )

        // `CTFramesetterSuggestFrameSizeWithConstraints` reports the width of the
        // *first* paragraph when the string contains hard line breaks, so a
        // `white-space: pre` inline-block measured 324 pt where WebKit's
        // max-content width is 421. Measure each paragraph and take the widest.
        let ns = attrString.string as NSString
        if ns.range(of: "\n").location != NSNotFound {
            var maxLineWidth: CGFloat = 0
            var totalHeight: CGFloat = 0
            var start = 0
            while start <= ns.length {
                let searchRange = NSRange(location: start, length: ns.length - start)
                let breakRange = ns.range(of: "\n", options: [], range: searchRange)
                let end = breakRange.location == NSNotFound ? ns.length : breakRange.location
                let paragraph = attrString.attributedSubstring(from: NSRange(location: start, length: end - start))
                if paragraph.length > 0 {
                    let size = Self.suggestSize(paragraph, constraint: constraintSize)
                    maxLineWidth = max(maxLineWidth, size.width)
                    totalHeight += size.height
                } else {
                    // An empty paragraph still generates a full line box.
                    totalHeight += Self.emptyLineHeight(of: attrString, at: min(start, max(0, ns.length - 1)))
                }
                if breakRange.location == NSNotFound { break }
                start = end + 1
            }
            return CGSize(width: ceil(maxLineWidth), height: ceil(totalHeight))
        }

        let suggestedSize = Self.suggestSize(attrString, constraint: constraintSize)

        // Ceil to pixel boundaries to match UILabel behavior
        return CGSize(
            width: ceil(suggestedSize.width),
            height: ceil(suggestedSize.height)
        )
    }

    /// CSS 2.1 §10.8: a line box is exactly as tall as the used `line-height` of
    /// the inline boxes on it — nothing about the glyphs adds to it.
    /// `CTFramesetterSuggestFrameSizeWithConstraints` does not promise that: with
    /// `min/maximumLineHeight` pinned it returns `n × line-height + 1` for some
    /// font / line-height pairs (Courier 10 px with `line-height: 12px` measures
    /// 13.0 and two lines measure 25.0; Helvetica Neue 16 px with 18 px measures
    /// 19.0) while returning the exact value for the neighbouring ones. That
    /// stray pixel is defect 00-10 (`p#l00`, `font: 10px/12px monospace`).
    ///
    /// So CoreText is asked for the *width* and the line breaks only; the height
    /// is `lines × lineBox`, with `lineBox` built by the same
    /// `inlineBoxExtent` rule the inline formatting context uses, so a paragraph
    /// measured here and one laid out there agree.
    private static func suggestSize(_ attrString: NSAttributedString, constraint: CGSize) -> CGSize {
        let framesetter = CTFramesetterCreateWithAttributedString(attrString)
        let fitConstraint = CGSize(width: lineFitWidth(constraint.width), height: constraint.height)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: 0), nil, fitConstraint, nil
        )
        let box = lineBoxHeight(of: attrString)
        let lines = lineCount(attrString, width: constraint.width)
        // the framesetter hangs trailing U+00A0 like a space; on a one-line paragraph count it.
        var width = suggested.width
        if lines == 1 {
            let ns = attrString.string as NSString
            var t = ns.length
            while t > 0, ns.character(at: t - 1) == 0x20 || ns.character(at: t - 1) == 0x09
                || ns.character(at: t - 1) == 0xFEFF || ns.character(at: t - 1) == 0x200B { t -= 1 }
            if t > 0, isNonCollapsibleSpace(ns.character(at: t - 1)) {
                let line = CTLineCreateWithAttributedString(attrString)
                let visible = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                    - hangingWhitespaceWidth(line, in: ns)
                width = max(width, visible)
            }
        }
        guard box > 0 else { return CGSize(width: width, height: suggested.height) }
        return CGSize(width: width, height: CGFloat(lines) * box)
    }

    /// The line box height of a run of attributed text: the tallest
    /// half-leading-adjusted extent of the fonts in it, at their used
    /// `line-height` (which `layoutAttributes` pins as `min/maximumLineHeight`).
    private static func lineBoxHeight(of attrString: NSAttributedString) -> CGFloat {
        #if canImport(UIKit)
        guard attrString.length > 0 else { return 0 }
        var result: CGFloat = 0
        attrString.enumerateAttributes(in: NSRange(location: 0, length: attrString.length),
                                       options: []) { attrs, _, _ in
            guard let font = attrs[.font] as? UIFont else { return }
            let used = (attrs[.paragraphStyle] as? NSParagraphStyle)?.maximumLineHeight ?? 0
            let box = used > 0 ? used : normalLineHeight(font)
            let m = contentAreaMetrics(font)
            let e = CSSLayoutEngine.inlineBoxExtent(ascent: m.0, descent: m.1, lineHeight: box)
            result = max(result, e.0 + e.1)
        }
        return result
        #else
        return 0
        #endif
    }

    /// How many line boxes a hard-break-free run wraps into at `width`.
    /// `CTTypesetterSuggestLineBreak` uses the same breaking CoreText's
    /// framesetter does, without materialising a `CTLine` per line.
    private static func lineCount(_ attrString: NSAttributedString, width: CGFloat) -> Int {
        let length = attrString.length
        guard length > 0 else { return 0 }
        guard width.isFinite, width > 0, width < 1e7 else { return 1 }
        let ts = CTTypesetterCreateWithAttributedString(attrString)
        var start = 0
        var lines = 0
        while start < length {
            let count = CTTypesetterSuggestLineBreak(ts, start, Double(lineFitWidth(width)))
            if count <= 0 { break }
            start += count
            lines += 1
            if lines > 20000 { break }
        }
        return max(1, lines)
    }

    /// Height of a line box that has no glyphs, from the paragraph style / font
    /// in effect at `index`.
    private static func emptyLineHeight(of attrString: NSAttributedString, at index: Int) -> CGFloat {
        guard attrString.length > 0 else { return 0 }
        let i = min(max(0, index), attrString.length - 1)
        if let ps = attrString.attribute(.paragraphStyle, at: i, effectiveRange: nil) as? NSParagraphStyle,
           ps.minimumLineHeight > 0 {
            return ps.minimumLineHeight
        }
        if let font = attrString.attribute(.font, at: i, effectiveRange: nil) as? UIFont {
            return normalLineHeight(font)
        }
        return 0
    }

    // MARK: - Attribute Construction

    /// Build NSAttributedString attributes for text measurement.
    /// Mirrors UIKitNodeRenderer.attributesForStyle for consistency.
    func layoutAttributes(for style: ResolvedStyle) -> [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [:]

        let fontSize = style.fontSize ?? 16
        let face = Self.resolvedFace(style, size: fontSize)
        // `font-size-adjust` (Fonts 4 §2.6), then the font features and letter-spacing (CoreTextFontFeatures.swift).
        let font = Self.sizeAdjusted(face.font, adjust: style.fontSizeAdjust)
        attrs[.font] = font
        Self.applyFontFeatures(&attrs, font: font, inputs: FontFeatureInputs(style: style))
        Self.applySyntheticBold(face.syntheticBoldOffset, size: fontSize, to: &attrs)

        if let wordSpacing = style.wordSpacing, wordSpacing != 0 {
            attrs[Self.wordSpacingAttribute] = wordSpacing
        }

        // Line height + text alignment via paragraph style
        let paragraphStyle = NSMutableParagraphStyle()
        var hasParagraphStyle = false

        let lineBox = style.lineHeight ?? Self.normalLineHeight(font)
        paragraphStyle.minimumLineHeight = lineBox
        paragraphStyle.maximumLineHeight = lineBox
        hasParagraphStyle = true
        if Self.preservesSpaces(style.whiteSpace) {
            Self.applyTabSize(paragraphStyle, style: style, font: font)
            attrs[Self.preservedSpaceAttribute] = true
        }

        if let align = style.textAlign {
            switch align {
            case .left: paragraphStyle.alignment = .left
            case .center: paragraphStyle.alignment = .center
            case .right: paragraphStyle.alignment = .right
            case .justify: paragraphStyle.alignment = .justified
            }
            hasParagraphStyle = true
        }

        if hasParagraphStyle {
            attrs[.paragraphStyle] = paragraphStyle
        }

        return attrs
    }

    /// Lightweight attribute builder that reads individual fields from a
    /// BoxedStyle reference instead of copying the entire ResolvedStyle struct.
    func layoutAttributes(forBoxed boxed: BoxedStyle?) -> [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [:]

        let fontSize = boxed?.style.fontSize ?? 16
        // the whole font description (exact weight, stretch, synthesis) and WebKit's synthetic bold.
        let face = boxed.map { Self.resolvedFace($0.style, size: fontSize) }
            ?? WebFontRegistry.resolveFace(familyList: nil, weight: 400, italic: false, size: fontSize)
        // `font-size-adjust` (Fonts 4 §2.6), then the font features and letter-spacing (CoreTextFontFeatures.swift).
        let font = Self.sizeAdjusted(face.font, adjust: boxed?.style.fontSizeAdjust)
        attrs[.font] = font
        Self.applyFontFeatures(&attrs, font: font, inputs: FontFeatureInputs(boxed: boxed))
        Self.applySyntheticBold(face.syntheticBoldOffset, size: fontSize, to: &attrs)

        if let wordSpacing = boxed?.style.wordSpacing, wordSpacing != 0 {
            attrs[Self.wordSpacingAttribute] = wordSpacing
        }

        let paragraphStyle = NSMutableParagraphStyle()
        var hasParagraphStyle = false

        let lineBox = boxed?.style.lineHeight ?? Self.normalLineHeight(font)
        paragraphStyle.minimumLineHeight = lineBox
        paragraphStyle.maximumLineHeight = lineBox
        hasParagraphStyle = true
        if let boxed, Self.preservesSpaces(boxed.style.whiteSpace) {
            Self.applyTabSize(paragraphStyle, style: boxed.style, font: font)
            attrs[Self.preservedSpaceAttribute] = true
        }

        if let align = boxed?.style.textAlign {
            switch align {
            case .left: paragraphStyle.alignment = .left
            case .center: paragraphStyle.alignment = .center
            case .right: paragraphStyle.alignment = .right
            case .justify: paragraphStyle.alignment = .justified
            }
            hasParagraphStyle = true
        }

        if hasParagraphStyle {
            attrs[.paragraphStyle] = paragraphStyle
        }

        return attrs
    }

    // MARK: - `line-height: normal`

    #if canImport(UIKit)
    /// WebKit's `FontMetrics::lineSpacing()` for `line-height: normal`.
    ///
    /// The ascent, the descent and the line gap are each rounded to whole pixels
    /// **before** they are added — CoreText's own natural line height rounds the
    /// *sum*, which is 1 px short for most faces. Verified against WKWebView on
    /// iOS 26 for SF at 12/13.333/14/16/17/20 px, Helvetica Neue, Georgia and
    /// Courier: every one matches `ceil(a) + ceil(d) + ceil(leading)` exactly,
    /// and none matches `ceil(a + d + leading)`.
    ///
    /// Worth 1 px per line box everywhere, and 12 px on a two-line button.
    /// `line-height: normal`. Measured against a WKWebView (CSSLayoutTest
    /// 280/281/282): SF at 16 px gives a 20 px line box, at 10 px 13, at 6 px 8 —
    /// i.e. `ceil(ascent) + ceil(descent) + ceil(lineGap)`, the same rounding the
    /// content area uses. (`lroundf` on each term, which is what WebKit's
    /// `Font::platformInit` does on other ports, gives 19/12/7 and is wrong here.)
    ///
    /// Plus WebKit iOS's Helvetica/Times ascent adjustment (`FontMetrics.webKitAscentAdjustment`): Helvetica 16 px is
    /// 20, not 17.
    static func normalLineHeight(_ font: UIFont) -> CGFloat {
        FontMetrics.normalLineSpacing(font as CTFont)
    }

    /// CSS 2.2 §10.8.1 / Inline 3 §4: with `line-height: normal` an inline box's layout bounds also cover the
    /// **fallback fonts** its glyphs were drawn from (WebKit `LineBoxBuilder::adjustLayoutBoundsWithFallbackFonts`:
    /// each font's integral ascent/descent grown by its own half line-gap). Returns, for each run of `line` whose
    /// CoreText font is not the font the attributed string asked for (the cascade picked another face — emoji, CJK,
    /// Arabic, or the next CSS family), the run's first string index and that font's half-leading-adjusted (ascent,
    /// descent). Marker/space-only runs are skipped.
    static func fallbackFontExtents(line: CTLine, text: NSAttributedString, lineGap: Bool = true)
        -> [(index: Int, ascent: CGFloat, descent: CGFloat)] {
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun], runs.count > 0 else { return [] }
        let ns = text.string as NSString
        var out: [(index: Int, ascent: CGFloat, descent: CGFloat)] = []
        for run in runs {
            let range = CTRunGetStringRange(run)
            guard range.length > 0, range.location < text.length else { continue }
            let attrs = CTRunGetAttributes(run) as NSDictionary
            guard let runFontRef = attrs[kCTFontAttributeName] else { continue }
            let runFont = runFontRef as! CTFont
            guard let asked = text.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont else { continue }
            let askedCT = asked as CTFont
            if runFont === askedCT || CFEqual(runFont, askedCT) { continue }
            if (CTFontCopyPostScriptName(runFont) as String) == (CTFontCopyPostScriptName(askedCT) as String) { continue }
            var hasInk = false
            for i in range.location..<min(ns.length, range.location + range.length) {
                let c = ns.character(at: i)
                if c > 0x20 && c != 0xA0 && c != 0xFEFF && c != 0x200B && c != 0x034F && c != 0xFFFC
                    && c != 0x00AD && !(c >= 0x200C && c <= 0x200F) { hasInk = true; break }
            }
            guard hasInk else { continue }
            // A ruby annotation box's line takes no line gap (WebKit `enclosingAscentDescentWithFallbackFonts`:
            // `!rootBox().isRubyAnnotationBox()`).
            let a = FontMetrics.contentAscent(runFont)
            let d = FontMetrics.contentDescent(runFont)
            let e = CSSLayoutEngine.inlineBoxExtent(ascent: a, descent: d,
                                                    lineHeight: lineGap ? FontMetrics.normalLineSpacing(runFont) : a + d)
            out.append((range.location, e.0, e.1))
        }
        return out
    }

    /// True when `text` has a visible character `style`'s primary font has no
    /// glyph for — a `line-height: normal` block with such text needs per-line
    /// fallback metrics (11-6), so it goes through the IFC.
    static func needsFallbackFont(_ text: String, style: ResolvedStyle) -> Bool {
        let units = Array(text.utf16).filter { $0 > 0x20 && $0 != 0xA0 && $0 != 0xAD && !($0 >= 0x200B && $0 <= 0x200F) && $0 != 0xFEFF }
        guard !units.isEmpty else { return false }
        let font = resolvedFace(style, size: max(0.01, style.fontSize ?? 16)).font as CTFont
        var chars = units
        var glyphs = [CGGlyph](repeating: 0, count: chars.count)
        return !CTFontGetGlyphsForCharacters(font, &chars, &glyphs, chars.count)
    }

    /// The *content area* of an inline box: `ceil`ed ascent/descent, which is what WebKit reports as an inline
    /// element's border-box height (SF at 16 px measures 20 in a WKWebView, at 10 px 13, at 6 px 8), with the
    /// Helvetica/Times ascent adjustment.
    static func contentAreaMetrics(_ font: UIFont) -> (CGFloat, CGFloat) {
        let ct = font as CTFont
        return (FontMetrics.contentAscent(ct), FontMetrics.contentDescent(ct))
    }
    #endif

    // MARK: - Font-relative units

    /// `FontMetrics` (Style) cannot see `WebFontRegistry` (Renderer); every measurer hands it the registry's resolver
    /// once, so the style resolver's `ch`/`ex` come from the face paint uses. `PageEngine` owns a measurer, so this
    /// runs before the first style resolution.
    private static let fontMetricsResolverInstalled: Void = {
        #if canImport(UIKit)
        // `lh`'s `normal` (Values 4 §6.1.1) is this rule.
        StyleResolver.normalLineHeightOfFace = { CoreTextMeasurer.normalLineHeight($0) }
        FontMetrics.installFaceResolver { family, weight, italic, size in
            WebFontRegistry.resolveFont(familyList: family, weight: weight, italic: italic, size: size)
        }
        #endif
    }()

    init() {
        _ = Self.fontMetricsResolverInstalled
    }

    /// `ch` and `ex` of a font (CSS Values 4 §6.1.1) for the face
    /// `WebFontRegistry` resolves for this family list / weight / style / size —
    /// the face paint uses. The measurement and its cache live in
    /// `FontMetrics` (Style), which the style resolver calls directly.
    static func fontRelativeUnits(fontFamily: String?, fontWeight: Font.Weight?,
                                  fontStyle: String?, size: CGFloat) -> (ch: CGFloat, ex: CGFloat) {
        guard size > 0 else { return (ch: size * 0.5, ex: size * 0.5) }
        #if canImport(UIKit)
        return FontMetrics.relativeUnits(of: WebFontRegistry.resolveFont(
            familyList: fontFamily,
            weight: WebFontRegistry.cssWeight(from: fontWeight),
            italic: isItalic(fontStyle),
            size: size
        ))
        #else
        return (ch: size * 0.5, ex: size * 0.5)
        #endif
    }

    // MARK: - Font Construction

    /// Build the `UIFont` for a style — the *same* call `UIKitNodeRenderer.buildUIFont`
    /// makes, so measurement and paint always resolve to the same face.
    ///
    /// `WebFontRegistry.resolveFont` is `nonisolated`: this runs on the layout
    /// thread, off the main actor. UIFont and CTFont are toll-free bridged, so
    /// CoreText measures with exactly the metrics UIKit paints with.
    #if canImport(UIKit)
    func buildFont(style: ResolvedStyle, size: CGFloat) -> UIFont {
        Self.resolvedFace(style, size: size).font
    }

    /// Lightweight font builder that takes only the fields it needs, avoiding a 1712-byte ResolvedStyle copy on the
    /// stack. (the text paths pass them through `layoutAttributes`.)
    func buildFont(fontFamily: String?, fontWeight: Font.Weight?, fontStyle: String?, size: CGFloat,
                   stretch: CGFloat? = nil, weightNumber: Int16? = nil, synthesis: UInt8? = nil) -> UIFont {
        var weight = WebFontRegistry.cssWeight(from: fontWeight)
        if let n = weightNumber, ResolvedStyle.fontWeight(fromCSSNumber: Int(n)) == (fontWeight ?? .regular) {
            weight = Int(n)
        }
        return WebFontRegistry.resolveFont(
            familyList: fontFamily,
            weight: weight,
            italic: Self.isItalic(fontStyle),
            size: size,
            stretch: stretch ?? 100,
            synthesis: synthesis ?? 7
        )
    }

    /// `font-style: italic | oblique [<angle>]` asks for a slanted face.
    static func isItalic(_ fontStyle: String?) -> Bool {
        guard let s = fontStyle else { return false }
        return s == "italic" || s.hasPrefix("oblique")
    }

    /// The face a style resolves to (Fonts 4 §5: family list, exact weight, stretch, style, synthesis)
    static func resolvedFace(_ style: ResolvedStyle, size: CGFloat) -> WebFontRegistry.ResolvedFace {
        WebFontRegistry.resolveFace(familyList: style.fontFamily, weight: style.cssFontWeight,
                                    italic: isItalic(style.fontStyle), size: size,
                                    stretch: style.cssFontStretch, synthesis: style.fontSynthesis ?? 7)
    }

    /// Fonts 4 §7.1 synthetic bold as WebKit draws it: every glyph advances
    /// `size / 36` further (rides on `.kern`, after any letter-spacing) and the
    /// ink is thickened by a fill+stroke of the same width.
    static func applySyntheticBold(_ offset: CGFloat, size: CGFloat, to attrs: inout [NSAttributedString.Key: Any]) {
        guard offset > 0, size > 0 else { return }
        attrs[.kern] = ((attrs[.kern] as? CGFloat) ?? 0) + offset
        attrs[.strokeWidth] = -(offset / size * 100)
    }

    private func uiFontWeight(from weight: Font.Weight?) -> UIFont.Weight {
        guard let weight else { return .regular }
        switch weight {
        case .ultraLight: return .ultraLight
        case .thin: return .thin
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        case .black: return .black
        default: return .regular
        }
    }
    #endif
}

// MARK: - fallback fonts in `line-height: normal` line boxes

#if canImport(UIKit)
extension CSSLayoutEngine {
    /// CSS 2.2 §10.8.1 (11-6): for each run of `line` drawn from a fallback
    /// font, the text entry that owns it — when that text's inline box has
    /// `line-height: normal` — and the fallback font's half-leading-adjusted
    /// extent (`CoreTextMeasurer.fallbackFontExtents`). Out of line on purpose:
    /// the IFC is on the layout recursion path.
    @inline(never)
    func fallbackFontLineContributions(line: CTLine, text: NSAttributedString, entries: [InlineEntry],
                                       root: HNode? = nil)
        -> [(entry: Int, ascent: CGFloat, descent: CGFloat)] {
        var out: [(entry: Int, ascent: CGFloat, descent: CGFloat)] = []
        let lineGap = !(root.map(isRubyAnnotationBox) ?? false)
        for fb in CoreTextMeasurer.fallbackFontExtents(line: line, text: text, lineGap: lineGap) {
            guard let i = entries.firstIndex(where: {
                !$0.isElement && !$0.isAtomicBox && $0.start <= fb.index && fb.index < $0.end
            }) else { continue }
            let lineHeight = entries[i].node.parent.flatMap { styleMap[$0.id]?.style.lineHeight }
            guard lineHeight == nil else { continue }
            out.append((i, fb.ascent, fb.descent))
        }
        return out
    }
}
#endif
