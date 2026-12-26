// PretextMeasurer.swift
// Native Swift port of the pretext text layout algorithm.
// https://github.com/chenglou/pretext
//
// Two-phase approach:
//   Phase 1 (prepare): Segment text into words/spaces, measure each via CoreText.
//   Phase 2 (layout):  Walk segments with pure arithmetic to compute line breaks.
//
// This gives precise control over where line breaks occur and enables fast
// min-content width calculation (max word width) without re-measuring.

import Foundation
import CoreText
import CoreGraphics
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Segment Types

/// The kind of a text segment, determining line-break behavior.
enum PretextSegmentKind {
    case text          // A word — only breaks at segment boundaries
    case space         // Collapsible whitespace — valid break point
    case hardBreak     // Forced line break (\n in pre-wrap)
    case tab           // Tab character
}

/// A measured text segment with its width and break behavior.
struct PretextSegment {
    let text: String
    let kind: PretextSegmentKind
    let width: CGFloat           // Measured width of this segment
    let graphemeWidths: [CGFloat]? // Per-grapheme widths for break-word (nil if single grapheme or not breakable)
}

// MARK: - Prepared Text

/// The result of the prepare phase — all measurements cached for fast layout.
struct PreparedText {
    let segments: [PretextSegment]
    let lineHeight: CGFloat      // CSS line-height or font default
    let font: CTFont
}

// MARK: - Layout Result

/// The result of the layout phase.
struct PretextLayoutResult {
    let lineCount: Int
    let width: CGFloat           // Widest line width
    let height: CGFloat          // lineCount * lineHeight
    let minContentWidth: CGFloat // Width of the widest unbreakable segment
}

// MARK: - PretextMeasurer

/// Native Swift text measurer using pretext's two-phase algorithm.
/// Segments text into words/spaces, measures each via CoreText, then
/// computes line breaks and min-content width via pure arithmetic.
nonisolated final class PretextMeasurer {

    /// Floating-point tolerance for line fitting (matches Safari's 1/64 px).
    private static let lineFitEpsilon: CGFloat = 1.0 / 64.0

    // MARK: - Phase 1: Prepare

    /// Segments and measures text for a given font configuration.
    /// After preparation, layout() calls are pure arithmetic.
    static func prepare(
        text: String,
        font: CTFont,
        letterSpacing: CGFloat = 0,
        whiteSpace: CSSWhiteSpace = .normal
    ) -> PreparedText {
        guard !text.isEmpty else {
            return PreparedText(segments: [], lineHeight: CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font), font: font)
        }

        let segments = segment(text: text, whiteSpace: whiteSpace)
        let measured = segments.map { seg -> PretextSegment in
            if seg.kind == .hardBreak {
                return PretextSegment(text: seg.text, kind: .hardBreak, width: 0, graphemeWidths: nil)
            }
            if seg.kind == .space || seg.kind == .tab {
                let w = measureSegment(seg.text, font: font, letterSpacing: letterSpacing)
                return PretextSegment(text: seg.text, kind: seg.kind, width: w, graphemeWidths: nil)
            }
            // Text segment — measure whole word and individual graphemes
            let wordWidth = measureSegment(seg.text, font: font, letterSpacing: letterSpacing)
            let graphemes = Array(seg.text)
            let graphemeWidths: [CGFloat]?
            if graphemes.count > 1 {
                graphemeWidths = graphemes.map { char in
                    measureSegment(String(char), font: font, letterSpacing: letterSpacing)
                }
            } else {
                graphemeWidths = nil
            }
            return PretextSegment(text: seg.text, kind: .text, width: wordWidth, graphemeWidths: graphemeWidths)
        }

        let lineHeight = ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font))
        return PreparedText(segments: measured, lineHeight: lineHeight, font: font)
    }

    // MARK: - Phase 2: Layout

    /// Computes line breaks and dimensions by walking pre-measured segments.
    /// Pure arithmetic — no CoreText calls.
    static func layout(
        prepared: PreparedText,
        maxWidth: CGFloat,
        lineHeight: CGFloat? = nil
    ) -> PretextLayoutResult {
        let effectiveLineHeight = lineHeight ?? prepared.lineHeight
        guard !prepared.segments.isEmpty else {
            return PretextLayoutResult(lineCount: 1, width: 0, height: effectiveLineHeight, minContentWidth: 0)
        }

        var lineCount = 1
        var lineWidth: CGFloat = 0
        var maxLineWidth: CGFloat = 0
        var minContentWidth: CGFloat = 0
        var lastBreakIndex: Int? = nil

        for (i, seg) in prepared.segments.enumerated() {
            // Track min-content width (widest unbreakable segment)
            if seg.kind == .text {
                if seg.width > minContentWidth {
                    minContentWidth = seg.width
                }
            }

            switch seg.kind {
            case .hardBreak:
                if lineWidth > maxLineWidth { maxLineWidth = lineWidth }
                lineCount += 1
                lineWidth = 0
                lastBreakIndex = nil

            case .space, .tab:
                // Spaces are valid break points; they don't count toward
                // line width when they'd cause overflow (trailing spaces hang).
                lastBreakIndex = i
                lineWidth += seg.width

            case .text:
                let newWidth = lineWidth + seg.width
                if newWidth > maxWidth + lineFitEpsilon && lineWidth > 0 {
                    // This word doesn't fit — break at the last break point
                    if lastBreakIndex != nil {
                        // Break before this word
                        if lineWidth > maxLineWidth { maxLineWidth = lineWidth }
                        lineCount += 1
                        lineWidth = seg.width
                        lastBreakIndex = nil
                    } else if let gWidths = seg.graphemeWidths {
                        // No break point and word has multiple graphemes —
                        // break within word (overflow-wrap: break-word behavior)
                        for gw in gWidths {
                            if lineWidth + gw > maxWidth + lineFitEpsilon && lineWidth > 0 {
                                if lineWidth > maxLineWidth { maxLineWidth = lineWidth }
                                lineCount += 1
                                lineWidth = gw
                            } else {
                                lineWidth += gw
                            }
                        }
                    } else {
                        // Single grapheme wider than maxWidth — forced onto its own line
                        if lineWidth > 0 {
                            if lineWidth > maxLineWidth { maxLineWidth = lineWidth }
                            lineCount += 1
                        }
                        lineWidth = seg.width
                    }
                } else {
                    lineWidth = newWidth
                }
            }
        }

        if lineWidth > maxLineWidth { maxLineWidth = lineWidth }

        return PretextLayoutResult(
            lineCount: lineCount,
            width: ceil(maxLineWidth),
            height: ceil(CGFloat(lineCount) * effectiveLineHeight),
            minContentWidth: ceil(minContentWidth)
        )
    }

    // MARK: - Convenience: Measure + Layout in one call

    /// Prepare and layout in a single call. Use when you don't need to cache
    /// the prepared text for relayout at different widths.
    static func measure(
        text: String,
        font: CTFont,
        letterSpacing: CGFloat = 0,
        maxWidth: CGFloat,
        lineHeight: CGFloat? = nil,
        whiteSpace: CSSWhiteSpace = .normal
    ) -> PretextLayoutResult {
        let prepared = prepare(text: text, font: font, letterSpacing: letterSpacing, whiteSpace: whiteSpace)
        return layout(prepared: prepared, maxWidth: maxWidth, lineHeight: lineHeight)
    }

    /// Returns the min-content width: the width of the widest unbreakable word.
    /// This is the narrowest a container can be without forcing word breaks.
    static func minContentWidth(
        text: String,
        font: CTFont,
        letterSpacing: CGFloat = 0,
        whiteSpace: CSSWhiteSpace = .normal,
        breakAnywhere: Bool = false
    ) -> CGFloat {
        let prepared = prepare(text: text, font: font, letterSpacing: letterSpacing, whiteSpace: whiteSpace)
        var maxWidth: CGFloat = 0
        for seg in prepared.segments where seg.kind == .text {
            if breakAnywhere {
                // CSS Text §5.5: with `overflow-wrap: anywhere` (and
                // `word-break: break-all`) there is a soft wrap opportunity
                // between every pair of typographic character units, so the
                // min-content size is the widest *grapheme cluster*, not the
                // widest word. `break-word` deliberately does NOT come here —
                // it is defined to leave intrinsic sizes alone.
                if let widths = seg.graphemeWidths {
                    for w in widths where w > maxWidth { maxWidth = w }
                } else if seg.width > maxWidth {
                    maxWidth = seg.width
                }
            } else if seg.width > maxWidth {
                maxWidth = seg.width
            }
        }
        return maxWidth
    }

    // MARK: - Text Segmentation

    /// Splits text into segments of words, spaces, and hard breaks.
    /// Uses Unicode word boundaries for correct CJK/Thai segmentation.
    private static func segment(
        text: String,
        whiteSpace: CSSWhiteSpace
    ) -> [(text: String, kind: PretextSegmentKind)] {
        var segments: [(text: String, kind: PretextSegmentKind)] = []

        let collapseWhitespace = (whiteSpace == .normal || whiteSpace == .nowrap)
        var i = text.startIndex
        var currentWord = ""
        var currentSpaces = ""

        while i < text.endIndex {
            let c = text[i]

            if c == "\n" || c == "\r" {
                // Flush current word/spaces
                if !currentWord.isEmpty {
                    segments.append((currentWord, .text))
                    currentWord = ""
                }
                if !currentSpaces.isEmpty {
                    segments.append((currentSpaces, .space))
                    currentSpaces = ""
                }

                if collapseWhitespace {
                    // Collapsed newline acts as a space
                    currentSpaces = " "
                    // Skip consecutive whitespace
                    let next = text.index(after: i)
                    i = next
                    while i < text.endIndex && (text[i] == " " || text[i] == "\t" || text[i] == "\n" || text[i] == "\r") {
                        i = text.index(after: i)
                    }
                    continue
                } else {
                    // pre-wrap: emit hard break
                    segments.append(("\n", .hardBreak))
                    // Handle \r\n as single break
                    if c == "\r" {
                        let next = text.index(after: i)
                        if next < text.endIndex && text[next] == "\n" {
                            i = text.index(after: next)
                            continue
                        }
                    }
                    i = text.index(after: i)
                    continue
                }
            }

            if c == "\t" {
                if !currentWord.isEmpty {
                    segments.append((currentWord, .text))
                    currentWord = ""
                }
                if !currentSpaces.isEmpty {
                    segments.append((currentSpaces, .space))
                    currentSpaces = ""
                }
                if collapseWhitespace {
                    currentSpaces = " "
                } else {
                    segments.append(("\t", .tab))
                }
                i = text.index(after: i)
                continue
            }

            if c == " " || c == "\u{00A0}" {
                if !currentWord.isEmpty {
                    segments.append((currentWord, .text))
                    currentWord = ""
                }
                if collapseWhitespace {
                    // Collapse multiple spaces into one
                    if currentSpaces.isEmpty {
                        currentSpaces = " "
                    }
                } else {
                    currentSpaces.append(c)
                }
                i = text.index(after: i)
                continue
            }

            // CJK character detection — each CJK character is its own segment
            // (allows line breaking between any CJK characters per Unicode rules)
            let scalar = c.unicodeScalars.first!.value
            if isCJK(scalar) {
                if !currentSpaces.isEmpty {
                    segments.append((currentSpaces, .space))
                    currentSpaces = ""
                }
                if !currentWord.isEmpty {
                    segments.append((currentWord, .text))
                    currentWord = ""
                }
                segments.append((String(c), .text))
                i = text.index(after: i)
                continue
            }

            // Regular character — accumulate into current word
            if !currentSpaces.isEmpty {
                segments.append((currentSpaces, .space))
                currentSpaces = ""
            }
            currentWord.append(c)
            // UAX #14 class HY/BA: a hyphen is a soft wrap opportunity *after*
            // it, so `min-content` is two unbreakable pieces (`min-` and
            // `content`) and its min-content width is the width of `content`,
            // not of the whole string (WebKit: 51.1 px, ours was 78).
            if Self.isHyphenBreak(c), currentWord.count > 1 {
                let nextIndex = text.index(after: i)
                if nextIndex < text.endIndex {
                    let next = text[nextIndex]
                    if !next.isNumber && !next.isWhitespace && !Self.isHyphenBreak(next) {
                        segments.append((currentWord, .text))
                        currentWord = ""
                    }
                }
            }
            i = text.index(after: i)
        }

        // Flush remaining
        if !currentWord.isEmpty {
            segments.append((currentWord, .text))
        }
        if !currentSpaces.isEmpty {
            segments.append((currentSpaces, .space))
        }

        return segments
    }

    // MARK: - Segment Measurement

    /// Measures a single text segment using CoreText.
    private static func measureSegment(
        _ text: String,
        font: CTFont,
        letterSpacing: CGFloat
    ) -> CGFloat {
        guard !text.isEmpty else { return 0 }

        let attrs: [NSAttributedString.Key: Any]
        if letterSpacing != 0 {
            attrs = [
                .font: font,
                .kern: letterSpacing
            ]
        } else {
            attrs = [.font: font]
        }
        let attrString = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrString)
        let bounds = CTLineGetBoundsWithOptions(line, [])
        // Unrounded: this feeds *intrinsic* widths (CSS Sizing 3 §4.1), which
        // WebKit keeps at 1/64 px. Ceiling each word made every min-content
        // width up to a pixel too wide (`content` 48 against WebKit's 47.09).
        return bounds.width
    }

    /// The hyphens of UAX #14 that carry a break opportunity *after* them
    /// (class HY for U+002D, class BA for the rest). A break before a hyphen is
    /// never allowed, and the numeric context (`-5`, `3-4`) is excluded by the
    /// caller, which is UAX #14's LB25 in the only form that matters here.
    static func isHyphenBreak(_ c: Character) -> Bool {
        switch c {
        case "-", "\u{2010}", "\u{2012}", "\u{2013}", "\u{00AD}": return true
        default: return false
        }
    }

    // MARK: - CJK Detection

    /// Returns true if the Unicode scalar is a CJK ideograph or related character
    /// that allows line breaking on either side (per Unicode Line Breaking Algorithm).
    private static func isCJK(_ scalar: UInt32) -> Bool {
        // CJK Unified Ideographs
        if scalar >= 0x4E00 && scalar <= 0x9FFF { return true }
        // CJK Unified Ideographs Extension A
        if scalar >= 0x3400 && scalar <= 0x4DBF { return true }
        // CJK Compatibility Ideographs
        if scalar >= 0xF900 && scalar <= 0xFAFF { return true }
        // Hiragana
        if scalar >= 0x3040 && scalar <= 0x309F { return true }
        // Katakana
        if scalar >= 0x30A0 && scalar <= 0x30FF { return true }
        // Hangul Syllables
        if scalar >= 0xAC00 && scalar <= 0xD7AF { return true }
        // CJK Symbols and Punctuation
        if scalar >= 0x3000 && scalar <= 0x303F { return true }
        // Fullwidth Forms
        if scalar >= 0xFF00 && scalar <= 0xFFEF { return true }
        return false
    }
}
