import Foundation
import CoreText
import CoreGraphics
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Inline formatting context (plan §7 item 6)
//
// Builds real line boxes with CTTypesetter for a mixed inline run — text,
// inline elements (`<a>`, `<span>`, `<strong>`), inline-blocks and images —
// and emits ONE FRAGMENT RECT PER INLINE ELEMENT PER LINE in
// `fragmentRects[nodeID]`.
//
// `results[nodeID]` keeps its existing meaning (the union / run rect) so the
// current one-UILabel-per-run rendering is untouched. A renderer that wants
// per-line tap targets for an inline `<a>` reads
// `layoutResult.fragmentRects[node.id]` and adds one transparent
// `UIControl`/gesture view per rect instead of one rect for the whole run.

/// Reserved metrics for an atomic inline-level box (inline-block, `<img>`, …).
nonisolated private final class AtomicInlineBox {
    let width: CGFloat
    let ascent: CGFloat
    let descent: CGFloat
    init(width: CGFloat, ascent: CGFloat, descent: CGFloat) {
        self.width = width
        self.ascent = ascent
        self.descent = descent
    }
}

extension CSSLayoutEngine {
    /// A zero-glyph, `width`-wide run (an inline box's horizontal edge) for the intrinsic-width measurers — the spacer
    /// the inline formatting context puts on its lines. `edge` is `inlineEdgeStart` for a start (left) edge,
    /// `inlineEdgeEnd` otherwise.
    static func inlineEdgeSpacer(_ width: CGFloat, edge: Int = inlineEdgeEnd) -> NSAttributedString {
        let info = AtomicInlineBox(width: width, ascent: 0, descent: 0)
        var callbacks = atomicBoxCallbacks
        guard let delegate = CTRunDelegateCreate(&callbacks, Unmanaged.passRetained(info).toOpaque()) else {
            return NSAttributedString(string: "")
        }
        return NSAttributedString(string: "\u{FFFC}",
                                  attributes: [kCTRunDelegateAttributeName as NSAttributedString.Key: delegate,
                                               inlineEdgeKey: edge])
    }

    /// An atomic inline's placeholder for the measurers: U+FFFC with a
    /// `width`-wide run delegate and no edge mark (UAX #14 CB).
    static func inlineAtomicSpacer(_ width: CGFloat) -> NSAttributedString {
        let info = AtomicInlineBox(width: width, ascent: 0, descent: 0)
        var callbacks = atomicBoxCallbacks
        guard let delegate = CTRunDelegateCreate(&callbacks, Unmanaged.passRetained(info).toOpaque()) else {
            return NSAttributedString(string: "")
        }
        return NSAttributedString(string: "\u{FFFC}",
                                  attributes: [kCTRunDelegateAttributeName as NSAttributedString.Key: delegate])
    }

    // MARK: - Shaping per text node

    /// The zero-width run delegate every shaping break shares (immutable).
    private static let shapingBreakDelegate: CTRunDelegate? = {
        var callbacks = atomicBoxCallbacks
        let info = AtomicInlineBox(width: 0, ascent: 0, descent: 0)
        return CTRunDelegateCreate(&callbacks, Unmanaged.passRetained(info).toOpaque())
    }()

    /// Ends the shaping of the text before the end of `text`: call it before
    /// appending a text node's characters to a run string. WebKit shapes each
    /// text node's run on its own (one `TextRun` per `InlineTextBox` of a
    /// `RenderText`, `ComplexTextController`): no kerning pair, ligature or
    /// contextual form spans a text-node boundary, even between identical
    /// styles (`AV<span>AV</span>` at 30 px Helvetica is 2.2 px wider than
    /// `AVAV`; `f<b>i</b>` has no fi ligature). CoreText shapes across every
    /// attribute change, U+FEFF and U+200B; a **run delegate** is the one
    /// thing it does not shape across, so the boundary gets a zero-width
    /// delegate — on the inline-box marker already there (U+FEFF/U+200B), or on
    /// a new one: U+200B after white space (the opportunity stays visible to
    /// CoreText, as for the inline-box marker), U+FEFF otherwise. Both are
    /// zero-width markers everywhere in the IFC (`isZeroWidthMarker`) and their
    /// own grapheme cluster, so the font fallback of the neighbours does not
    /// change (unlike U+200C/U+034F, which join the previous cluster). Nothing
    /// is added after a forced break or a U+FFFC (edge spacers and atomic boxes
    /// are delegates already). Used by the IFC, the measurers' text
    /// (`collectSingleNodeText`) and the pure-text painter, so layout and paint
    /// see the same runs; line breaking still reads the whole string.
    @inline(never)
    static func appendShapingBreak(_ text: NSMutableAttributedString,
                                   attributes: [NSAttributedString.Key: Any]) {
        let n = text.length
        guard n > 0, let delegate = shapingBreakDelegate else { return }
        let key = kCTRunDelegateAttributeName as NSAttributedString.Key
        let last = text.mutableString.character(at: n - 1)
        switch last {
        case 0x0A, 0xFFFC:
            return
        case 0xFEFF, 0x200B:
            if text.attribute(key, at: n - 1, effectiveRange: nil) == nil {
                text.addAttribute(key, value: delegate, range: NSRange(location: n - 1, length: 1))
            }
            return
        default:
            break
        }
        // A marker's attributes: the font (line box) but no spacing — CoreText
        // gives a marker's `.kern` as advance (see `markerAttributes`).
        var attrs = attributes
        attrs.removeValue(forKey: .kern)
        attrs.removeValue(forKey: NSAttributedString.Key(kCTTrackingAttributeName as String))
        attrs.removeValue(forKey: CoreTextMeasurer.wordSpacingAttribute)
        attrs[key] = delegate
        let afterSpace = last == 0x20 || last == 0x09
        text.append(NSAttributedString(string: afterSpace ? "\u{200B}" : inlineBoxMarkerString, attributes: attrs))
    }

    // MARK: - Inline box edges and soft wrap opportunities

    /// Marks an edge spacer (an inline box's horizontal margin+border+padding,
    /// U+FFFC with a run delegate) as opposed to an atomic inline's U+FFFC.
    static let inlineEdgeKey = NSAttributedString.Key("rnInlineEdge")
    static let inlineEdgeStart = 1
    static let inlineEdgeEnd = 2

    /// The run's text with its edge spacers taken out, for UAX #14. Css Text 3 §5.1: an inline box boundary is
    /// transparent to line breaking — the opportunity is decided by the characters on either side of it — and a break
    /// at a boundary puts the start edge (padding/border/margin) on the next line and leaves the end edge on the line
    /// it ends (CSS 2.2 §9.4.2, §10.3.1: an inline box split over lines has its start edge on the first fragment). The
    /// spacers are U+FFFC, which `isBreakOpportunity` treats as an atomic inline (UAX #14 CB, a break on both sides),
    /// so on a reference article `a <code>switch</code>` left code's 5 px start edge at the end of one line and its
    /// text on the next.
    nonisolated final class InlineBreakView {
        let stripped: NSString
        /// Index into `stripped` of each index of the original text (and its end).
        let mapped: [Int]
        /// `inlineEdgeStart` / `inlineEdgeEnd` / 0 per index of the original text.
        let edge: [UInt8]
        init(stripped: NSString, mapped: [Int], edge: [UInt8]) {
            self.stripped = stripped
            self.mapped = mapped
            self.edge = edge
        }
    }

    /// nil when `text` holds no edge spacer (then `isBreakOpportunity` on the
    /// text itself is the rule).
    @inline(never)
    static func inlineBreakView(_ text: NSAttributedString) -> InlineBreakView? {
        let n = text.length
        guard n > 0 else { return nil }
        var edge = [UInt8](repeating: 0, count: n)
        var any = false
        text.enumerateAttribute(inlineEdgeKey, in: NSRange(location: 0, length: n)) { value, range, _ in
            guard let v = value as? Int, v != 0 else { return }
            any = true
            for i in range.location..<(range.location + range.length) { edge[i] = UInt8(v) }
        }
        guard any else { return nil }
        let chars = text.string as NSString
        let stripped = NSMutableString(capacity: n)
        var mapped = [Int](repeating: 0, count: n + 1)
        var k = 0
        var buffer = [unichar](repeating: 0, count: 1)
        for i in 0..<n {
            mapped[i] = k
            guard edge[i] == 0 else { continue }
            buffer[0] = chars.character(at: i)
            stripped.append(String(utf16CodeUnits: buffer, count: 1))
            k += 1
        }
        mapped[n] = k
        return InlineBreakView(stripped: stripped, mapped: mapped, edge: edge)
    }

    /// `isBreakOpportunity` with inline box edges transparent: never after a
    /// start edge or before an end edge; elsewhere the characters around the
    /// edges decide.
    static func isBreakOpportunity(in chars: NSString, view: InlineBreakView?, at index: Int,
                                   keepAll: Bool = false) -> Bool {
        guard let view, index > 0, index < chars.length, index < view.edge.count else {
            return isBreakOpportunity(in: chars, at: index, keepAll: keepAll)
        }
        if view.edge[index] == UInt8(inlineEdgeEnd) { return false }
        // A start edge followed only by inline-box markers (`<code><code><span>x`).
        var p = index - 1
        while p > 0, view.edge[p] == 0, chars.character(at: p) == inlineBoxMarker { p -= 1 }
        if view.edge[p] == UInt8(inlineEdgeStart) { return false }
        let m = view.mapped[index]
        guard m > 0, m < view.stripped.length else { return false }
        return isBreakOpportunity(in: view.stripped, at: m, keepAll: keepAll)
    }
}

private let atomicBoxCallbacks: CTRunDelegateCallbacks = {
    var callbacks = CTRunDelegateCallbacks(
        version: kCTRunDelegateCurrentVersion,
        dealloc: { pointer in
            Unmanaged<AtomicInlineBox>.fromOpaque(pointer).release()
        },
        getAscent: { pointer in
            Unmanaged<AtomicInlineBox>.fromOpaque(pointer).takeUnretainedValue().ascent
        },
        getDescent: { pointer in
            Unmanaged<AtomicInlineBox>.fromOpaque(pointer).takeUnretainedValue().descent
        },
        getWidth: { pointer in
            Unmanaged<AtomicInlineBox>.fromOpaque(pointer).takeUnretainedValue().width
        }
    )
    return callbacks
}()

extension CSSLayoutEngine {

    struct InlineAtomic {
        let node: HNode
        let style: ResolvedStyle
        let size: CGSize          // margin box
        var index: Int            // character index of its U+FFFC placeholder
        let verticalAlign: CSSVerticalAlign
        /// Distance from the box's margin-box top to the line's baseline, and
        /// the part of the box that hangs below it. The line-box height union
        /// and the placement pass must agree on these or the box is painted off
        /// the line it was measured on.
        let ascent: CGFloat
        let descent: CGFloat
        /// CSS 2.2 §10.8.1: raise of the box's baseline above its alignment root's baseline, and that root (-1 = the
        /// line's baseline group, else an index into the run's top/bottom subtrees).
        var shift: CGFloat = 0
        var alignRoot: Int = -1
    }

    /// A member of an inline run and the character range it owns.
    struct InlineEntry {
        let node: HNode
        var start: Int
        var end: Int
        let isElement: Bool
        /// Horizontal border+padding reserved at the start/end of the box.
        let leadIn: CGFloat
        let leadOut: CGFloat
        /// Vertical border+padding of the inline box.
        let padTop: CGFloat
        let padBottom: CGFloat
        /// Half-leading-free content area of the box's own font.
        let ascent: CGFloat
        let descent: CGFloat
        /// The box's *used* `line-height`. CSS 2.1 §10.8.1: the inline box's
        /// contribution to the line box is its content area grown (or shrunk) by
        /// half-leading on each side, NOT its raw font ascent+descent. Without
        /// this a `line-height: 1` 16 px span inside an 8 px block produced a
        /// 20 px line box where WebKit produces 16.
        let usedLineHeight: CGFloat
        /// Atomic boxes (inline-block, replaced) contribute their margin box, not
        /// their font metrics; their entry must be skipped by the height union.
        let isAtomicBox: Bool
        /// §10.8.1 raise / alignment root, as for `InlineAtomic`.
        var shift: CGFloat = 0
        var alignRoot: Int = -1
        /// CSS 2.2 §10.3.1 / §8.3: horizontal margins of a non-replaced inline.
        /// They are part of `leadIn`/`leadOut` (the line advances by them at the
        /// box's first/last fragment) but lie outside its border box.
        var marginIn: CGFloat = 0
        var marginOut: CGFloat = 0
    }

    /// Half-leading-adjusted (ascent, descent) of an inline box.
    ///
    /// WebKit's `RenderBoxModelObject::baselinePosition()` is `LayoutUnit(ascent + (lineHeight - (ascent + descent)) /
    /// 2).toInt()`: the baseline of an inline box sits on a **whole pixel**, and everything left of the used
    /// line-height becomes the descent. Splitting the half-leading in floating point on both sides let two inline boxes
    /// with different fonts but the same `line-height` contribute an ascent and a descent that together exceed that
    /// line-height, which made every mixed-font line box up to 1 px too tall (CSSLayoutTest 270: a 14pt `<td>` measured
    /// 20.2 against WebKit's 19.0) and shifted a `<button>`'s label on RendererReactTest. NOTE (Wave 13): truncating
    /// the descent as well — WebKit's `InlineFlowBox::computeLogicalBoxHeights` carries `int& maxAscent, int&
    /// maxDescent` — was tried and changed **nothing** measurable (CSSLayoutTest, a table-layout site and a product
    /// site all byte-identical), so a table-layout site's 38-vs-36 px two-line rows do not come through this function.
    /// See the Wave 13 "still open" note before spending time here again.
    static func inlineBoxExtent(ascent: CGFloat, descent: CGFloat, lineHeight: CGFloat) -> (CGFloat, CGFloat) {
        // WebKit (`RootInlineBox::ascentAndDescentForBox`) carries both halves in
        // `int`s and derives the *descent from the already-truncated ascent*:
        //     ascent  = int(baselinePosition)            // half-leading applied
        //     descent = int(lineHeight - ascent)
        // so the two halves need not add back up to `line-height`. Keeping the
        // descent fractional made every line box with a fractional `line-height`
        // up to a pixel too tall — `line-height: 1` on an 11 pt box
        // (CSSLayoutTest 346) was 14.67 against WebKit's 14, three lines 44 vs 42.
        let baseline = (ascent + (lineHeight - (ascent + descent)) / 2).rounded(.down)
        return (baseline, (lineHeight - baseline).rounded(.towardZero))
    }

    // MARK: - Soft wrap opportunities (UAX #14, as CSS Text §5.1 uses it)

    /// The zero-width marker that opens a non-replaced inline box (and records where a float was met) when the
    /// character before it is not white space: U+FEFF, UAX #14 class WJ.
    ///
    /// WJ forbids a break on either side, so CoreText never breaks on an
    /// element boundary by itself; that used to *destroy* every opportunity
    /// that sat on one (`aaaa-<span>bbbb`, `aaaa&shy;<span>`, `中文中<span>文`,
    /// `aaaaaaa&#8203;<span>` refused to wrap where the same text without the
    /// span did). The opportunities are therefore computed here, over the
    /// run's text with the marker transparent (`isBreakOpportunity`), and a
    /// boundary opportunity CoreText could not see is taken back in
    /// `layoutInlineFormattingContext` when the text up to it still fits.
    /// (U+034F CGJ, class CM, lets CoreText see them, but on iOS it changes the
    /// font fallback of the grapheme cluster it joins: an ideograph followed by
    /// it measured 16 px instead of 10.)
    static let inlineBoxMarker: unichar = 0xFEFF
    static let inlineBoxMarkerString = "\u{FEFF}"

    /// `white-space` values whose spaces are preserved (not collapsed), CSS Text 3 §3.
    @inline(__always) static func preservesSpaces(_ ws: CSSWhiteSpace) -> Bool {
        !(ws == .normal || ws == .nowrap || ws == .preLine)
    }

    @inline(__always) static func isZeroWidthMarker(_ ch: unichar) -> Bool {
        ch == 0x034F || ch == 0xFEFF || ch == 0x200B
    }

    /// True when a line may legally break *before* `index`, i.e. `index` is a soft
    /// wrap opportunity. This is the subset of UAX #14 that CoreText and WebKit
    /// agree on for Latin text plus the zero-width markers this file injects:
    /// after any collapsible space, after U+200B (ZWSP), after a hyphen, dash or
    /// soft hyphen, around an atomic inline, and around CJK/Hangul ideographs
    /// (not with `word-break: keep-all`). The opening marker of an inline box
    /// (`inlineBoxMarker`, class CM) is transparent: it belongs to the character
    /// before it, so the opportunity is computed over the run's text *across*
    /// element boundaries.
    static func isBreakOpportunity(in chars: NSString, at index: Int, keepAll: Bool = false) -> Bool {
        guard index > 0, index < chars.length else { return index == 0 || index == chars.length }
        let next = chars.character(at: index)
        // The marker is transparent and belongs to the character before it:
        // a line never starts with it, and the opportunity is decided by the
        // real characters on either side.
        if next == inlineBoxMarker { return false }
        var p = index - 1
        var prev = chars.character(at: p)
        while prev == inlineBoxMarker, p > 0 { p -= 1; prev = chars.character(at: p) }
        if prev == inlineBoxMarker { return false }
        if prev == 0x20 || prev == 0x09 || prev == 0x0A || prev == 0x200B { return true }
        // An atomic inline-level box (`inline-block`, a replaced element) is
        // U+FFFC here, and UAX #14 class CB allows a break on both sides of it —
        // which is why `<span style="inline-block">` x3 with no white space
        // between them still wraps in WebKit (CSSLayoutTest 6 and 267).
        if prev == 0xFFFC || next == 0xFFFC { return true }
        // Break AFTER a hyphen, dash or soft hyphen (UAX #14 HY/BA), but not before one. Before a digit only when the
        // hyphen follows a letter: LB25's HY × NU is for a numeric hyphen ("1-2", a leading minus), and WebKit does
        // break "aaaa-|1234".
        if prev == 0x2D || prev == 0x2010 || prev == 0x2012 || prev == 0x2013
            || prev == 0x2014 || prev == 0xAD {
            guard next >= 0x30 && next <= 0x39 else { return true }
            var q = p - 1
            while q >= 0, chars.character(at: q) == inlineBoxMarker { q -= 1 }
            guard q >= 0 else { return false }
            let before = chars.character(at: q)
            if before >= 0x30 && before <= 0x39 { return false }
            if before == 0x20 || before == 0x09 || before == 0x0A || before == 0x200B { return false }
            return true
        }
        if isIdeographic(prev) || isIdeographic(next) { return !keepAll }
        // UAX #14 LB30/LB31: an opening bracket (OP) may start a line after closing/infix punctuation (IS `.` `,` `:`
        // `;`, CL/CP `)` `]` `}`, EX `!` `?`) and after `\` — WebKit breaks `Mac OS 9.<sup>[117]` and `is: \(result)`
        // (also `\(12)`: its ICU does not apply LB25 there) before the bracket. Letters and digits stay glued to it
        // (LB30 `AL|NU × OP`: `foo(`).
        if next == 0x28 || next == 0x5B || next == 0x7B {
            switch prev {
            case 0x2E, 0x2C, 0x3A, 0x3B, 0x29, 0x5D, 0x7D, 0x21, 0x3F, 0x5C: return true
            default: return false
            }
        }
        return false
    }

    /// The first soft wrap opportunity strictly after `from`, or nil when the rest
    /// of the paragraph is one unbreakable token.
    static func nextBreakOpportunity(in chars: NSString, after from: Int,
                                     allowed: ((Int) -> Bool)? = nil) -> Int? {
        var i = max(0, from) + 1
        while i < chars.length {
            if allowed?(i) ?? isBreakOpportunity(in: chars, at: i) { return i }
            i += 1
        }
        return nil
    }

    /// The **last** soft wrap opportunity at or before `limit` and strictly after
    /// `from`, or nil when everything from `from` to `limit` is one unbreakable
    /// token. This is what CSS Text §5.5 means by "otherwise-acceptable break
    /// points in the line": a break inside a word is a last resort, so a line
    /// that still holds a real opportunity must use that one and let the word
    /// move down whole.
    static func lastBreakOpportunity(in chars: NSString, before limit: Int, after from: Int,
                                     allowed: ((Int) -> Bool)? = nil) -> Int? {
        var i = min(limit, chars.length)
        while i > from + 1 {
            if allowed?(i) ?? isBreakOpportunity(in: chars, at: i) { return i }
            i -= 1
        }
        return nil
    }

    static func isIdeographic(_ ch: unichar) -> Bool {
        // CJK Unified Ideographs, Hiragana/Katakana, Hangul syllables, CJK
        // punctuation — everything CSS Text treats as breakable between glyphs.
        return (ch >= 0x2E80 && ch <= 0x9FFF)
            || (ch >= 0xAC00 && ch <= 0xD7AF)
            || (ch >= 0xF900 && ch <= 0xFAFF)
            || (ch >= 0xFF00 && ch <= 0xFF9F)
    }

    /// Distance from an atomic inline-level box's margin-box top to the baseline
    /// it sits on (CSS 2.1 §10.8.1). It is the baseline of the box's *last* line
    /// box, except for a replaced element or a box whose `overflow` is not
    /// `visible`, where it is the bottom margin edge.
    ///
    /// `layoutInlineBlock` has just laid the box out at a zero origin, so every
    /// rect in `results` for the subtree is already measured from that same
    /// margin-box top.
    func atomicBaselineOffset(_ node: HNode, style: ResolvedStyle, size: CGSize,
                              availableWidth: CGFloat) -> CGFloat {
        let bottomEdge = size.height
        let tag = node.tagName ?? ""

        // Form controls first: their baseline does not come from a text node in
        // the DOM, and two of them have a baseline even at `font-size: 0`.
        if tag == "input" || tag == "select" {
            let type = tag == "input" ? (node.attributes["type"] ?? "text").lowercased() : ""
            if type == "checkbox" || type == "radio" {
                // WebKit iOS sits a checkbox/radio's *border box* bottom 2 px below the baseline
                // (`RenderTheme::baselinePosition`: margin top + height, minus 2), so its 3 px bottom margin hangs
                // below too: a line holding one is 22 px, not 24 (with margin 0 a 16 px line, cases 311/312). With
                // `appearance: none` it is an empty inline-block: the bottom margin edge (u47).
                if style.appearanceNone { return bottomEdge }
                let marginBottom = resolveBoxModel(style: style, availableWidth: max(0, availableWidth)).marginBottom
                return max(0, bottomEdge - marginBottom - 2)
            }
            if type == "hidden" || type == "image" {
                return bottomEdge
            }
            // WebKit iOS's theme baselines (13-21, 13-20, measured at 6-20 px fonts): a range sits on its border-box
            // bottom, a colour well 2 px above its content-box bottom, a date/time field (an empty inline-flex) on its
            // middle, and a push button without a label on its content-box bottom.
            let themeBox = resolveBoxModel(style: style, availableWidth: max(0, availableWidth))
            let contentBottom = bottomEdge - themeBox.marginBottom - themeBox.borderBottom - themeBox.paddingBottom
            if type == "range" { return max(0, bottomEdge - themeBox.marginBottom) }
            if type == "color" { return clampBaseline(contentBottom - 2, height: bottomEdge) }
            if StyleResolver.uaDateFieldInputTypes.contains(type), !style.appearanceNone,
               (node.attributes["value"] ?? "").isEmpty {   // with a value: its text baseline (below)
                return clampBaseline(themeBox.marginTop
                    + (bottomEdge - themeBox.marginTop - themeBox.marginBottom) / 2, height: bottomEdge)
            }
            if StyleResolver.uaPushButtonInputTypes.contains(type),
               (node.attributes["value"] ?? (type == "button" ? "" : "x")).isEmpty {
                // Whole pixels, like an empty `<button>` (below; probe lay2-btn k16).
                return clampBaseline(contentBottom.rounded(), height: bottomEdge)
            }
            if let measurer = textMeasurer as? CoreTextMeasurer {
                let box = themeBox
                let contentTop = box.marginTop + box.borderTop + box.paddingTop
                let contentHeight = max(0, size.height - contentTop
                    - box.paddingBottom - box.borderBottom - box.marginBottom)
                // WebKit centres the control's inner text block in its content
                // box, so the baseline is that block's baseline — the middle of
                // the box when the block has no height at all (`font-size: 0`,
                // case 285, where the control used to baseline at the top).
                let fontSize = style.fontSize ?? 16
                guard fontSize > 0 else {
                    return clampBaseline(contentTop + contentHeight / 2, height: bottomEdge)
                }
                let ascent = measurer.firstLineAscent(boxedStyle: styleMap[node.id])
                guard ascent > 0 else { return bottomEdge }
                let innerHeight = style.lineHeight
                    ?? CoreTextMeasurer.normalLineHeight(measurer.buildFont(
                        fontFamily: style.fontFamily, fontWeight: style.fontWeight,
                        fontStyle: style.fontStyle, size: fontSize))
                // (The centring offset is whole pixels: u22 submit at 20 px.)
                let innerTop = contentTop + max(0, ((contentHeight - innerHeight) / 2).rounded(.down))
                return clampBaseline(innerTop + ascent, height: bottomEdge)
            }
            return bottomEdge
        }

        // A `font-size: 0` box has no text baseline at all (and UIFont silently
        // clamps 0 to a default size, so asking CoreText produces a baseline
        // that is larger than the whole box — CSSLayoutTest 266/267/284).
        guard (style.fontSize ?? 16) > 0 else { return bottomEdge }
        // A scroll container has no usable baseline (CSS 2.1 §10.8.1 note) — the rule is inline-block's: an
        // `inline-flex`/`inline-grid` keeps its first item's baseline (Flexbox §8.5, Grid §9.1).
        if style.computedOverflowY != .visible,
           style.display != .inlineFlex, style.display != .inlineGrid { return bottomEdge }
        // Replaced content has no text baseline of its own; `<textarea>` is a
        // scroll container in every browser's UA sheet.
        if CSSLayoutEngine.nonBaselineReplacedTags.contains(tag) { return bottomEdge }
        guard let measurer = textMeasurer as? CoreTextMeasurer else { return bottomEdge }

        let box = resolveBoxModel(style: style, availableWidth: max(0, availableWidth))
        let contentTop = box.marginTop + box.borderTop + box.paddingTop

        // A form control keeps its value in an attribute, so there is no text
        // node to measure: its single line box starts at the content top.
        if tag == "button" {
            // The button's content is centred in its content box after layout (`centreButtonContents`), so the baseline
            // moves with it; without a line box WebKit synthesizes it from the last in-flow child's bottom, else the
            // content-box bottom (an empty button: u40, a 23 px line).
            let centring = buttonContentCentringOffset(node, box: box, size: size)
            if let owner = lastInlineTextOwner(node) {
                guard let b = lastLineBaseline(owner: owner, node: node, contentTop: contentTop,
                                               measurer: measurer) else { return bottomEdge }
                return clampBaseline(b + centring, height: bottomEdge)
            }
            if let childBottom = buttonLastChildBottom(node, box: box) {
                return clampBaseline(childBottom + centring, height: bottomEdge)
            }
            // No rendered child (no inner block): the content-box bottom, in whole pixels — a 30 px empty button (54.5
            // tall) sits on 54, not 53.5 (probe lay2-btn k3/k15: its line is 58, not 57.5).
            return clampBaseline((bottomEdge - box.marginBottom - box.borderBottom - box.paddingBottom).rounded(),
                                 height: bottomEdge)
        }

        // `inline-flex` / `inline-grid`: the first item's baseline.
        if style.display == .inlineFlex || style.display == .inlineGrid {
            let boxTop = (results[node.id]?.minY ?? box.marginTop) - box.marginTop
            if let b = firstBaselineOfAtomicContainer(node, style: style, boxTop: boxTop) {
                return clampBaseline(b, height: bottomEdge)
            }
            return bottomEdge
        }
        // `inline-table`: its first row's baseline, recorded by `layoutTable` from the border-box top (CSS 2.2 §17.5.3
        // / §10.8.1).
        if style.display == .inlineTable {
            if let b = tableBaselines[node.id] { return clampBaseline(box.marginTop + b, height: bottomEdge) }
            return bottomEdge
        }
        // The baseline of the LAST line box in normal flow: the last text or atomic inline in document order, looked up
        // in the line baselines the IFC recorded for it. Only a run the IFC did not lay out (pure text) falls back to
        // the estimate.
        guard let owner = lastLineParticipant(node) else { return bottomEdge }
        // The last in-flow box is a flex/grid container: its first baseline (WebKit,
        // `RenderFlexibleBox`/`RenderGrid` in `inlineBlockBaseline`; Flexbox §8.5).
        if let ownerStyle = styleMap[owner.id]?.style,
           ownerStyle.display == .flex || ownerStyle.display == .grid {
            let boxTop = (results[node.id]?.minY ?? box.marginTop) - box.marginTop
            guard let b = firstBaselineOfBlockLevelContainer(owner, style: ownerStyle) else { return bottomEdge }
            return clampBaseline(b - boxTop, height: bottomEdge)
        }
        // WebKit `RenderBlockFlow::inlineBlockBaseline` floors the last line's baseline to a whole pixel from the
        // border-box top (`floorToInt`): a bootstrap `.badge` (padding .25em at 6.75 px = 1.6875) sits on 6, not 6.6875
        // — a page's live badges were 0.3-0.7 px high.
        func floored(_ v: CGFloat) -> CGFloat { box.marginTop + (v - box.marginTop).rounded(.down) }
        if let off = inlineLineBaselines[owner.id],
           let frag = fragmentRects[owner.id]?.last {
            let boxTop = (results[node.id]?.minY ?? box.marginTop) - box.marginTop
            return clampBaseline(floored(frag.minY + off - boxTop), height: bottomEdge)
        }
        guard owner.nodeType == .text,
              let b = lastLineBaseline(owner: owner, node: node, contentTop: contentTop,
                                       measurer: measurer) else { return bottomEdge }
        return clampBaseline(floored(b), height: bottomEdge)
    }

    /// The last box in document order that sits on a line box of `node`'s own
    /// inline formatting (a non-white-space text node or an atomic inline),
    /// descending into in-flow blocks but not into atomic inlines, floats or
    /// out-of-flow boxes, whose line boxes are not `node`'s.
    private func lastLineParticipant(_ node: HNode) -> HNode? {
        var found: HNode?
        var stack: [HNode] = Array(PseudoElementStore.shared.flowChildren(of: node).reversed())
        var guardCount = 0
        while let current = stack.popLast() {
            guardCount += 1
            if guardCount > 4000 { break }
            switch current.nodeType {
            case .text:
                if let t = current.textContent, !isHTMLWhitespaceOnly(t) { found = current }
            case .element:
                guard let tag = current.tagName, !CSSLayoutEngine.skipTags.contains(tag), tag != "br",
                      let boxed = styleMap[current.id] else { continue }
                if boxed.style.display == .none || boxed.style.isFloatingBox
                    || boxed.style.position == .absolute || boxed.style.position == .fixed { continue }
                // A ruby annotation is not on the line.
                if isRubyAnnotationBox(current) { continue }
                if boxed.style.display.isAtomicInlineLevel || CSSLayoutEngine.replacedElements.contains(tag) {
                    found = current
                    continue
                }
                // A block-level flex/grid container has no line boxes of `node`'s: it
                // stands for its own baseline (its items are blockified, never atomic
                // inlines on a line — atomicBaselineOffset asks it for its first baseline).
                if boxed.style.display == .flex || boxed.style.display == .grid {
                    found = current
                    continue
                }
                // WebKit `RenderTable::inlineBlockBaseline`: a block-level table is skipped when an inline-block looks
                // for its baseline (a third-party widget's "I am human" label, an inline-block holding a table, sat 32
                // px low). A/B `HYDRADOM_INLINE_BLOCK_TABLE_BASELINE_LEGACY=1`.
                if !Self.inlineBlockTableBaselineLegacy, tableBoxDisplay(boxed.style) == .table { continue }
                for child in PseudoElementStore.shared.flowChildren(of: current).reversed() {
                    stack.append(child)
                }
            default:
                continue
            }
        }
        return found
    }

    /// The baseline can never leave the box: CSS puts the last line box inside the content box, so anything outside
    /// `0...height` means the measurement failed and the bottom margin edge is the safe answer. For the inline
    /// formatter's walk: bit 0
    /// = the box's start edge is on this part, bit 1 = its end edge, bit 2 = it
    /// is one part of a split box (walk `splitInlineParts[id].children` only).
    /// Out of line: one byte in the recursive walk's Debug frame.
    @inline(never)
    func splitInlinePartEdges(_ id: UUID) -> UInt8 {
        guard let part = splitInlineParts[id] else { return 3 }
        return (part.first ? 1 : 0) | (part.last ? 2 : 0) | 4
    }

    nonisolated static let inlineBlockTableBaselineLegacy =
        ProcessInfo.processInfo.environment["HYDRADOM_INLINE_BLOCK_TABLE_BASELINE_LEGACY"] == "1"

    private func clampBaseline(_ value: CGFloat, height: CGFloat) -> CGFloat {
        value.isFinite ? min(max(0, value), height) : height
    }

    /// The element whose style governs the last text run inside `node`.
    private func lastInlineTextOwner(_ node: HNode) -> HNode? {
        var found: HNode?
        var stack: [HNode] = [node]
        var guardCount = 0
        while let current = stack.popLast() {
            guardCount += 1
            if guardCount > 4000 { break }
            if current.nodeType == .text,
               let t = current.textContent, !isHTMLWhitespaceOnly(t) {
                found = current
                continue
            }
            if current.nodeType == .element, let tag = current.tagName,
               CSSLayoutEngine.skipTags.contains(tag) { continue }
            for child in current.flatTreeChildren { stack.append(child) }
        }
        return found
    }

    private func lastLineBaseline(owner: HNode, node: HNode, contentTop: CGFloat,
                                  measurer: CoreTextMeasurer) -> CGFloat? {
        let boxed = owner.parent.flatMap { styleMap[$0.id] } ?? styleMap[node.id]
        let ascent = measurer.firstLineAscent(boxedStyle: boxed)
        guard ascent > 0 else { return nil }
        var lineTop = contentTop
        if let rect = results[owner.id], rect.height > 0 {
            let lineHeight = boxed?.style.lineHeight
                ?? CoreTextMeasurer.normalLineHeight(measurer.buildFont(
                        fontFamily: boxed?.style.fontFamily,
                        fontWeight: boxed?.style.fontWeight,
                        fontStyle: boxed?.style.fontStyle,
                        size: max(0.01, boxed?.style.fontSize ?? 16)))
            // `rect` is in layout coordinates, `contentTop` from the margin-box top: take the box's own top out (0 when
            // it was laid out at the origin).
            let marginTop = styleMap[node.id].map { $0.style.marginAutoTop ? 0 : $0.style.margin.top } ?? 0
            let boxTop = (results[node.id]?.minY).map { $0 - marginTop } ?? 0
            lineTop = max(contentTop, rect.maxY - boxTop - lineHeight)
        }
        return lineTop + ascent
    }

    /// True when the run needs the full inline formatting context (it has
    /// atomic boxes or inline elements that deserve their own fragment rects).
    func inlineRunNeedsIFC(_ nodes: [HNode]) -> Bool {
        for node in nodes where node.nodeType == .element {
            guard let tag = node.tagName, !CSSLayoutEngine.skipTags.contains(tag) else { continue }
            return true
        }
        return false
    }

    /// True when a run of plain text uses a rule only the inline formatting
    /// context implements, so it must not take `layoutPureTextInlineRun`.
    ///
    /// The pure-text path exists for speed: it measures the run with one
    /// framesetter call and paints it by re-breaking the same string
    /// (`InlineTextPainter.pureTextPieces`), which knows `left`/`center`/`right`
    /// and nothing else. It has no line boxes, so it cannot apply
    ///   * `text-indent` (Text 3 §7.1, incl. `hanging`/`each-line`) — the first
    ///     line is narrower, which changes the breaks and the line count;
    ///   * `text-align: justify` (§6.4, expansion at word separators only) and
    ///     `text-align-last` (§6.3);
    ///   * `direction: rtl` / `unicode-bidi` (Writing Modes 3 §2), or a paragraph
    ///     whose first strong character is right-to-left: CoreText's natural
    ///     direction would make it an RTL paragraph, while CSS takes the base
    ///     direction from the block's `direction`.
    /// Such a run goes through `layoutInlineFormattingContext`, whose line
    /// boxes, fragments and paint follow those rules (`lineIndent`/
    /// `textIndentPlacement`, `placeLine`, `physicalLineAlign`,
    /// `makeBidiTypesetter`). The run's nodes are text children of
    /// `parentNode` (any element makes `inlineRunNeedsIFC` true), so the block's
    /// own style is the only one that matters.
    @inline(never)
    func pureTextRunNeedsIFC(_ nodes: [HNode], parentNode: HNode) -> Bool {
        guard let boxed = styleMap[parentNode.id] else { return false }
        if boxed.style.lineClamp != nil { return true }   // the clamp needs line boxes
        if boxed.style.textIndent != 0 { return true }
        if let p = boxed.style.textIndentPercent, p != 0 { return true }
        if boxed.style.textAlign == .justify || boxed.style.textAlignLast != nil { return true }
        if boxed.style.direction == .rtl || boxed.style.unicodeBidi != .normal { return true }
        for node in nodes where node.nodeType == .text {
            guard let t = node.textContent else { continue }
            for c in t.utf16 where c >= 0x0590 {
                if (c <= 0x08FF) || (c >= 0xFB1D && c <= 0xFDFF) || (c >= 0xFE70 && c <= 0xFEFC)
                    || c == 0x200F || c == 0x202B || c == 0x202E || c == 0x2067 { return true }
            }
            // fallback fonts size `normal` line boxes per line.
            if boxed.style.lineHeight == nil, CoreTextMeasurer.needsFallbackFont(t, style: boxed.style) { return true }
        }
        return false
    }

    /// Lay out a mixed inline run as line boxes.
    /// Returns the size consumed by the run.
    func layoutInlineFormattingContext(
        _ nodes: [HNode],
        availableWidth: CGFloat,
        origin: CGPoint,
        parentNode: HNode,
        depth: Int
    ) -> CGSize {
        guard depth < maxDepth else { return .zero }
        guard let measurer = textMeasurer as? CoreTextMeasurer else {
            return layoutPureTextInlineRun(nodes, availableWidth: availableWidth, origin: origin)
        }
        // Out-of-flow boxes queued from here on were met in this run.
        let absQueueStart = deferredAbsolutes.count
        let parentStyle = styleMap[parentNode.id]?.style ?? ResolvedStyle()
        let ws = parentStyle.whiteSpace ?? .normal
        // Text 3 §3/§5: wrapping is decided per text, not per block — the run wraps when the block or any text in it
        // may wrap; `breakAllowed` below suppresses the opportunities inside a `nowrap`/`pre` element.
        let blockWraps = !(ws == .nowrap || ws == .pre)
        var runHasWrappingText = false

        // ---- build the attributed string + range map --------------------------
        let text = NSMutableAttributedString()
        var elementRanges: [InlineEntry] = []
        var atomics: [InlineAtomic] = []
        // Floats met inside the run (CSS 2.2 §9.5): laid out provisionally
        // here, placed against the line box they are met on below.
        var runFloats: [InlineRunFloat] = []
        /// Out-of-flow boxes met inside inline boxes, with the text index they
        /// were met at, so their static position can be put on the line.
        var outOfFlowMarks: [(index: Int, node: HNode)] = []
        // CSS Text §4.1: white space collapses across the whole inline
        // formatting context, not per text node.
        var collapser = InlineWhitespaceCollapser()
        // CSS 2.2 §10.8.1: the walk's current baseline raise and alignment root; `alignRoots` lists the top/bottom
        // subtrees.
        var vaShift: CGFloat = 0
        var vaRoot = -1
        var alignRoots: [CSSVerticalAlign] = []
        /// `\n` index of a `<br>` with `clear` -> the side it clears.
        var brClears: [Int: CSSClear] = [:]
        /// Ruby columns met in the run (`CSSRubyLayout.swift`).
        var rubyColumns: [InlineRubyColumn] = []

        /// (ascent, descent, used line-height) for a boxed style. A `font-size: 0`
        /// box has no strut at all — UIFont clamps 0 to a default size, which is
        /// what made a `font-size: 0` inline-block wrapper 15 px tall.
        func fontMetrics(_ boxed: BoxedStyle?) -> (CGFloat, CGFloat, CGFloat) {
            let size = boxed?.style.fontSize ?? 16
            if size <= 0 { return (0, 0, boxed?.style.lineHeight ?? 0) }
            // the used size of `font-size-adjust` (Fonts 4 §2.6).
            let uiFont = CoreTextMeasurer.sizeAdjusted(measurer.buildFont(fontFamily: boxed?.style.fontFamily,
                                            fontWeight: boxed?.style.fontWeight,
                                            fontStyle: boxed?.style.fontStyle,
                                            size: size,
                                            stretch: boxed?.style.fontStretch,
                                            weightNumber: boxed?.style.fontWeightNumber,
                                            synthesis: boxed?.style.fontSynthesis), adjust: boxed?.style.fontSizeAdjust)
            let f = uiFont as CTFont
            let lh = boxed?.style.lineHeight ?? CoreTextMeasurer.normalLineHeight(uiFont)
            return (FontMetrics.contentAscent(f), FontMetrics.contentDescent(f), lh)
        }

        func textEntry(_ node: HNode, _ boxed: BoxedStyle?, _ start: Int, _ end: Int,
                       atomic: Bool = false) -> InlineEntry {
            let m = fontMetrics(boxed)
            var entry = InlineEntry(node: node, start: start, end: end, isElement: false,
                                    leadIn: 0, leadOut: 0, padTop: 0, padBottom: 0,
                                    ascent: m.0, descent: m.1,
                                    usedLineHeight: m.2, isAtomicBox: atomic)
            entry.shift = vaShift
            entry.alignRoot = vaRoot
            return entry
        }

        func appendAtomic(_ node: HNode, style: ResolvedStyle, parentBoxed: BoxedStyle?) {
            // Measure the atomic box by laying it out off to the side; it is
            // repositioned once we know which line it lands on.
            //
            // EVERY atomic box goes through `layoutInlineBlock`, including replaced elements and form controls. It is
            // the same code the block path runs, so an `<input>`/`<select>`/`<textarea>`/`<img>` that moves from the
            // block path into an inline run keeps exactly the rect it had (the hand-rolled replaced branch that used to
            // live here read `replacedIntrinsicSize` directly, which returns height 0 for a form control — that was the
            // six CSSLayoutTest boxes the Wave-9 attempt lost) and its descendants get `results` entries too.
            // `inline-flex` / `inline-grid` / `inline-table` are atomic inlines with their own inner layout. The
            // dispatch lives here, not in `layoutInlineBlock`: an early return there cost its recursive Debug frame 5
            // KB. A replaced element / form widget with `inline-flex`/`inline-grid` is an inline-block of its kind
            // (`replacedLayoutDisplay`).
            let size = style.display.isAtomicInlineLevel && style.display != .inlineBlock
                && replacedLayoutDisplay(node, style.display) == style.display
                ? layoutAtomicInlineContainer(node, availableWidth: max(0, availableWidth),
                                              parentContentOrigin: .zero, depth: depth + 1)
                : layoutInlineBlock(node, style: style,
                                    availableWidth: max(0, availableWidth),
                                    parentContentOrigin: .zero, depth: depth + 1)

            let align = style.verticalAlign
            // CSS 2.1 §10.8.1: the baseline of an atomic inline-level box is the baseline of its last line box, unless
            // it is replaced or has `overflow != visible`, in which case it is the bottom margin edge. A `<button>`'s
            // label therefore sits on the line's baseline instead of the whole control hanging from it.
            // `vertical-align` then moves that baseline: a raise from the parent's baseline, or a top/bottom subtree of
            // its own.
            let b = atomicBaselineOffset(node, style: style, size: size,
                                         availableWidth: availableWidth)
            let ascent = b
            let descent = max(0, size.height - b)
            var atomShift = vaShift
            var atomRoot = vaRoot
            if CSSLayoutEngine.alignsToLineBox(style) {
                alignRoots.append(align)
                atomRoot = alignRoots.count - 1
                atomShift = 0
            } else if !CSSLayoutEngine.alignsOnParentBaseline(style) {
                let own = fontMetrics(styleMap[node.id])
                atomShift += CSSLayoutEngine.verticalAlignRaise(
                    style, boxAscent: ascent, boxDescent: descent, ownLineHeight: own.2,
                    parent: inlineAlignParent(parentBoxed, measurer: measurer)) ?? 0
            }
            let info = AtomicInlineBox(width: size.width, ascent: ascent, descent: descent)
            var callbacks = atomicBoxCallbacks
            let delegate = CTRunDelegateCreate(&callbacks, Unmanaged.passRetained(info).toOpaque())
            var attrs: [NSAttributedString.Key: Any] = [:]
            if let delegate { attrs[kCTRunDelegateAttributeName as NSAttributedString.Key] = delegate }
            atomics.append(InlineAtomic(node: node, style: style, size: size,
                                        index: text.length, verticalAlign: align,
                                        ascent: ascent, descent: descent,
                                        shift: atomShift, alignRoot: atomRoot))
            text.append(NSAttributedString(string: "\u{FFFC}", attributes: attrs))
        }

        /// A zero-height, fixed-width box used to reserve an inline element's own horizontal border+padding on the
        /// line. `kCTKernAttributeName` cannot do this: CoreText drops kerning at the end of a run, and each inline
        /// box's marker is its own run. A zero-width marker's attributes: the box's font (for its line box) but no
        /// `.kern` — letter-spacing belongs to characters, and CoreText gives a marker that follows another marker the
        /// kern as advance.
        func markerAttributes(_ boxed: BoxedStyle?) -> [NSAttributedString.Key: Any] {
            var attrs = measurer.layoutAttributes(forBoxed: boxed)
            attrs.removeValue(forKey: .kern)
            attrs.removeValue(forKey: NSAttributedString.Key(kCTTrackingAttributeName as String))
            return attrs
        }

        func spacer(_ width: CGFloat, edge: Int = CSSLayoutEngine.inlineEdgeEnd) -> NSAttributedString {
            Self.inlineEdgeSpacer(width, edge: edge)   // marked as an edge
        }

        func walk(_ node: HNode, inheritedBoxed: BoxedStyle?, depthGuard: Int) {
            guard depthGuard < 24 else { return }
            switch node.nodeType {
            case .text:
                guard let raw = node.textContent else { return }
                let boxed = node.parent.flatMap { styleMap[$0.id] } ?? inheritedBoxed
                let nodeWS = boxed?.style.whiteSpace ?? ws
                if nodeWS != .nowrap && nodeWS != .pre { runHasWrappingText = true }
                let normalized = normalizeWhitespace(raw, whiteSpace: nodeWS)
                let collapsed = collapser.process(normalized, whiteSpace: nodeWS)
                var transformed = applyTextTransform(collapsed, transform: boxed?.style.textTransform ?? .none)
                // Text 3 §5.4: with `hyphens: none` a soft hyphen is neither a break opportunity nor rendered, which is
                // exactly the text without `hyphens: auto` also inserts the content language's hyphenation
                // opportunities (U+00AD); shared with the painter (`applyingHyphens`) so both index the same text.
                transformed = Self.applyingHyphens(transformed, hyphens: boxed?.style.hyphens, node: node)
                guard !transformed.isEmpty else { return }
                let attrs = measurer.layoutAttributes(forBoxed: boxed)
                // each text node is shaped on its own (WebKit).
                Self.appendShapingBreak(text, attributes: attrs)
                let start = text.length
                text.append(NSAttributedString(string: transformed, attributes: attrs))
                elementRanges.append(textEntry(node, boxed, start, text.length))

            case .element:
                guard let tag = node.tagName else { return }
                if CSSLayoutEngine.skipTags.contains(tag) { return }
                let boxed = styleMap[node.id]
                let style = boxed?.style ?? ResolvedStyle()
                if style.display == .none { return }
                // an absolutely positioned / fixed box inside an inline box (a `position: absolute` `::before`, g13) is
                // out of flow (CSS 2.2 §9.7): it takes no inline space, and the nearest positioned ancestor lays it
                // out. A direct child of the block too (a02a/a39a/a42a — the block container used to strip it from the
                // run and use the run origin).
                if let ab = boxed, style.position == .absolute || style.position == .fixed {
                    queueOutOfFlowInlineDescendant(node, boxed: ab, staticOrigin: origin, depth: depth + 1)
                    outOfFlowMarks.append((text.length, node))
                    return
                }
                // A float in the run takes no inline space: a zero-width marker
                // records where it was met (U+200B after a space so the break
                // opportunity survives, U+FEFF otherwise — the same rule as the
                // inline-box markers below).
                if let fb = boxed, style.isFloatingBox, floatApplies(node, style: style) {
                    let absMark = deferredAbsolutes.count
                    let cbWidth = (availableWidth.isFinite && availableWidth < 1e7) ? availableWidth : 0
                    let size = layoutFloatBoxProvisionally(node, boxed: fb, cbLeft: origin.x,
                                                           containingWidth: cbWidth,
                                                           provisionalY: origin.y, depth: depth + 1)
                    let afterSpace: Bool = {
                        guard text.length > 0 else { return true }
                        let prev = (text.string as NSString).character(at: text.length - 1)
                        return prev == 0x20 || prev == 0x09 || prev == 0x0A || prev == 0x200B
                    }()
                    runFloats.append(InlineRunFloat(node: node, boxed: fb, index: text.length, size: size,
                                                    absRange: absMark..<deferredAbsolutes.count))
                    text.append(NSAttributedString(string: afterSpace ? "\u{200B}" : Self.inlineBoxMarkerString,
                                                   attributes: markerAttributes(inheritedBoxed)))
                    return
                }
                // HTML §4.5.29 `<wbr>`: an inline, zero-width soft wrap opportunity — U+200B, which
                // `isBreakOpportunity` breaks after — and nothing else.
                if tag == "wbr" {
                    text.append(NSAttributedString(string: "\u{200B}",
                                                   attributes: markerAttributes(inheritedBoxed)))
                    return
                }
                if tag == "br" {
                    let start = text.length
                    text.append(NSAttributedString(string: "\n"))
                    // a `<br>` is sized by the inline box it sits in (WebKit: `<br style="font-size:30px">` in 16 px
                    // text is 20 tall and does not grow the line), so its entry carries the parent's metrics, not its
                    // own.
                    elementRanges.append(textEntry(node, inheritedBoxed, start, text.length))
                    collapser.hardBreak()
                    // `<br clear>` / `br { clear }`: the line after the break clears the floats.
                    if style.clear != .none { brClears[start] = style.clear }
                    return
                }
                // A block-level box nested inside an inline box (a table-layout site's `<td><a><div
                // class="votearrow">`) used to fall through to the inline-box branch, contribute nothing and get no
                // rect at all — the sprite came out 0x0. CSS would split the inline box around an anonymous block;
                // laying it out as an atomic box gives the same used width/height for the single-child case every real
                // page uses this for, instead of dropping it. Only a *definitely sized* block is treated this way. An
                // auto-sized block inside an inline box (a reference site's unstyled article wraps its lead image in
                // one) must keep the old behaviour: pulling it onto the line moved a full-width figure up into the
                // navigation.
                let isSizedBlock = (style.display == .block || style.display == .flex
                                    || style.display == .grid || style.display == .listItem)
                    && (style.width != nil || style.widthPercent != nil)
                    && (style.height != nil || style.heightPercent != nil)
                let isBlockInsideInline = isSizedBlock
                // CSS 2.2 §17.2.1 rule 3: a table-internal box inside an inline box is wrapped in an anonymous
                // `inline-table`, i.e. it is an atomic inline whose cell gets a whole line box (s15a 12 tall, not the
                // 11 px content area of an inline box).
                let isAtomic = style.display.isAtomicInlineLevel
                    || isBlockInsideInline
                    || CSSLayoutEngine.replacedElements.contains(tag)
                    || style.display.isInternalTable
                if isAtomic {
                    let start = text.length
                    appendAtomic(node, style: style, parentBoxed: inheritedBoxed)
                    elementRanges.append(textEntry(node, boxed, start, text.length, atomic: true))
                    collapser.atomic()
                    return
                }
                let start = text.length
                // Each non-replaced inline box contributes its own font's line box
                // to every line it appears on (CSS 2.1 §10.8 — the inline box's
                // half-leading), even when all of its glyphs come from a smaller
                // descendant. A zero-width, non-breaking U+FEFF carrying the
                // element's own attributes is what makes CoreText account for it:
                // without it a `<span>` whose only content is a 9 px `<code>` came
                // out 9 px tall where WebKit gives the span's own 20 px line box.
                //
                // The same marker carries the inline box's own horizontal
                // border+padding as kerning, so `<code style="padding:0 4px">`
                // actually advances the line by its padding instead of painting
                // over the text next to it.
                let ibox = resolveBoxModel(style: style, availableWidth: availableWidth)
                // CSS 2.2 §9.2.1.1: one part of a split inline box — only its own children, and the start (end) edge
                // only on the first (last) part.
                let edges = splitInlinePartEdges(node.id)
                let opensBox = edges & 1 != 0
                let closesBox = edges & 2 != 0
                // CSS 2.2 §10.3.1 / §8.3: the horizontal margins of a non-replaced inline apply too — at its first and
                // last fragment — and ride in the same spacers.
                let marginIn = opensBox ? ibox.marginLeft : 0
                let marginOut = closesBox ? ibox.marginRight : 0
                let leadIn = opensBox ? ibox.borderLeft + ibox.paddingLeft + marginIn : 0
                let leadOut = closesBox ? ibox.borderRight + ibox.paddingRight + marginOut : 0
                // §10.8.1: this box's baseline raise (or its own top/bottom
                // subtree); its descendants are aligned relative to it.
                let savedVAShift = vaShift
                let savedVARoot = vaRoot
                let boxMetrics = fontMetrics(boxed)
                if CSSLayoutEngine.alignsToLineBox(style) {
                    alignRoots.append(style.verticalAlign)
                    vaRoot = alignRoots.count - 1
                    vaShift = 0
                } else if !CSSLayoutEngine.alignsOnParentBaseline(style) {
                    let ext = CSSLayoutEngine.inlineBoxExtent(
                        ascent: boxMetrics.0, descent: boxMetrics.1, lineHeight: boxMetrics.2)
                    vaShift += CSSLayoutEngine.verticalAlignRaise(
                        style, boxAscent: ext.0, boxDescent: ext.1, ownLineHeight: boxMetrics.2,
                        parent: inlineAlignParent(inheritedBoxed, measurer: measurer)) ?? 0
                }
                let entryShift = vaShift
                let entryRoot = vaRoot
                // U+FEFF is UAX #14 class WJ — "do not break before or after" — so this marker *destroyed* the break
                // opportunity of the space in front of the box. On `title <span>(example.com)</span>` CoreText was then
                // left with no legal break, fell back to an emergency one and split a single character off the span
                // onto the previous line (a table-layout site's `.comhead` reported 33 px against WebKit's 14, and
                // every wrapped row was a pixel too tall). Where a break is already legal — the run starts here, or the
                // previous character is a collapsible space — use U+200B, which is zero-width *and* keeps that after
                // anything else the marker is `inlineBoxMarker` (class CM), which keeps whatever opportunity the
                // boundary has — see its doc comment.
                let afterSpace: Bool = {
                    guard text.length > 0 else { return true }
                    let prev = (text.string as NSString).character(at: text.length - 1)
                    return prev == 0x20 || prev == 0x09 || prev == 0x0A || prev == 0x200B
                }()
                text.append(NSAttributedString(string: afterSpace ? "\u{200B}" : Self.inlineBoxMarkerString,
                                               attributes: markerAttributes(boxed)))
                if leadIn != 0 { text.append(spacer(leadIn, edge: Self.inlineEdgeStart)) }
                // an inline box's ::before/::after are its first/last inline children (CSS 2.2 §12.1), so walk `a
                // ruby's children are base content and annotations (`walkRuby`).
                if edges & 4 != 0 {
                    for child in splitInlineParts[node.id]?.children ?? [] {
                        walk(child, inheritedBoxed: boxed, depthGuard: depthGuard + 1)
                    }
                } else if isRubyContainer(node) {
                    walkRuby(node, boxed, depthGuard)
                } else {
                    for child in PseudoElementStore.shared.flowChildren(of: node) { walk(child, inheritedBoxed: boxed, depthGuard: depthGuard + 1) }
                }
                if leadOut != 0 { text.append(spacer(leadOut)) }
                // Writing Modes 3 §2.2: `unicode-bidi` opens an embedding / override for the box's content.
                if style.unicodeBidi != .normal, text.length > start {
                    Self.applyBidiEmbedding(text, NSRange(location: start, length: text.length - start),
                                            rtl: style.direction == .rtl, unicodeBidi: style.unicodeBidi)
                }
                vaShift = savedVAShift
                vaRoot = savedVARoot
                if text.length > start {
                    let m = boxMetrics
                    var entry = InlineEntry(
                        node: node, start: start, end: text.length, isElement: true,
                        leadIn: leadIn, leadOut: leadOut,
                        padTop: ibox.borderTop + ibox.paddingTop,
                        padBottom: ibox.borderBottom + ibox.paddingBottom,
                        ascent: m.0, descent: m.1,
                        usedLineHeight: m.2, isAtomicBox: false)
                    entry.shift = entryShift
                    entry.alignRoot = entryRoot
                    entry.marginIn = marginIn
                    entry.marginOut = marginOut
                    elementRanges.append(entry)
                }

            default:
                return
            }
        }

        /// Ruby 1 §2 (`CSSRubyLayout.swift`): each column's base content goes on the line like any inline content; its
        /// annotation is laid out off to the side and takes no room, except that a base narrower than it gets the
        /// difference as trailing space.
        func walkRuby(_ node: HNode, _ boxed: BoxedStyle?, _ depthGuard: Int) {
            let m = fontMetrics(boxed)
            let normal = boxed?.style.lineHeight == nil
            let under = boxed?.style.rubyPositionUnder ?? false
            for column in rubyColumnsOfChildren(node) {
                // the break between two columns' text belongs to the column before (a column's start stays a break
                // opportunity).
                Self.appendShapingBreak(text, attributes: markerAttributes(boxed))
                let baseStart = text.length
                for child in column.base { walk(child, inheritedBoxed: boxed, depthGuard: depthGuard + 1) }
                let baseEnd = text.length
                var extra: CGFloat = 0
                var annotation = (size: CGSize.zero, halfEm: CGFloat(0))
                if let rt = column.annotation {
                    annotation = layoutRubyAnnotation(rt, availableWidth: max(0, availableWidth), depth: depth + 1)
                    extra = max(0, annotation.size.width - Self.rubyBaseWidth(text, baseStart, baseEnd))
                    if extra > 0.001 { text.append(spacer(extra)) } else { extra = 0 }
                }
                rubyColumns.append(InlineRubyColumn(
                    ruby: node, annotation: column.annotation, baseStart: baseStart, baseEnd: baseEnd,
                    end: text.length, extra: extra, annotationSize: annotation.size,
                    annotationHalfEm: annotation.halfEm, under: under, ascent: m.0, descent: m.1,
                    lineHeight: m.2, lineHeightIsNormal: normal, shift: vaShift, alignRoot: vaRoot))
            }
        }

        for node in nodes { walk(node, inheritedBoxed: styleMap[parentNode.id], depthGuard: 0) }
        let wraps = blockWraps || runHasWrappingText
        let lineWidth = wraps ? availableWidth : CGFloat.greatestFiniteMagnitude

        // ---- floats (CSS 2.2 §9.5) -------------------------------------------
        // The float list of the BFC this run's block container belongs to. Line
        // boxes are shortened beside its floats' margin boxes; a float met in
        // the run is placed at the top of the line it is met on when it fits
        // beside what is already there, else below that line (§9.5.1 rule 6).
        let floatCtx = floatContext(forContainer: parentNode)
        let cbFinite = availableWidth.isFinite && availableWidth < 1e7
        var floatPlaced = [Bool](repeating: false, count: runFloats.count)
        func placeRunFloat(_ k: Int, lineTop: CGFloat) {
            guard !floatPlaced[k] else { return }
            floatPlaced[k] = true
            let f = runFloats[k]
            let right = origin.x + (cbFinite ? availableWidth : f.size.width)
            let pos = floatCtx.place(size: f.size, side: f.boxed.style.cssFloat, clear: f.boxed.style.clear,
                                     left: origin.x, right: right, minY: origin.y + lineTop)
            shiftFloatBox(f.node, dx: pos.x - origin.x, dy: pos.y - origin.y, absRange: f.absRange)
        }
        /// Places the listed floats (every unplaced one for `nil`) at `lineTop`.
        func placeRunFloats(_ which: [Int]?, lineTop: CGFloat) {
            for k in which ?? Array(runFloats.indices) { placeRunFloat(k, lineTop: lineTop) }
        }
        /// The part of `[0, availableWidth]` a line box at `yRel` of height `h` may use: (left offset, width). This is
        /// the line box itself — what `text-align` distributes — so it is the containing block's width (less the floats
        /// beside it) even for `nowrap`/`pre` lines: only the *breaking* width is unbounded there (`lineWidth`, applied
        /// in the line loop). The unbounded sentinel used to be returned here, and a `white-space: pre; text-align:
        /// right` line (a reference site's code line numbers, `span.linenos::before`) was placed at x = 1.8e308.
        func lineBand(_ yRel: CGFloat, _ h: CGFloat) -> (left: CGFloat, width: CGFloat) {
            guard cbFinite else { return (0, lineWidth) }
            guard !floatCtx.isEmpty else { return (0, availableWidth) }
            let b = floatCtx.band(y: origin.y + yRel, height: h,
                                  left: origin.x, right: origin.x + availableWidth)
            return (b.left - origin.x, max(0, b.right - b.left))
        }
        /// No line box at all (only collapsible white space around them): the out-of-flow boxes met in the run take the
        /// static position the empty line would give them — shifted by `text-align` (CSS 2.2 §10.3.7; the block path's
        /// `emptyLineStaticOffset`). / an abspos video in a centred abspos wrapper, x 0 vs 201.
        func placeMarksWithoutLines() {
            let w = availableWidth.isFinite && availableWidth < 1e7 ? availableWidth : 0
            let x = origin.x + emptyLineStaticOffset(styleMap[parentNode.id], contentWidth: w)
            for mark in outOfFlowMarks {
                updateQueuedStaticOrigin(of: mark.node, to: CGPoint(x: x, y: origin.y))
            }
        }
        guard text.length > 0 else {
            placeRunFloats(nil, lineTop: 0)
            placeMarksWithoutLines()
            return .zero
        }

        // CSS Text §4.1.3 phase II: a collapsible space at the *end* of the run
        // is removed. It may sit in front of the zero-width markers that close
        // the inline boxes it is nested in, so delete by index and remap every
        // range that pointed past it.
        func deleteCharacter(at index: Int) {
            text.deleteCharacters(in: NSRange(location: index, length: 1))
            for k in elementRanges.indices {
                if elementRanges[k].start > index { elementRanges[k].start -= 1 }
                if elementRanges[k].end > index { elementRanges[k].end -= 1 }
            }
            for k in atomics.indices where atomics[k].index > index { atomics[k].index -= 1 }
            for k in runFloats.indices where runFloats[k].index > index { runFloats[k].index -= 1 }
            for k in rubyColumns.indices { rubyColumns[k].remapAfterDeleting(index) }
        }
        if ws == .normal || ws == .nowrap || ws == .preLine {
            let tail = text.string as NSString
            var i = tail.length - 1
            var doomed: [Int] = []
            while i >= 0 {
                let ch = tail.character(at: i)
                // an atomic inline is content, so the space in front of it does not end the run — only the U+FFFC
                // spacers of inline boxes' padding/border are looked through (`<div ib></div>\n<div ib></div>` lost its
                // space).
                if ch == 0xFFFC, atomics.contains(where: { $0.index == i }) { break }
                if ch == 0xFEFF || ch == 0xFFFC || ch == Self.inlineBoxMarker { i -= 1; continue }
                if ch == 0x20 || ch == 0x09 { doomed.append(i); i -= 1; continue }
                break
            }
            for index in doomed { deleteCharacter(at: index) }
        }
        guard text.length > 0 else {
            placeRunFloats(nil, lineTop: 0)
            placeMarksWithoutLines()
            return .zero
        }
        let chars = text.string as NSString
        let breakView = Self.inlineBreakView(text)   // edges transparent to UAX #14
        /// the index of the forced break (`\n`) a line ending at `e` ends with, looking through the end edges of inline
        /// boxes closed right after it (they stay on the line the break ends).
        func forcedBreakIndex(_ e: Int) -> Int? {
            var i = e - 1
            while i >= 0, let v = breakView, i < v.edge.count, v.edge[i] == UInt8(Self.inlineEdgeEnd) { i -= 1 }
            return i >= 0 && chars.character(at: i) == 0x0A ? i : nil
        }
        func isCollapsibleAt(_ i: Int) -> Bool {
            guard i >= 0, i < chars.length else { return false }
            let ch = chars.character(at: i)
            return ch == 0x20 || ch == 0x09
        }
        /// CSS Text §4.1.3: the first index of a line that starts at `s` once
        /// its leading collapsible spaces are removed, looking through the
        /// zero-width inline-box markers in front of them.
        func lineStartAfterCollapsibleSpace(_ s: Int) -> Int {
            var i = s
            while i < chars.length {
                if isCollapsibleAt(i) { i += 1; continue }
                var j = i
                while j < chars.length, Self.isZeroWidthMarker(chars.character(at: j)),
                      !runFloats.contains(where: { $0.index == j }) { j += 1 }
                guard j > i, isCollapsibleAt(j) else { break }
                i = j
            }
            return i
        }
        /// CSS Text §5.5 — how a mid-word ("emergency") break at `index` is
        /// licensed. The declaration that counts is the innermost inline box
        /// containing the break, not the block's.
        ///
        /// `word-break: break-all` and the last-resort family are **not** the
        /// same rule: `break-all` puts a real soft wrap opportunity between every
        /// two characters, so the line fills greedily, while
        /// `overflow-wrap: break-word|anywhere` (and the deprecated
        /// `word-break: break-word`, defined as `overflow-wrap: anywhere`) only
        /// license a break "if there are no otherwise-acceptable break points in
        /// the line".
        enum EmergencyBreakPolicy { case none, lastResort, always }
        func emergencyBreakPolicy(at index: Int) -> EmergencyBreakPolicy {
            var style = parentStyle
            var bestSpan = Int.max
            for entry in elementRanges where entry.isElement
                && entry.start <= index && index < entry.end {
                let span = entry.end - entry.start
                if span < bestSpan, let boxed = styleMap[entry.node.id]?.style {
                    bestSpan = span
                    style = boxed
                }
            }
            if style.wordBreak == .breakAll { return .always }
            // Text 3 §5.3: `line-break: anywhere` puts a soft wrap opportunity around every typographic character unit.
            if style.lineBreak == .anywhere { return .always }
            if style.wordBreak == .breakWord { return .lastResort }
            if style.overflowWrap == .breakWord || style.overflowWrap == .anywhere { return .lastResort }
            return .none
        }

        /// True when `[s, e)` holds only the zero-width markers that open and
        /// close an inline box — never a glyph, a space or an atomic box.
        func isMarkerOnly(_ s: Int, _ e: Int) -> Bool {
            guard e > s, s >= 0, e <= chars.length else { return false }
            for i in s..<e {
                let ch = chars.character(at: i)
                if !Self.isZeroWidthMarker(ch) { return false }
            }
            return true
        }
        /// An inline box whose whole content is markers and collapsible space
        /// keeps its (zero-width) fragment — it has nothing else to report.
        func isMarkerOrSpaceOnly(_ s: Int, _ e: Int) -> Bool {
            guard e > s, s >= 0, e <= chars.length else { return true }
            for i in s..<e {
                let ch = chars.character(at: i)
                if !Self.isZeroWidthMarker(ch) && ch != 0x20 && ch != 0x09 && ch != 0x0A {
                    return false
                }
            }
            return true
        }

        // ---- soft wrap opportunities -------------------- CSS Text §5: an opportunity between two characters is UAX
        // #14's (computed over the whole run, element boundaries transparent), and it is controlled by the
        // `white-space` / `word-break` of the nearest common ancestor of the two characters — so a `nowrap` span does
        // not break inside itself but still breaks at its edges.
        /// The nearest common inline ancestor's style of the characters on
        /// either side of `i` (markers skipped); nil = the block container.
        func commonAncestorStyle(_ i: Int) -> BoxedStyle? {
            var a = i - 1
            while a > 0, Self.isZeroWidthMarker(chars.character(at: a)) { a -= 1 }
            var b = i
            while b < chars.length - 1, Self.isZeroWidthMarker(chars.character(at: b)) { b += 1 }
            var best: BoxedStyle?
            var bestSpan = Int.max
            for entry in elementRanges where entry.isElement && entry.start <= a && b < entry.end {
                let span = entry.end - entry.start
                if span < bestSpan, let boxed = styleMap[entry.node.id] {
                    bestSpan = span
                    best = boxed
                }
            }
            return best
        }
        func whiteSpaceAllowsWrap(_ boxed: BoxedStyle?) -> Bool {
            let w = boxed.map { $0.style.whiteSpace ?? ws } ?? ws
            return !(w == .nowrap || w == .pre)
        }
        /// A soft wrap opportunity CSS accepts at `i` (a forced break always is).
        func breakAllowed(_ i: Int) -> Bool {
            guard i > 0, i < chars.length else { return true }
            if chars.character(at: i - 1) == 0x0A { return true }
            // no break inside a ruby column; around its trailing spacer the real characters decide.
            let ruby = rubyColumns.isEmpty ? nil : Self.rubyBreakDecision(rubyColumns, chars: chars, at: i)
            if ruby == false { return false }
            guard ruby == true || Self.isBreakOpportunity(in: chars, view: breakView, at: i) else { return false }
            let anc = commonAncestorStyle(i)
            guard whiteSpaceAllowsWrap(anc) else { return false }
            let wb = anc.map { $0.style.wordBreak } ?? parentStyle.wordBreak
            if wb == .keepAll { return Self.isBreakOpportunity(in: chars, view: breakView, at: i, keepAll: true) }
            return true
        }
        // ---- break into lines -------------------------------------------------- Text 3 §8.1: `word-spacing` rides on
        // the run as `CoreTextMeasurer.wordSpacingAttribute`; it becomes real advance on every word separator here,
        // exactly once, so the line breaks, the fragment offsets and `measureAttributedText` all agree. Writing Modes 3
        // §2.1: the paragraph's base direction is the block container's `direction`, not CoreText's
        // first-strong-character guess (`unicode-bidi: plaintext` keeps that).
        let baseRTL = parentStyle.direction == .rtl
        let typesetter = Self.makeBidiTypesetter(text, rtl: baseRTL,
                                                 plaintext: parentStyle.unicodeBidi == .plaintext)
        // Text 3 §7.1: `text-indent` indents the first formatted line of the block container only — not the first line
        // of every run, and not the line after a `<br>` unless `each-line`; `hanging` inverts which lines are indented.
        let indentAmount = parentStyle.textIndent
            + (parentStyle.textIndentPercent.map { $0 * (cbFiniteWidth(availableWidth) ?? 0) } ?? 0)
        let indentPlacement = textIndentPlacement(nodes, parentNode: parentNode)
        /// The indent of the line that starts at `lineStart`.
        func lineIndent(_ lineStart: Int, isFirstLine: Bool) -> CGFloat {
            guard indentAmount != 0 else { return 0 }
            let afterForcedBreak = isFirstLine ? indentPlacement.afterForcedBreak
                : (lineStart > 0 && forcedBreakIndex(lineStart) != nil)
            let would = (isFirstLine && indentPlacement.firstFormattedLine)
                || (parentStyle.textIndentEachLine && afterForcedBreak)
            return (parentStyle.textIndentHanging ? !would : would) ? indentAmount : 0
        }
        // CSS 2.1 §10.8: every line box starts with a zero-width *strut* carrying
        // the block container's own font and line-height, so a line whose only
        // content is a smaller inline (a `<code>` inside a `<span>`) is still as
        // tall as the parent's line box. Without it a 13 px `<code>` inside a
        // 16 px span produced a 13 px line where WebKit produces 20 px.
        let strutFont = CoreTextMeasurer.sizeAdjusted(measurer.buildFont(   // font-size-adjust
            fontFamily: parentStyle.fontFamily,
            fontWeight: parentStyle.fontWeight,
            fontStyle: parentStyle.fontStyle,
            size: max(0.01, parentStyle.fontSize ?? 16)
        ), adjust: parentStyle.fontSizeAdjust)
        let defaultLineHeight = parentStyle.lineHeight ?? CoreTextMeasurer.normalLineHeight(strutFont)
        // The strut's own half-leading-adjusted extent (zero for `font-size: 0`).
        let strutExtent: (CGFloat, CGFloat) = {
            guard (parentStyle.fontSize ?? 16) > 0 else { return (0, parentStyle.lineHeight ?? 0) }
            let ct = strutFont as CTFont
            return CSSLayoutEngine.inlineBoxExtent(
                ascent: FontMetrics.contentAscent(ct), descent: FontMetrics.contentDescent(ct),
                lineHeight: defaultLineHeight ?? CoreTextMeasurer.normalLineHeight(strutFont))
        }()

        struct LineBox {
            let line: CTLine
            let range: CFRange
            let x: CGFloat
            let y: CGFloat
            let height: CGFloat
            let ascent: CGFloat
            let width: CGFloat
            /// Baseline of each top/bottom subtree from the line top (§10.8.1).
            var rootBaselines: [CGFloat] = []
            /// Text 3 §6.4: extra advance after every justification opportunity before `justifyEnd`.
            var justifyPer: CGFloat = 0
            var justifyEnd: Int = 0
            /// The line holds right-to-left runs: glyph extents, not string
            /// offsets, give a box's visual position.
            var hasRTL: Bool = false
            /// the soft hyphen the line ends at (-1: none) and the width of the hyphen shown there.
            var hyphenIndex: Int = -1
            var hyphenWidth: CGFloat = 0
        }
        var lineBoxes: [LineBox] = []
        var start = 0
        var cursorY: CGFloat = 0
        var maxLineWidth: CGFloat = 0

        let collapsesSpaces = (ws == .normal || ws == .preLine)
        let spacesAreContent = !(ws == .normal || ws == .nowrap || ws == .preLine)
        /// CSS 2.2 §9.4.2: a line box with no text, no preserved white space, no atomic inline and no inline box with
        /// padding/border is treated as zero-height.
        func lineHasContent(_ s: Int, _ e: Int) -> Bool {
            guard e > s else { return false }
            for i in s..<e {
                let ch = chars.character(at: i)
                if Self.isZeroWidthMarker(ch) { continue }
                if !spacesAreContent, ch == 0x20 || ch == 0x09 { continue }
                return true
            }
            for entry in elementRanges where entry.isElement && entry.start < e && entry.end > s {
                if entry.padTop + entry.padBottom > 0 || entry.leadIn + entry.leadOut > 0 { return true }
            }
            return false
        }
        func typographicWidth(_ s: Int, _ e: Int) -> CGFloat {
            guard e > s else { return 0 }
            let l = CTTypesetterCreateLine(typesetter, CFRange(location: s, length: e - s))
            return CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil))
        }
        /// The longest line from `s` that fits `fit`, ending on a character
        /// boundary (an inline box marker stays with the character before it).
        /// CoreText's own emergency break comes up one character short when
        /// the last character carries a marker.
        /// CoreText never breaks next to the U+FEFF marker, so an opportunity
        /// on an element boundary after its break is invisible to it. Take the
        /// next allowed opportunities while one lies across a marker and the
        /// line up to it (trailing white space hanging) still fits.
        func takeMissedOpportunities(_ s: Int, _ n: Int, _ fit: CGFloat) -> Int {
            var j = s + n
            var guardCount = 0
            while j < chars.length, guardCount < 64 {
                guardCount += 1
                guard let k = Self.nextBreakOpportunity(in: chars, after: j, allowed: breakAllowed) else { break }
                var crossesMarker = false
                var crossesForcedBreak = false
                for i in max(s, j - 1)..<k {
                    let c = chars.character(at: i)
                    if c == Self.inlineBoxMarker { crossesMarker = true }
                    // CSS 2.2 §9.2.2 / HTML §15.3.8: a forced break (`<br>`, a preserved newline) ends the line — the
                    // line may end *after* one, never run on past it. The line after `<input><span>bb</span><br>` used
                    // to be pulled up whenever a later opportunity crossed an inline-box marker.
                    if c == 0x0A, i < k - 1 { crossesForcedBreak = true; break }
                }
                guard crossesMarker, !crossesForcedBreak else { break }
                let l = CTTypesetterCreateLine(typesetter, CFRange(location: s, length: k - s))
                let w = CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil))
                    - CoreTextMeasurer.hangingWhitespaceWidth(l, in: chars)
                guard w <= fit else { break }
                j = k
            }
            return j - s
        }
        /// `white-space` of the text that holds character `i`.
        func whiteSpaceOfChar(_ i: Int) -> CSSWhiteSpace {
            for entry in elementRanges where !entry.isElement && !entry.isAtomicBox
                && entry.start <= i && i < entry.end {
                return entry.node.parent.flatMap { styleMap[$0.id]?.style.whiteSpace } ?? ws
            }
            return ws
        }
        /// Text 3 §3 `break-spaces`: preserved spaces never hang — they take
        /// room, and there is an opportunity after every one of them, so the
        /// spaces that do not fit start the next line.
        func breakSpacesFit(_ s: Int, _ n: Int, _ fit: CGFloat) -> Int {
            var n = n
            while n > 1 {
                let i = s + n - 1
                let ch = chars.character(at: i)
                guard ch == 0x20 || ch == 0x09, whiteSpaceOfChar(i) == .breakSpaces else { break }
                if typographicWidth(s, s + n) <= fit { break }
                n -= 1
            }
            return n
        }
        /// Text 3 §6.4: a justification opportunity after character `k` — a word separator (U+0020, U+00A0), or an
        /// ideograph followed by another character on the line.
        func justifyOpportunity(_ k: Int, _ end: Int) -> Bool {
            let c = chars.character(at: k)
            if c == 0x20 || c == 0xA0 { return true }
            guard Self.isIdeographic(c) else { return false }
            var m = k + 1
            while m < end, Self.isZeroWidthMarker(chars.character(at: m)) { m += 1 }
            guard m < end else { return false }
            let n = chars.character(at: m)
            return n != 0x20 && n != 0x09 && n != 0x0A && n != 0xA0
        }
        /// Opportunities on the line `[s, e)`, ignoring the white space that
        /// hangs at its end, and where that hanging white space starts.
        func justification(_ s: Int, _ e: Int) -> (opportunities: Int, end: Int) {
            var end = e
            while end > s {
                let c = chars.character(at: end - 1)
                if c == 0x20 || c == 0x09 || c == 0x0A || Self.isZeroWidthMarker(c) { end -= 1 } else { break }
            }
            var n = 0
            var k = s
            while k < end { if justifyOpportunity(k, end) { n += 1 }; k += 1 }
            return (n, end)
        }
        func extendToFit(_ s: Int, _ n: Int, _ fit: CGFloat) -> Int {
            var end = s + n
            while end < chars.length {
                let ch = chars.character(at: end)
                if ch == 0x0A { break }
                var next = end + 1
                while next < chars.length {
                    let c = chars.character(at: next)
                    if c == Self.inlineBoxMarker || (c >= 0xDC00 && c <= 0xDFFF) { next += 1 } else { break }
                }
                if typographicWidth(s, next) > fit { break }
                end = next
            }
            return max(n, end - s)
        }
        /// the soft hyphen (U+00AD, authored or inserted for `hyphens: auto`) a line `[s, e)` ends at — its index and
        /// the width of the hyphen shown there — or (-1, 0).
        func lineEndHyphen(_ s: Int, _ e: Int) -> (index: Int, width: CGFloat) {
            guard e < text.length, e > s else { return (-1, 0) }
            var k = e - 1
            while k > s, Self.isZeroWidthMarker(chars.character(at: k)) { k -= 1 }
            guard chars.character(at: k) == 0xAD else { return (-1, 0) }
            return (k, CoreTextMeasurer.hyphenWidth(text.attributes(at: k, effectiveRange: nil)))
        }
        /// A line that ends at a hyphenation opportunity must fit with its
        /// hyphen; otherwise the previous opportunity is taken (WebKit adds the
        /// hyphen's width before choosing the prefix).
        func hyphenFit(_ start: Int, _ contentStart: Int, _ n: Int, _ fit: CGFloat) -> Int {
            var count = n
            var guardCount = 0
            while guardCount < 64 {
                guardCount += 1
                let h = lineEndHyphen(start, start + count)
                guard h.index >= 0 else { return count }
                if typographicWidth(start, start + count) + h.width <= fit { return count }
                guard let earlier = Self.lastBreakOpportunity(in: chars, before: h.index, after: contentStart,
                                                              allowed: breakAllowed) else { return count }
                count = earlier - start
            }
            return count
        }
        /// The line break CSS takes from CoreText's suggestion `n` for the line starting at `start`: markers kept with
        /// the line they end, `breakAllowed` enforced, emergency breaks only when licensed, boundary opportunities
        /// CoreText could not see, and `break-spaces`. Out of line: this function is on the layout recursion path.
        func resolveLineBreak(_ start: Int, _ contentStart: Int, _ n: Int, _ fitWidth: CGFloat) -> Int {
            var count = n
            // A break in front of an inline box marker is the same boundary as the break after it (the marker is
            // zero-width and, UAX #14 transparent, belongs to the character before it). CoreText on iOS breaks in front
            // of it between two ideographs; keep the marker with the line it ends.
            while start + count < text.length, chars.character(at: start + count) == Self.inlineBoxMarker {
                count += 1
            }
            if wraps, count < text.length - start {
                let breakIndex = start + count
                let policy = emergencyBreakPolicy(at: breakIndex)
                if breakAllowed(breakIndex) {
                    // `word-break: break-all` / `line-break: anywhere`: every
                    // character boundary is an opportunity, so fill greedily.
                    if policy == .always { count = extendToFit(start, count, fitWidth) }
                } else {
                    // CoreText broke where CSS does not: a UAX #14 difference, an emergency break, `keep-all`, or
                    // inside a `nowrap` element.
                    let wsAllows = whiteSpaceAllowsWrap(commonAncestorStyle(breakIndex))
                    if wsAllows && policy == .always {
                        count = extendToFit(start, count, fitWidth)
                    } else if let earlier = Self.lastBreakOpportunity(
                        in: chars, before: breakIndex, after: contentStart, allowed: breakAllowed) {
                        // CSS Text §5.5: breaking inside a word is a last resort. CoreText breaks a URL after its `/`
                        // (and after a `.`), which UAX #14 licenses but CSS does not for `word-break: normal`; a
                        // table-layout site's `.title a { word-break: break-word }` then let that break stand and split
                        // `example.com/account` across two lines where WebKit moves the whole `(example.com/account)`
                        // down. If the line still holds a real break opportunity, take the **last** one and let the
                        // word move whole.
                        count = earlier - start
                    } else if wsAllows && policy == .lastResort {
                        count = extendToFit(start, count, fitWidth)
                    } else {
                        // Nothing acceptable anywhere in the line and no
                        // licence to break: the word overflows, it is not cut.
                        let extended = Self.nextBreakOpportunity(in: chars, after: contentStart,
                                                                 allowed: breakAllowed)
                        count = (extended ?? text.length) - start
                    }
                }
            }
            if wraps, count < text.length - start {
                count = takeMissedOpportunities(start, count, fitWidth)
            }
            if wraps, count > 1, chars.character(at: start + count - 1) == 0x20
                || chars.character(at: start + count - 1) == 0x09 {
                count = breakSpacesFit(start, count, fitWidth)
            }
            if wraps, count < text.length - start {
                count = hyphenFit(start, contentStart, count, fitWidth)
            }
            // the end edge of a padded/bordered box closed right after a `<br>` makes no line of its own (`<span
            // style="padding:0 2px">c<br></span>` is one line, not two).
            if count > 0, let v = breakView, chars.character(at: start + count - 1) == 0x0A {
                while start + count < text.length, start + count < v.edge.count,
                      v.edge[start + count] == UInt8(Self.inlineEdgeEnd) {
                    count += 1
                }
            }
            return count
        }
        /// Where a line box's content starts and how wide it ends up (Text 3 §6.1-§6.4, Writing Modes 3 §2.1):
        /// `start`/`end` resolve against the block's direction, the last line (and one before a forced break) follows
        /// `text-align-last`, `justify` expands only at justification opportunities (word separators, between
        /// ideographs — never inside a word), and a line that overflows is start-aligned.
        func placeLine(_ line: CTLine, _ start: Int, _ count: Int, _ visibleWidth: CGFloat,
                       _ bandLeft: CGFloat, _ bandWidth: CGFloat, _ indent: CGFloat,
                       _ isLastLine: Bool) -> (x: CGFloat, used: CGFloat, per: CGFloat, end: Int, rtl: Bool) {
            let align = Self.physicalLineAlign(textAlign: parentStyle.textAlign,
                                               logical: parentStyle.textAlignLogical,
                                               last: parentStyle.textAlignLast,
                                               isLastLine: isLastLine, rtl: baseRTL)
            let lineAvail = cbFinite ? bandWidth - indent : visibleWidth
            var usedWidth = visibleWidth
            var justifyPer: CGFloat = 0
            var justifyEnd = start + count
            if align == .justify, cbFinite, lineAvail > visibleWidth + 0.01 {
                let j = justification(start, start + count)
                if j.opportunities > 0 {
                    justifyPer = (lineAvail - visibleWidth) / CGFloat(j.opportunities)
                    justifyEnd = j.end
                    usedWidth = lineAvail
                }
            }
            let extra = lineAvail - usedWidth
            var x: CGFloat = bandLeft + (baseRTL ? 0 : indent)
            if extra < 0 {
                // Overflow: start-aligned, overflowing the end edge.
                if baseRTL { x += extra }
            } else {
                switch align {
                case .center: x += extra / 2
                case .right: x += extra
                case .justify: if baseRTL { x += extra }
                case .left: break
                }
            }
            // An RTL paragraph positions by glyphs even when every run is LTR:
            // `CTLineGetOffsetForStringIndex` is not visual there.
            return (x, usedWidth, justifyPer, justifyEnd, baseRTL || Self.lineHasRTLRuns(line))
        }
        let strutEstimate = max(1, defaultLineHeight ?? (strutExtent.0 + strutExtent.1))
        // The per-line float decisions live in nested functions (their own
        // frames): this function is on the layout recursion path.
        /// Places (or defers below the line) the first unplaced float met on
        /// the line `[s, s + n)`; true when the line must be broken again.
        func lineFloatStep(_ s: Int, _ n: Int, _ available: CGFloat, _ lineTop: CGFloat,
                           _ deferred: inout [Int]) -> Bool {
            for k in runFloats.indices where !floatPlaced[k] && !deferred.contains(k) {
                let idx = runFloats[k].index
                guard idx >= s, idx < s + n else { continue }
                let before = typographicWidth(s, idx)
                if before <= 0.01 || before + runFloats[k].size.width <= available + 0.01 {
                    placeRunFloat(k, lineTop: lineTop)
                } else {
                    deferred.append(k)
                }
                return true
            }
            return false
        }
        /// §9.5: a line box that does not fit beside the floats moves down to
        /// the next float bottom; returns the new line top, or nil.
        func lineMoveDown(_ visibleWidth: CGFloat, _ available: CGFloat, _ bandLeft: CGFloat,
                          _ bandWidth: CGFloat, _ lineTop: CGFloat) -> CGFloat? {
            guard cbFinite, wraps, visibleWidth > available + 0.5,
                  bandWidth < availableWidth - 0.01 || bandLeft > 0.01,
                  let next = floatCtx.nextFloatBottom(after: origin.y + lineTop) else { return nil }
            return next - origin.y
        }
        func lineBandChanges(_ lineTop: CGFloat, _ h: CGFloat, _ left: CGFloat, _ width: CGFloat) -> Bool {
            guard cbFinite, !floatCtx.isEmpty else { return false }
            let taller = lineBand(lineTop, h)
            return abs(taller.left - left) > 0.01 || abs(taller.width - width) > 0.01
        }
        /// a base's layout bounds grow by its annotation.
        func addRubyContributions(_ aligner: inout InlineLineAligner, _ s: Int, _ e: Int) {
            Self.addRubyLineContributions(rubyColumns, s, e,
                                          lineBoxes.isEmpty && indentPlacement.firstFormattedLine, &aligner)
        }
        lineLoop: while start < text.length {
            // CSS Text §4.1.3: white space at the *start* of a line box is
            // removed. CoreText normally keeps the break's space on the previous
            // line, but when it does not the next line would start indented by a
            // space that WebKit never draws.
            // The zero-width marker of an inline box can stand between the break
            // and that space (the break fell in front of `<a>`'s marker, or a
            // float's): look through markers, which move to the end of the
            // previous line like a marker CoreText keeps there, but never through
            // a float's marker (the float is placed from the line it is on).
            if collapsesSpaces, !lineBoxes.isEmpty {
                start = lineStartAfterCollapsibleSpace(start)
                if start >= text.length { break }
            }
            var estimate = strutEstimate
            var band = lineBand(cursorY, estimate)
            var deferredFloats: [Int] = []
            var attempt = 0
            lineAttempt: while true {
                attempt += 1
                // A line that may not wrap is broken only at forced breaks: its
                // breaking width is unbounded, its line box (`band`) is not.
                let bandWidth = wraps ? band.width : lineWidth
                let indent = lineIndent(start, isFirstLine: lineBoxes.isEmpty)
                let available = max(0, bandWidth - indent)
                // LayoutUnit fit: see `CoreTextMeasurer.lineFitWidth`.
                let fitWidth = CoreTextMeasurer.lineFitWidth(available)
                var count = CTTypesetterSuggestLineBreak(typesetter, start, Double(fitWidth))
                if count <= 0 { count = text.length - start }
                // CSS Text §5.5: a word with no break opportunity inside it that is
                // wider than the line **overflows** — it is not broken. CoreText's
                // `CTTypesetterSuggestLineBreak` always performs the emergency break,
                // so the engine behaved as if `overflow-wrap: anywhere` were set on
                // every element. Only `overflow-wrap: break-word|anywhere` or
                // `word-break: break-all` licenses that break (`hyphens` is `none`
                // here — the engine never hyphenates, so there is no soft-hyphen
                // opportunity to consider).
                // The zero-width marker that opens an inline box is U+200B at the
                // start of a run (Wave 14 §3), i.e. a *legal* break — so when the
                // box's first token is wider than the line, CoreText happily broke
                // right after the marker and produced a completely empty first line.
                // A line box must hold at least one real glyph: re-ask for the break
                // from the first non-marker character and keep the markers with it.
                var contentStart = start
                while contentStart < text.length, isMarkerOnly(contentStart, contentStart + 1) {
                    contentStart += 1
                }
                if contentStart < text.length, start + count <= contentStart {
                    var fromContent = CTTypesetterSuggestLineBreak(typesetter, contentStart, Double(fitWidth))
                    if fromContent <= 0 { fromContent = text.length - contentStart }
                    count = (contentStart + fromContent) - start
                }
                count = resolveLineBreak(start, contentStart, count, fitWidth)
                // A float met on this line (§9.5.1 rule 6): at the line's top if it
                // fits beside the content already on the line, else below it. A
                // placed float changes the band, so the line is broken again.
                if !runFloats.isEmpty, attempt < 64,
                   lineFloatStep(start, count, available, cursorY, &deferredFloats) {
                    band = lineBand(cursorY, estimate)
                    continue lineAttempt
                }
                let range = CFRange(location: start, length: count)
                let line = CTTypesetterCreateLine(typesetter, range)

                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                var leading: CGFloat = 0
                let typoWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
                // Trailing collapsible white space hangs: it must not count towards the line's width for `text-align`,
                // for the run's used width, or for an inline box's painted background. `break-spaces` spaces never
                // hang.
                let lastIndex = start + count - 1
                let spacesHang = !(lastIndex >= 0 && whiteSpaceOfChar(lastIndex) == .breakSpaces)
                // U+00A0 does not hang; a hyphenated line shows its hyphen (Text 3 §5.4).
                let lineHyphen = lineEndHyphen(start, start + count)
                let visibleWidth = max(0, typoWidth - (spacesHang
                    ? CoreTextMeasurer.hangingWhitespaceWidth(line, in: chars) : 0)) + lineHyphen.width
                // §9.5: a line box that does not fit beside the floats is shifted
                // down until it fits or there are no more floats.
                if attempt < 64, let next = lineMoveDown(visibleWidth, available, band.left, band.width, cursorY) {
                    cursorY = next
                    band = lineBand(cursorY, estimate)
                    deferredFloats.removeAll()
                    continue lineAttempt
                }

                // CSS 2.1 §10.8.1: the line box is the union of the strut and every
                // inline box on the line, each contributing its content area grown by
                // half-leading — *not* CoreText's raw typographic bounds, which know
                // nothing about `line-height`.
                let lineEndIndex = start + count
                // Quirks and limited-quirks mode: WebKit's `InlineFlowBox::computeLogicalBoxHeights` guards every
                // leading contribution with `strictMode || hasTextChildren()`, so an inline box — the block's own root
                // inline box included — only adds its `line-height` to a line that holds text *directly* inside it. a
                // table-layout site has no doctype: on the second line of a wrapped story row the only box with text is
                // the 8 pt `span.sitebit.comhead`, so WebKit's line is 13+5 = 18 with its baseline 17 px below the
                // first one, where our strut forced 14+5
                // = 19. Rows came out 38/56 px against WebKit's 36/54.
                //
                // The box also has to hold something *painted* on the line. When a line breaks at the space that opens
                // an inline box — a table-layout site's `<span class="sitebit comhead"> (…` — WebKit breaks before that
                // space, so the span's box on the earlier line has no text child at all: it keeps its (zero-width)
                // client rect there but adds no leading. Trailing collapsible space is therefore trimmed off the
                // intersection before it is judged. WebKit `createInlineBoxForRenderer`: in quirks and limited-quirks
                // mode a `<br>` behaves like text — adds its line height, counts as the block's text child — only when
                // it is the only run on its line (a table-layout site's footer `span.yclinks<br>` line is the span's 14
                // px, not the br's 17).
                let brOnlyLine = lineHeightQuirk && isMarkerOrSpaceOnly(start, lineEndIndex)
                func contributes(_ entry: InlineEntry) -> Bool {
                    if entry.end <= start || entry.start >= lineEndIndex { return false }
                    if !brOnlyLine, entry.node.tagName == "br" { return false }
                    var s = max(entry.start, start)
                    var e = min(entry.end, lineEndIndex)
                    if lineHeightQuirk, collapsesSpaces {
                        while e > s, isCollapsibleAt(e - 1) { e -= 1 }
                    }
                    if isMarkerOrSpaceOnly(entry.start, entry.end) { return true }
                    if e <= s { return false }
                    return !isMarkerOnly(s, e)
                }
                let strutOnLine: Bool = {
                    guard lineHeightQuirk else { return true }
                    for entry in elementRanges where !entry.isElement && !entry.isAtomicBox {
                        if entry.node.parent == parentNode, contributes(entry) { return true }
                    }
                    return false
                }()
                // CSS 2.2 §10.8.1: every box is unioned at its raise; top/bottom subtrees are aligned afterwards.
                var aligner = InlineLineAligner(strut: strutOnLine ? strutExtent : nil,
                                                strutHasFont: (parentStyle.fontSize ?? 16) > 0,
                                                roots: alignRoots.count)
                for entry in elementRanges {
                    if entry.isAtomicBox { continue }
                    if entry.end <= start || entry.start >= lineEndIndex { continue }
                    // An *element* entry duplicates the leading of the text entries
                    // it contains (same style, same font), so skipping it in quirks
                    // mode is exactly "only boxes with text children count": a box
                    // with direct text still contributes through that text's entry.
                    if lineHeightQuirk, entry.isElement { continue }
                    if lineHeightQuirk, !contributes(entry) { continue }
                    // CSS 2.1 §10.8: an inline box adds its leading to the line boxes it is actually *on*. Our
                    // zero-width opening marker sits at the end of the previous line (CoreText keeps a U+200B/U+FEFF
                    // with the preceding text), and letting that marker alone raise the leading made every line in
                    // front of a smaller inline box a pixel too tall: a table-layout site's `span.sitebit.comhead` row
                    // advanced 19 px where WebKit advances 18, and `.titleline` rows came out 38/56 against 36/54. A
                    // line that holds the box's own collapsible space as well as the marker *is* a line of the box (the
                    // same rule the fragment loop below applies).
                    if entry.isElement, !isMarkerOrSpaceOnly(entry.start, entry.end),
                       isMarkerOnly(max(entry.start, start), min(entry.end, lineEndIndex)) { continue }
                    let e = CSSLayoutEngine.inlineBoxExtent(
                        ascent: entry.ascent, descent: entry.descent, lineHeight: entry.usedLineHeight)
                    aligner.add(ascent: e.0, descent: e.1, shift: entry.shift, root: entry.alignRoot)
                }
                for atomic in atomics where atomic.index >= start && atomic.index < lineEndIndex {
                    aligner.add(ascent: atomic.ascent, descent: atomic.descent,
                                shift: atomic.shift, root: atomic.alignRoot)
                }
                // a base's layout bounds grow by its annotation.
                if !rubyColumns.isEmpty { addRubyContributions(&aligner, start, lineEndIndex) }
                // glyphs drawn from a fallback font grow a `line-height: normal` box's layout bounds (WebKit
                // `adjustLayoutBoundsWithFallbackFonts`) — at the text's raise.
                for fb in fallbackFontLineContributions(line: line, text: text, entries: elementRanges, root: parentNode) {
                    let entry = elementRanges[fb.entry]
                    guard !lineHeightQuirk || contributes(entry) else { continue }
                    aligner.add(ascent: fb.ascent, descent: fb.descent, shift: entry.shift, root: entry.alignRoot)
                }
                let lineAscent = aligner.ascent
                let lineDescent = aligner.descent
                if CSSLayoutEngine.rnInlineDebug,
                   let pid = parentNode.attributes["id"], pid.hasPrefix("t3") {
                    print("[IFC] \(pid) line#\(lineBoxes.count) chars=\(start)..<\(lineEndIndex) lineAsc=\(lineAscent) lineDesc=\(lineDescent) strut=\(strutExtent) defLH=\(defaultLineHeight ?? -1)")
                    for entry in elementRanges where !(entry.end <= start || entry.start >= lineEndIndex) {
                        let e = CSSLayoutEngine.inlineBoxExtent(
                            ascent: entry.ascent, descent: entry.descent, lineHeight: entry.usedLineHeight)
                        print("[IFC]   \(entry.node.tagName ?? "#text") el=\(entry.isElement) atom=\(entry.isAtomicBox) r=\(entry.start)..<\(entry.end) A=\(entry.ascent) D=\(entry.descent) lh=\(entry.usedLineHeight) -> \(e)")
                    }
                }
                let naturalHeight = ceil(ascent + descent + leading)
                let aligned = aligner.resolve(alignRoots)
                var lineHeight = aligned.height
                var lineBaseline = aligned.baseline
                // §10.8.1: `line-height: 0` makes a 0-tall line box; only a line
                // that nothing sized at all falls back to CoreText's height.
                if lineHeight <= 0, !aligner.contributed {
                    lineHeight = max(defaultLineHeight ?? 0, naturalHeight)
                    lineBaseline = ascent + max(0, lineHeight - naturalHeight) / 2
                }

                // The band was measured for a strut-tall line; a taller line box
                // must be clear of the floats over its whole height.
                if attempt < 64, lineHeight > estimate + 0.5,
                   lineBandChanges(cursorY, lineHeight, band.left, band.width) {
                    estimate = lineHeight
                    band = lineBand(cursorY, lineHeight)
                    continue lineAttempt
                }
                if !lineHasContent(start, lineEndIndex) {
                    lineHeight = 0
                    lineBaseline = 0
                }

                // Text 3 §6.2: a line ending in a forced break (`<br>`) is a last line too.
                let isLastLine = (start + count >= text.length)
                    || (count > 0 && forcedBreakIndex(start + count) != nil)
                // Text 3 §6.1-§6.4, Writing Modes 3 §2.1.
                let placed = placeLine(line, start, count, visibleWidth, band.left, band.width,
                                       indent, isLastLine)
                let x = placed.x
                let usedWidth = placed.used

                lineBoxes.append(LineBox(
                    line: line, range: range, x: x, y: cursorY,
                    height: lineHeight, ascent: lineBaseline, width: visibleWidth,
                    rootBaselines: aligned.rootBaselines,
                    justifyPer: placed.per, justifyEnd: placed.end, hasRTL: placed.rtl,
                    hyphenIndex: lineHyphen.index, hyphenWidth: lineHyphen.width
                ))
                if x + usedWidth > maxLineWidth { maxLineWidth = x + usedWidth }
                cursorY += lineHeight
                // CSS 2.2 §9.5.2 on a forced break: the next line box starts
                // below the floats the `<br>` clears.
                if !brClears.isEmpty, count > 0, let clear = brClears[forcedBreakIndex(start + count) ?? -1],
                   let edge = floatCtx.clearanceEdge(clear) {
                    cursorY = max(cursorY, edge - origin.y)
                }
                start += count
                // Floats that did not fit beside this line go below it.
                if !deferredFloats.isEmpty { placeRunFloats(deferredFloats, lineTop: cursorY) }
                if lineBoxes.count > 4000 { break lineLoop }
                break lineAttempt
            }
        }
        // Floats whose markers were never reached (trimmed trailing space,
        // an empty last line) are placed at the end of the run.
        if !runFloats.isEmpty { placeRunFloats(nil, lineTop: cursorY) }

        // ---- fragment rects ----------------------------------------------------
        // Two geometries per inline box per line:
        //   * the *line box* fragment (full line height) — tap targets;
        //   * the *border box* fragment (the box's own content area from its own
        //     font's ascent/descent around the baseline, plus its padding and
        //     border) — background/border painting, and what WebKit's
        //     `getBoundingClientRect()`/`getClientRects()` report.
        /// where `[s, e)` of a line box sits, from the line box's left edge — string offsets plus the justification
        /// expansion, or, on a line with right-to-left runs, the glyphs' visual extent. Glyph extent of `[s, e)` on a
        /// justified line with RTL runs: each justification opportunity widens by `justifyPer` where its glyph sits, so
        /// every glyph visually right of it moves right (Text 3 §6.4 in visual order; the LTR path below counts
        /// opportunities logically). the horizontal move of index `i` on `lb` from ruby alignment (a base narrower than
        /// its annotation is centred in its column) and annotation overhang (content from an overhanging column on
        /// moves back). `excluding`: a ruby container, whose own box does not move with its columns (WebKit moves
        /// display boxes after the container's).
        var rubyShiftSuppressed = false
        func rubyShift(_ lb: LineBox, _ i: Int, excluding: HNode? = nil) -> CGFloat {
            if rubyColumns.isEmpty || rubyShiftSuppressed { return 0 }
            let ls = lb.range.location
            let le = ls + lb.range.length
            var dx: CGFloat = 0
            for c in rubyColumns where c.baseStart >= ls && c.baseStart < le && c.ruby != excluding {
                if c.alignOffset > 0, i >= c.baseStart, i <= c.baseEnd { dx += c.alignOffset }
                if c.overhangBefore > 0, i >= c.baseStart { dx -= c.overhangBefore }
                if c.overhangAfter > 0, i >= c.end { dx -= c.overhangAfter }
            }
            return dx
        }
        func justifiedGlyphExtent(_ lb: LineBox, _ s: Int, _ e: Int) -> (x: CGFloat, width: CGFloat)? {
            guard e > s, let runs = CTLineGetGlyphRuns(lb.line) as? [CTRun] else { return nil }
            var glyphs: [(i: Int, x: CGFloat, w: CGFloat)] = []
            for run in runs {
                let n = CTRunGetGlyphCount(run)
                guard n > 0 else { continue }
                var idx = [CFIndex](repeating: 0, count: n)
                var pos = [CGPoint](repeating: .zero, count: n)
                var adv = [CGSize](repeating: .zero, count: n)
                CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &idx)
                CTRunGetPositions(run, CFRange(location: 0, length: 0), &pos)
                CTRunGetAdvances(run, CFRange(location: 0, length: 0), &adv)
                for g in 0..<n { glyphs.append((idx[g], pos[g].x, adv[g].width)) }
            }
            var oppX: [CGFloat] = []
            for g in glyphs where g.i >= lb.range.location && g.i < lb.justifyEnd
                && justifyOpportunity(g.i, lb.justifyEnd) { oppX.append(g.x) }
            var minX = CGFloat.greatestFiniteMagnitude
            var maxX = -CGFloat.greatestFiniteMagnitude
            for g in glyphs where g.i >= s && g.i < e {
                let shift = CGFloat(oppX.filter { $0 < g.x }.count) * lb.justifyPer
                let grow = oppX.contains(g.x) ? lb.justifyPer : 0
                minX = min(minX, g.x + shift)
                maxX = max(maxX, g.x + shift + g.w + grow)
            }
            guard minX <= maxX else { return nil }
            return (minX, maxX - minX)
        }
        func visualExtent(_ lb: LineBox, _ s: Int, _ e: Int) -> (x: CGFloat, width: CGFloat) {
            if lb.hasRTL, lb.justifyPer != 0, let v = justifiedGlyphExtent(lb, s, e) { return v }
            if lb.hasRTL, let v = Self.glyphExtent(lb.line, s, e) { return v }
            func offset(_ i: Int) -> CGFloat {
                // CoreText answers 0 for the index of a zero-width format character (U+FEFF/U+200B) that ends the line
                // (probed: "\u{200B}aa\u{FEFF}" → offsets 0, 0, 6, **0**, 12), so an inline box closed by an empty
                // inline child — an empty `::after` at the end of a block — measured 0 wide. Trailing markers sit at
                // the line's end the caret at the line end also leaves out the `.kern` (letter-spacing) of the last and
                // mid-line it puts half of a character's `.kern` on each side of the boundary, so a box after a
                // letter-spaced character started half the spacing early (s09e, s09h) and a space's word-spacing went
                // half into the next box (s10c). Offsets come from the glyphs instead (`glyphStartOffset`): the spacing
                // stays with the character it follows, as in WebKit.
                var x = Self.glyphStartOffset(lb.line, i)
                if lb.justifyPer != 0 {
                    var n = 0
                    var k = lb.range.location
                    let end = min(i, lb.justifyEnd)
                    while k < end { if justifyOpportunity(k, lb.justifyEnd) { n += 1 }; k += 1 }
                    x += CGFloat(n) * lb.justifyPer
                }
                if !rubyColumns.isEmpty { x += rubyShift(lb, i) }
                return x
            }
            let x0 = offset(s)
            let x1 = offset(e)
            return (min(x0, x1), abs(x1 - x0))
        }
        /// A ruby container's extent: its own box does not move with the alignment/overhang of its columns, only with
        /// other rubies'.
        func rubyAwareExtent(_ node: HNode, _ isElement: Bool, _ lb: LineBox, _ s: Int, _ e: Int) -> (x: CGFloat, width: CGFloat) {
            guard !rubyColumns.isEmpty, isElement, rubyColumns.contains(where: { $0.ruby == node }) else {
                return visualExtent(lb, s, e)
            }
            rubyShiftSuppressed = true
            let raw = visualExtent(lb, s, e)
            rubyShiftSuppressed = false
            return (raw.x + rubyShift(lb, s, excluding: node), raw.width)
        }
        func rubyLineIndex(_ c: InlineRubyColumn) -> Int? {
            lineBoxes.firstIndex(where: { c.baseStart < $0.range.location + $0.range.length })
                ?? (lineBoxes.isEmpty ? nil : lineBoxes.count - 1)
        }
        /// The column's left edge and width on its line (relative to the
        /// line's left), and its annotation's vertical band (from the line top).
        func rubyColumnGeometry(_ c: InlineRubyColumn, _ lb: LineBox) -> (left: CGFloat, width: CGFloat, top: CGFloat) {
            rubyShiftSuppressed = true
            let raw = visualExtent(lb, c.baseStart, c.end)
            rubyShiftSuppressed = false
            let left = raw.x + rubyShift(lb, c.baseStart) - c.alignOffset
            let root = c.alignRoot >= 0 && c.alignRoot < lb.rootBaselines.count ? lb.rootBaselines[c.alignRoot] : lb.ascent
            return (left, max(raw.width, c.annotationSize.width), root - c.shift + c.annotationTopFromBaseline)
        }
        /// True when `r` (an annotation moved by its overhang) overlaps content
        /// in `[from, to)` on `lb` other than column `k` itself and the boxes
        /// containing it (WebKit `annotationOverlapCheck`: ink / another
        /// column's annotation).
        func rubyOverhangOverlaps(_ r: CGRect, _ k: Int, _ lb: LineBox, _ from: Int, _ to: Int) -> Bool {
            guard to > from else { return false }
            let c = rubyColumns[k]
            for (j, o) in rubyColumns.enumerated() where j != k && o.hasAnnotation
                && o.baseStart < to && o.end > from && o.baseStart >= lb.range.location {
                let g = rubyColumnGeometry(o, lb)
                if Self.rubyRectsOverlap(r, CGRect(x: g.left, y: g.top, width: g.width,
                                                   height: o.annotationSize.height)) { return true }
            }
            for a in atomics where a.index >= from && a.index < to {
                let root = a.alignRoot >= 0 && a.alignRoot < lb.rootBaselines.count ? lb.rootBaselines[a.alignRoot] : lb.ascent
                let x = visualExtent(lb, a.index, a.index + 1).x
                if Self.rubyRectsOverlap(r, CGRect(x: x, y: root - a.shift - a.ascent,
                                                   width: a.size.width, height: a.size.height)) { return true }
            }
            for entry in elementRanges where !entry.isAtomicBox && entry.start < to && entry.end > from {
                if entry.start <= c.baseStart && entry.end >= c.end { continue }
                let s = max(entry.start, from)
                let e = min(entry.end, to)
                guard e > s, !isMarkerOnly(s, e) else { continue }
                let root = entry.alignRoot >= 0 && entry.alignRoot < lb.rootBaselines.count ? lb.rootBaselines[entry.alignRoot] : lb.ascent
                let ext = visualExtent(lb, s, e)
                let top = root - entry.shift - entry.ascent - entry.padTop
                if Self.rubyRectsOverlap(r, CGRect(x: ext.x, y: top, width: ext.width,
                                                   height: entry.ascent + entry.descent + entry.padTop + entry.padBottom)) {
                    return true
                }
            }
            return false
        }
        /// WebKit `RubyFormattingContext::applyRubyOverhang`, column by column.
        func computeRubyOverhangs() {
            for k in rubyColumns.indices {
                let c = rubyColumns[k]
                guard c.hasAnnotation, c.extra > 0, c.baseEnd > c.baseStart,
                      let li = rubyLineIndex(c) else { continue }
                let lb = lineBoxes[li]
                let ls = lb.range.location
                let le = ls + lb.range.length
                let ov = min(c.annotationHalfEm, c.extra / 2)
                guard ov > 0.001 else { continue }
                /// Something other than markers / collapsible space / the
                /// ruby's own edge spacers in `[s, e)`.
                func hasContent(_ s: Int, _ e: Int) -> Bool {
                    guard e > s else { return false }
                    for i in s..<e {
                        let ch = chars.character(at: i)
                        if Self.isZeroWidthMarker(ch) || isCollapsibleAt(i) { continue }
                        if ch == 0xFFFC, !atomics.contains(where: { $0.index == i }),
                           !rubyColumns.contains(where: { $0.extra > 0 && $0.baseEnd == i }) { continue }
                        return true
                    }
                    return false
                }
                let g = rubyColumnGeometry(c, lb)
                if hasContent(ls, c.baseStart) {
                    let r = CGRect(x: g.left - ov, y: g.top, width: g.width, height: c.annotationSize.height)
                    if !rubyOverhangOverlaps(r, k, lb, ls, c.baseStart) { rubyColumns[k].overhangBefore = ov }
                }
                if hasContent(c.end, le) {
                    let g2 = rubyColumnGeometry(rubyColumns[k], lb)
                    let r = CGRect(x: g2.left + ov, y: g2.top, width: g2.width, height: c.annotationSize.height)
                    if !rubyOverhangOverlaps(r, k, lb, c.end, le) { rubyColumns[k].overhangAfter = ov }
                }
            }
        }
        /// Moves every annotation over (or under) its base, stretched to the
        /// column, its content centred (`ruby-align: space-around`).
        func placeRubyAnnotations() {
            for c in rubyColumns {
                guard let rt = c.annotation, let li = rubyLineIndex(c),
                      let laid = results[rt.id] else { continue }
                let lb = lineBoxes[li]
                let g = rubyColumnGeometry(c, lb)
                let left = origin.x + lb.x + g.left
                let top = origin.y + lb.y + g.top
                let dx = left + (g.width - c.annotationSize.width) / 2 - laid.minX
                let dy = top - laid.minY
                if abs(dx) > 0.001 || abs(dy) > 0.001 {
                    offsetSubtree(rt, dx: dx, dy: dy)
                    shiftQueuedStaticOrigins(inside: rt, since: absQueueStart, dx: dx, dy: dy)
                }
                let frame = CGRect(x: left, y: top, width: g.width, height: laid.height)
                results[rt.id] = frame
                fragmentRects[rt.id] = [frame]
            }
        }
        if !rubyColumns.isEmpty { computeRubyOverhangs() }
        /// HTML §15.3.8 / WebKit `RenderLineBreak`: a `<br>` is one 0-wide box at the end of the content of the line it
        /// ends (after the collapsible space removed there — preserved spaces stay before it — and after the end edges
        /// of the boxes closed right after it, which stay on its line), as tall as its parent inline box's content area
        /// (the entry carries the parent's metrics) at that box's baseline — 0x0 at the top of a line box that does not
        /// exist. It used to report the whole run's rect (a reference article `th > br`: 49x44 vs 0x18), or none at all
        /// inside an inline box.
        func publishLineBreakBox(_ entry: InlineEntry, _ lineBox: LineBox, _ index: Int) {
            let lineStart = lineBox.range.location
            var i = lineStart + lineBox.range.length
            while i > lineStart, chars.character(at: i - 1) == 0x0A
                    || (isCollapsibleAt(i - 1) && !Self.preservesSpaces(whiteSpaceOfChar(i - 1)))
                    || Self.isZeroWidthMarker(chars.character(at: i - 1)) {
                i -= 1
            }
            let x = origin.x + lineBox.x + visualExtent(lineBox, i, i).x
            let lineTop = origin.y + lineBox.y
            var rect = CGRect(x: x, y: lineTop, width: 0, height: 0)
            if lineBox.height != 0 || lineBox.ascent != 0 {
                let root = entry.alignRoot >= 0 && entry.alignRoot < lineBox.rootBaselines.count
                    ? lineBox.rootBaselines[entry.alignRoot] : lineBox.ascent
                rect.origin.y = lineTop + root - entry.shift - entry.ascent
                rect.size.height = max(0, entry.ascent + entry.descent)
            }
            results[entry.node.id] = rect
            fragmentRects[entry.node.id] = [rect]
        }
        var perNode: [UUID: [CGRect]] = [:]
        var paintPerNode: [UUID: [CGRect]] = [:]
        for lineBox in lineBoxes {
            let lineStart = lineBox.range.location
            let lineEnd = lineStart + lineBox.range.length
            let baselineY = origin.y + lineBox.y + lineBox.ascent
            for entry in elementRanges {
                let s = max(entry.start, lineStart)
                var e = min(entry.end, lineEnd)
                guard e > s else { continue }
                // An element met as a text entry is a `<br>` (its `\n`).
                if !entry.isElement, !entry.isAtomicBox, entry.node.nodeType == .element {
                    publishLineBreakBox(entry, lineBox, s)
                    continue
                }
                // A line holding nothing of this box but its own zero-width opening marker is not a fragment of it:
                // CoreText keeps the U+200B with the previous line, and the phantom zero-width fragment there made an
                // inline box whose *whole* content moved to the next line (`title <span>(example.com)</span>`) report a
                // union two line boxes tall. This is deliberately checked *before* the white-space trim below: when the
                // box's own leading space is on that line — a table-layout site's `<span class="sitebit comhead"> (…` —
                // WebKit does give it a fragment there, and the union really is two lines tall.
                if entry.isElement, !isMarkerOrSpaceOnly(entry.start, entry.end),
                   isMarkerOnly(s, e) { continue }
                // Collapsible white space at the end of a line box is removed, so it must not widen the fragment (this
                // is the `_Home_` underline). Only the space that *hangs at the end of the line* goes — also when the
                // zero-width marker of a following inline box sits after it. A space kept inside a box in the middle of
                // a line belongs to that box: Text 3 §4.1.1 keeps the first space of a collapsed run, so `<span>aa
                // </span> <span>bb</span>` gives the first span 18 px. Where the fragment starts: an inline box whose
                // content on this line starts inside that removed end space (an empty box after `before `, a split
                // box's empty first part) sits where the space was removed, not after it (WebKit `before
                // <span><div/></span>`: the part at x 42, not 46).
                var xs = s
                if collapsesSpaces {
                    var hangStart = lineEnd
                    // preserved spaces (a `pre-wrap` `<code>` in a normal paragraph) hang but are not removed — they
                    // stay in the box (WebKit: `Int, UInt, ` 9.6 px wider).
                    while hangStart > lineStart,
                          (isCollapsibleAt(hangStart - 1) && !Self.preservesSpaces(whiteSpaceOfChar(hangStart - 1)))
                            || Self.isZeroWidthMarker(chars.character(at: hangStart - 1)) {
                        hangStart -= 1
                    }
                    if e > hangStart { e = max(s, hangStart) }
                    if e == s, entry.isElement == false { continue }
                    if entry.isElement, s > hangStart, e == s { xs = hangStart; e = hangStart }
                }
                // justification and right-to-left runs.
                let extent = rubyAwareExtent(entry.node, entry.isElement, lineBox, xs, max(e, xs))
                let left = origin.x + lineBox.x + extent.x
                // the hyphen belongs to the boxes holding the soft hyphen.
                let width = max(0, extent.width)
                    + (lineBox.hyphenIndex >= s && lineBox.hyphenIndex < max(e, s) ? lineBox.hyphenWidth : 0)
                perNode[entry.node.id, default: []].append(CGRect(
                    x: left, y: origin.y + lineBox.y, width: width, height: lineBox.height
                ))
                if !entry.isElement { inlineLineBaselines[entry.node.id] = lineBox.ascent }
                guard entry.isElement else { continue }
                // §10.8.1: the box's own baseline.
                let entryBaseline = (entry.alignRoot >= 0 && entry.alignRoot < lineBox.rootBaselines.count
                    ? origin.y + lineBox.y + lineBox.rootBaselines[entry.alignRoot]
                    : baselineY) - entry.shift
                var top = entryBaseline - entry.ascent - entry.padTop
                var height = entry.ascent + entry.descent + entry.padTop + entry.padBottom
                // CSS 2.2 §9.4.2: a line box with no content is zero-height and treated as not existing; an empty
                // inline on it has no content area either — CSSOM View reports it 0x0 at the line's top (it was 11
                // tall, `ascent` above the line).
                if lineBox.height == 0, lineBox.ascent == 0 {
                    top = origin.y + lineBox.y
                    height = 0
                }
                // §10.3.1: the margins sit outside the border box, on the first
                // and last fragment only.
                let mIn = lineStart <= entry.start ? entry.marginIn : 0
                let mOut = entry.end <= lineEnd ? entry.marginOut : 0
                paintPerNode[entry.node.id, default: []].append(CGRect(
                    x: left + mIn, y: top, width: max(0, width - mIn - mOut), height: max(0, height)
                ))
            }
        }
        for (id, rects) in perNode {
            fragmentRects[id] = rects
        }
        for (id, boxes) in paintPerNode {
            inlinePaintBoxes[id] = boxes
            // An inline element's own box, not the whole run's rect. Every `<a>`/`<span>`/`<code>` used to report the
            // run rect (335x60 for a product site's `a.ribbon-link.more`, 1757x578 for a reference site's
            // `span.linenos`), which is also why none of them could be painted or hit-tested individually.
            if var union = boxes.first {
                for box in boxes.dropFirst() { union = union.union(box) }
                results[id] = union
            }
        }

        // ---- place the atomic boxes --------------------------------------------
        for atomic in atomics {
            guard let lineBox = lineBoxes.first(where: {
                atomic.index >= $0.range.location && atomic.index < $0.range.location + $0.range.length
            }) else { continue }
            let xOffset = visualExtent(lineBox, atomic.index, atomic.index + 1).x
            let h = atomic.size.height
            // CSS 2.2 §10.8.1: the box's baseline is its raise above its alignment root's baseline — the line's, or its
            // top/bottom subtree's once that was aligned to the line box.
            let rootBaseline = atomic.alignRoot >= 0 && atomic.alignRoot < lineBox.rootBaselines.count
                ? lineBox.rootBaselines[atomic.alignRoot] : lineBox.ascent
            let y = origin.y + lineBox.y + rootBaseline - atomic.shift - atomic.ascent
            let box = resolveBoxModel(style: atomic.style, availableWidth: availableWidth)
            // CSS 2.2 §9.4.3: `position: relative` shifts the box after line layout. `layoutInlineBlock` already
            // applied the offset to the measured rect, so the target must carry it too or this shift cancels it.
            let rel = relativeOffset(of: atomic.node, availableWidth: max(0, availableWidth))
            let targetOrigin = CGPoint(x: origin.x + lineBox.x + xOffset + rel.width, y: y + rel.height)

            if let rect = results[atomic.node.id] {
                // The box was already laid out at the origin during measurement;
                // shift the whole subtree instead of laying it out a second time
                // (a second pass would be exponential for nested inline-blocks).
                do {
                    let dx = targetOrigin.x + box.marginLeft - rect.origin.x
                    let dy = targetOrigin.y + box.marginTop - rect.origin.y
                    if abs(dx) > 0.01 || abs(dy) > 0.01 {
                        offsetSubtree(atomic.node, dx: dx, dy: dy)
                        shiftQueuedStaticOrigins(inside: atomic.node, since: absQueueStart, dx: dx, dy: dy)
                    }
                    fragmentRects[atomic.node.id] = [results[atomic.node.id] ?? rect]
                    inlineLineBaselines[atomic.node.id] = origin.y + lineBox.y + lineBox.ascent
                        - (results[atomic.node.id] ?? rect).minY
                }
            } else {
                let frame = CGRect(
                    x: targetOrigin.x + box.marginLeft,
                    y: targetOrigin.y + box.marginTop,
                    width: max(0, atomic.size.width - box.marginLeft - box.marginRight),
                    height: max(0, h - box.marginTop - box.marginBottom)
                )
                results[atomic.node.id] = frame
                fragmentRects[atomic.node.id] = [frame]
                inlineLineBaselines[atomic.node.id] = origin.y + lineBox.y + lineBox.ascent - frame.minY
            }
        }

        if !rubyColumns.isEmpty { placeRubyAnnotations() }

        // CSS 2.2 §10.3.7 / §10.6.4 static position of an absolutely positioned box met inside an inline box: where it
        // was met on its line (the line top), not the run origin.
        func placeOutOfFlowMarks() {
            for mark in outOfFlowMarks {
                guard let lineBox = lineBoxes.first(where: {
                    mark.index < $0.range.location + $0.range.length
                }) ?? lineBoxes.last else {
                    placeMarksWithoutLines()   // no line box at all
                    break
                }
                let at = min(max(mark.index, lineBox.range.location), lineBox.range.location + lineBox.range.length)
                let x = origin.x + lineBox.x + visualExtent(lineBox, at, at).x
                updateQueuedStaticOrigin(of: mark.node, to: CGPoint(x: x, y: origin.y + lineBox.y))
            }
        }
        if !outOfFlowMarks.isEmpty { placeOutOfFlowMarks() }

        // §9.4.3: relatively positioned non-replaced inline boxes.
        applyInlineBoxRelativeOffsets(elementRanges, availableWidth: max(0, availableWidth))
        // §10.1.4: a positioned inline box is the containing block of the out-of-flow boxes met inside it.
        if deferredAbsolutes.count > absQueueStart {
            placeAbsolutesInPositionedInlines(since: absQueueStart, parentNode: parentNode)
        }

        // ---- run rect (compat: every non-atomic node keeps the run rect) --------
        let useAvailableWidth = availableWidth.isFinite && availableWidth < 1e7
        let runWidth = useAvailableWidth ? max(maxLineWidth, availableWidth) : maxLineWidth
        let runFrame = CGRect(origin: origin, size: CGSize(width: runWidth, height: cursorY))
        // Floats are out of flow: they keep their own box, not the run's.
        let atomicIDs = outOfRunIDs(atomics, runFloats)
        // The renderer paints a run as one label and needs the run's frame for
        // it; inline *elements* now carry their own box in `results`, so the run
        // frame is published separately, keyed by every top-level member.
        for node in nodes where !atomicIDs.contains(node.id) {
            // A `display: none` member generates no box at all.
            if isDisplayNoneElement(node) { continue }
            // An out-of-flow member has its own box.
            if isOutOfFlowElement(node) { continue }
            runFrames[node.id] = runFrame
            // (a `<br>` has its own box — `publishLineBreakBox`)
            if node.nodeType != .element
                || (inlinePaintBoxes[node.id] == nil && (node.tagName != "br" || results[node.id] == nil)) {
                results[node.id] = runFrame
            }
        }
        noteAtomicRunBoxes(nodes, atomicIDs: atomicIDs, runFrame: runFrame)

        // Overflow 4 §5 legacy `-webkit-line-clamp` (the style keeps it only on a vertical `-webkit-box`, laid
        // out as a block): the box's content ends after its Nth line; later lines are laid out but overflow (the
        // painter drops them and puts the ellipsis on line N).
        if let clamp = parentStyle.lineClamp, clamp > 0, lineBoxes.count > clamp {
            let last = lineBoxes[clamp - 1]
            return CGSize(width: maxLineWidth, height: last.y + last.height)
        }
        return CGSize(width: maxLineWidth, height: cursorY)
    }

    // MARK: - Alignment and bidi

    /// The physical alignment of one line box (Text 3 §6.1, §6.3).
    static func physicalLineAlign(textAlign: CSSTextAlign?, logical: CSSTextAlignLogical?,
                                  last: CSSTextAlignLast?, isLastLine: Bool, rtl: Bool) -> CSSTextAlign {
        enum A { case start, end, left, right, center, justify }
        var a: A
        if let logical {
            a = logical == .start ? .start : .end
        } else {
            switch textAlign {
            case .none: a = .start
            case .some(.left): a = .left
            case .some(.right): a = .right
            case .some(.center): a = .center
            case .some(.justify): a = .justify
            }
        }
        if isLastLine {
            if let last {
                switch last {
                case .start: a = .start
                case .end: a = .end
                case .left: a = .left
                case .right: a = .right
                case .center: a = .center
                case .justify: a = .justify
                }
            } else if a == .justify {
                a = .start
            }
        }
        switch a {
        case .start: return rtl ? .right : .left
        case .end: return rtl ? .left : .right
        case .left: return .left
        case .right: return .right
        case .center: return .center
        case .justify: return .justify
        }
    }

    /// The run's typesetter with its paragraph base direction set from the
    /// block's `direction` (Writing Modes 3 §2.1) instead of CoreText's
    /// first-strong-character guess (`unicode-bidi: plaintext` keeps that).
    ///
    /// CoreText ignores explicit embeddings (the `unicode-bidi` writing-direction
    /// attribute) once `kCTTypesetterOptionForcedEmbeddingLevel` is set, and it
    /// does not reliably honour a *nested* writing-direction array (`[RTL
    /// embedding, RTL override]` from the start of a paragraph is ignored), so:
    /// with no `unicode-bidi` box in the run the base level is forced; with one,
    /// every range carries exactly one level (the innermost box's) and an RTL
    /// block fills the rest with an RTL embedding.
    static func makeBidiTypesetter(_ text: NSMutableAttributedString, rtl: Bool, plaintext: Bool) -> CTTypesetter {
        let full = NSRange(location: 0, length: text.length)
        var hasEmbeddings = false
        text.enumerateAttribute(.writingDirection, in: full, options: []) { value, _, stop in
            if value != nil { hasEmbeddings = true; stop.pointee = true }
        }
        if !plaintext, hasEmbeddings, rtl {
            applyBidiEmbedding(text, full, rtl: true, unicodeBidi: .embed)
        }
        let resolved = CoreTextMeasurer.resolveWordSpacing(text)
        guard !plaintext, rtl || (!hasEmbeddings && containsStrongRTL(text.string as NSString)) else {
            return CTTypesetterCreateWithAttributedString(resolved)
        }
        // The base direction is the paragraph style's `baseWritingDirection`,
        // **not** `kCTTypesetterOptionForcedEmbeddingLevel`: a forced level puts
        // every character at that level, i.e. switches the bidi algorithm off —
        // in an RTL block `abc def` came out as `fed cba`, and in an LTR block a
        // Hebrew word kept its logical order. With the base direction set, LTR
        // runs keep their order inside an RTL paragraph (probed on CoreText:
        // `abc def` rtl → one L run; `אב aa.` ltr → R run `בא` then `aa.`).
        let based = NSMutableAttributedString(attributedString: resolved)
        setBaseWritingDirection(based, rtl: rtl)
        return CTTypesetterCreateWithAttributedString(based)
    }

    /// Sets `baseWritingDirection` on every paragraph style of `text` (adding
    /// one where a range has none), which is how CoreText takes the paragraph
    /// embedding level (UAX #9 P3 override) without disabling the algorithm.
    static func setBaseWritingDirection(_ text: NSMutableAttributedString, rtl: Bool) {
        let direction: NSWritingDirection = rtl ? .rightToLeft : .leftToRight
        let full = NSRange(location: 0, length: text.length)
        var edits: [(NSRange, NSParagraphStyle)] = []
        text.enumerateAttribute(.paragraphStyle, in: full, options: []) { value, range, _ in
            let ps = ((value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle)
                ?? NSMutableParagraphStyle()
            ps.baseWritingDirection = direction
            edits.append((range, ps))
        }
        for (range, ps) in edits { text.addAttribute(.paragraphStyle, value: ps, range: range) }
    }

    /// A strong right-to-left character (Hebrew, Arabic, Syriac, Thaana, NKo…,
    /// their presentation forms, RLM/RLE/RLO/RLI).
    static func containsStrongRTL(_ ns: NSString) -> Bool {
        for i in 0..<ns.length {
            let c = ns.character(at: i)
            if (c >= 0x0590 && c <= 0x08FF) || (c >= 0xFB1D && c <= 0xFDFF) || (c >= 0xFE70 && c <= 0xFEFC)
                || c == 0x200F || c == 0x202B || c == 0x202E || c == 0x2067 { return true }
        }
        return false
    }

    /// Writing Modes 3 §2.2: `unicode-bidi: embed|isolate` opens an embedding
    /// in the box's direction, `bidi-override|isolate-override` an override,
    /// expressed as CoreText's writing-direction attribute on the ranges of the
    /// box that no inner box has claimed (the innermost level wins; CoreText has
    /// no isolates, so an isolate is approximated by an embedding).
    static func applyBidiEmbedding(_ text: NSMutableAttributedString, _ range: NSRange,
                                   rtl: Bool, unicodeBidi: CSSUnicodeBidi) {
        let override = unicodeBidi == .bidiOverride || unicodeBidi == .isolateOverride
        guard override || unicodeBidi == .embed || unicodeBidi == .isolate else { return }
        let level = (rtl ? NSWritingDirection.rightToLeft : NSWritingDirection.leftToRight).rawValue
            | (override ? NSWritingDirectionFormatType.override : NSWritingDirectionFormatType.embedding).rawValue
        var gaps: [NSRange] = []
        text.enumerateAttribute(.writingDirection, in: range, options: []) { value, sub, _ in
            if value == nil { gaps.append(sub) }
        }
        for sub in gaps { text.addAttribute(.writingDirection, value: [NSNumber(value: level)], range: sub) }
    }

    /// True when a line holds a right-to-left glyph run.
    static func lineHasRTLRuns(_ line: CTLine) -> Bool {
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { return false }
        for run in runs where CTRunGetStatus(run).contains(.rightToLeft) { return true }
        return false
    }

    /// The visual extent of the glyphs of `[s, e)` on a line (x from the line origin, width), or nil when none of them
    /// has a where string index `i` starts on a left-to-right line — the left edge of the first glyph at or after `i`
    /// (the leftmost, for a reordered cluster), or the line's advance past the last glyph.
    /// `CTLineGetOffsetForStringIndex` is a *caret*: it splits the `.kern` a character carries (the
    /// letter-/word-spacing CSS adds after it) half to each side of the boundary, and leaves it out at the line end;
    /// CSS keeps it with the character, so a fragment boundary sits after the whole spacing. Zero-width markers have no
    /// glyph and land on the next glyph (or the line end).
    static func glyphStartOffset(_ line: CTLine, _ i: Int) -> CGFloat {
        var best = CGFloat.greatestFiniteMagnitude
        if let runs = CTLineGetGlyphRuns(line) as? [CTRun] {
            for run in runs {
                let r = CTRunGetStringRange(run)
                if r.location + r.length <= i { continue }
                let n = CTRunGetGlyphCount(run)
                guard n > 0 else { continue }
                var idx = [CFIndex](repeating: 0, count: n)
                var pos = [CGPoint](repeating: .zero, count: n)
                CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &idx)
                CTRunGetPositions(run, CFRange(location: 0, length: 0), &pos)
                for g in 0..<n where idx[g] >= i && pos[g].x < best { best = pos[g].x }
            }
        }
        if best == .greatestFiniteMagnitude {
            return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        }
        return best
    }

    static func glyphExtent(_ line: CTLine, _ s: Int, _ e: Int) -> (x: CGFloat, width: CGFloat)? {
        guard e > s, let runs = CTLineGetGlyphRuns(line) as? [CTRun] else {
            return e > s ? nil : (CTLineGetOffsetForStringIndex(line, s, nil), 0)
        }
        var minX = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        for run in runs {
            let n = CTRunGetGlyphCount(run)
            guard n > 0 else { continue }
            let r = CTRunGetStringRange(run)
            if r.location >= e || r.location + r.length <= s { continue }
            var idx = [CFIndex](repeating: 0, count: n)
            var pos = [CGPoint](repeating: .zero, count: n)
            var adv = [CGSize](repeating: .zero, count: n)
            CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &idx)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &pos)
            CTRunGetAdvances(run, CFRange(location: 0, length: 0), &adv)
            for g in 0..<n where idx[g] >= s && idx[g] < e {
                minX = min(minX, pos[g].x)
                maxX = max(maxX, pos[g].x + adv[g].width)
            }
        }
        guard minX <= maxX else { return nil }
        return (minX, maxX - minX)
    }

    // MARK: - Text 3 §7.1 text-indent in intrinsic widths

    /// Whether `text-indent` applies to a line (Text 3 §7.1): the block's first
    /// formatted line, and with `each-line` a line after a forced break;
    /// `hanging` inverts the choice.
    static func textIndentApplies(firstFormattedLine: Bool, afterForcedBreak: Bool,
                                  hanging: Bool, eachLine: Bool) -> Bool {
        let would = firstFormattedLine || (eachLine && afterForcedBreak)
        return hanging ? !would : would
    }

    /// The max-content width of one inline run of a block container whose
    /// `text-indent` is `indent` (px; a percentage resolves against the zero
    /// intrinsic base). Every line of a max-content layout is a paragraph (a
    /// forced break starts the next one), and each carries its own indent, so
    /// the width is the widest `paragraph + indent` — WebKit's
    /// `IntrinsicWidthHandler` lays the lines out the same way. A plain-text
    /// run is measured per paragraph; a run with inline elements keeps the
    /// one-number measurement with the first line's indent.
    @inline(never)
    func indentedMaxContentWidthOfInlineRun(_ nodes: [HNode], indent: CGFloat, hanging: Bool,
                                            eachLine: Bool, firstFormattedLine: Bool,
                                            depth: Int) -> CGFloat {
        guard indent != 0 else { return maxContentWidthOfInlineRun(nodes, depth: depth) }
        let firstIndent = Self.textIndentApplies(firstFormattedLine: firstFormattedLine, afterForcedBreak: false,
                                                 hanging: hanging, eachLine: eachLine) ? indent : 0
        guard !inlineRunNeedsIFC(nodes) else {
            return maxContentWidthOfInlineRun(nodes, depth: depth) + firstIndent
        }
        let attr = NSMutableAttributedString()
        collectAttributedTextForMaxContent(nodes: nodes, into: attr)
        guard attr.length > 0 else { return 0 }
        let ns = attr.string as NSString
        let laterIndent = Self.textIndentApplies(firstFormattedLine: false, afterForcedBreak: true,
                                                 hanging: hanging, eachLine: eachLine) ? indent : 0
        var widest: CGFloat = 0
        var start = 0
        var paragraph = 0
        while start <= ns.length {
            let nl = ns.range(of: "\n", options: [], range: NSRange(location: start, length: ns.length - start))
            let end = nl.location == NSNotFound ? ns.length : nl.location
            if end > start {
                let w = textMeasurer.maxContentWidth(
                    attributed: attr.attributedSubstring(from: NSRange(location: start, length: end - start))).width
                widest = max(widest, w + (paragraph == 0 ? firstIndent : laterIndent))
            }
            if nl.location == NSNotFound { break }
            start = end + 1
            paragraph += 1
        }
        return widest
    }

    /// The min-content width of a block container's children when its
    /// `text-indent` is not zero (CSS Sizing 3 §5.1 + Text 3 §7.1): at
    /// min-content every soft wrap opportunity is taken, so each unbreakable
    /// segment is a line of its own, and the indented lines are the first
    /// formatted line and, with `each-line`, a line after a forced break
    /// (`hanging`: all the others). WebKit: `aaaa bb` with `20px` is 44, with
    /// `20px hanging` 32, with `-10px` 14. Children are grouped like
    /// `measureMaxContentWidth` does; block children measure themselves (the
    /// indent is inherited, so theirs is their own business).
    @inline(never)
    func indentedMinContentWidthOfChildren(_ node: HNode, indent: CGFloat, hanging: Bool,
                                           eachLine: Bool, depth: Int) -> CGFloat {
        var widest: CGFloat = 0
        var firstFormattedLine = true
        for group in groupChildren(PseudoElementStore.shared.flowChildren(of: node), styleMap: styleMap) {
            switch group.group {
            case .block(let child):
                guard let cs = styleMap[child.id]?.style else { continue }
                if cs.display == .none || cs.position == .absolute || cs.position == .fixed { continue }
                if child.nodeType == .comment { continue }
                if let t = child.tagName, Self.skipTags.contains(t) { continue }
                widest = max(widest, measureMinContentWidth(child, style: cs, depth: depth + 1))
                if !cs.isFloatingBox { firstFormattedLine = false }
            case .inlineRun(let allNodes):
                let nodes = allNodes.filter { n in
                    if n.nodeType == .comment { return false }
                    guard n.nodeType == .element else { return true }
                    if let t = n.tagName, Self.skipTags.contains(t) { return false }
                    let ns = styleMap[n.id]?.style
                    return ns?.display != CSSDisplay.none && ns?.position != .absolute && ns?.position != .fixed
                }
                if nodes.isEmpty || isWhitespaceOnlyInlineRun(nodes) { continue }
                widest = max(widest, indentedMinContentWidthOfInlineRun(
                    nodes, parentNode: node, indent: indent, hanging: hanging, eachLine: eachLine,
                    firstFormattedLine: firstFormattedLine, depth: depth))
                firstFormattedLine = false
            }
        }
        return widest
    }

    /// One inline run's share of `indentedMinContentWidthOfChildren`. A
    /// plain-text run is cut into its unbreakable segments with the same
    /// opportunities the inline formatter breaks at (`isBreakOpportunity`,
    /// `keep-all`, `break-all`/`anywhere` ⇒ every grapheme); a run with inline
    /// elements puts the first line's indent on its first member's min-content
    /// and the continuation indent on the rest.
    @inline(never)
    func indentedMinContentWidthOfInlineRun(_ nodes: [HNode], parentNode: HNode, indent: CGFloat,
                                            hanging: Bool, eachLine: Bool, firstFormattedLine: Bool,
                                            depth: Int, elementsAsText: Bool = false) -> CGFloat {
        let firstIndent = Self.textIndentApplies(firstFormattedLine: firstFormattedLine, afterForcedBreak: false,
                                                 hanging: hanging, eachLine: eachLine) ? indent : 0
        let breakIndent = Self.textIndentApplies(firstFormattedLine: false, afterForcedBreak: true,
                                                 hanging: hanging, eachLine: eachLine) ? indent : 0
        let softIndent = Self.textIndentApplies(firstFormattedLine: false, afterForcedBreak: false,
                                                hanging: hanging, eachLine: eachLine) ? indent : 0
        if !elementsAsText, inlineRunNeedsIFC(nodes) {
            var widest: CGFloat = 0
            for (i, n) in nodes.enumerated() {
                let ns = styleMap[n.id]?.style ?? ResolvedStyle()
                let w = measureMinContentWidth(n, style: ns, depth: depth + 1)
                widest = max(widest, w + (i == 0 ? firstIndent : softIndent))
            }
            return widest
        }
        let built = NSMutableAttributedString()
        collectAttributedTextForMeasurement(nodes: nodes, into: built)
        guard built.length > 0 else { return 0 }
        let attr = CoreTextMeasurer.resolveWordSpacing(built)
        let ns = attr.string as NSString
        let breakView = Self.inlineBreakView(attr)   // inline box edges are transparent
        let parentBoxed = styleMap[parentNode.id]
        let ws = parentBoxed?.style.whiteSpace ?? .normal
        let wraps = !(ws == .nowrap || ws == .pre)
        let wb = parentBoxed?.style.wordBreak ?? .normal
        let ow = parentBoxed?.style.overflowWrap ?? .normal
        let anywhere = ow == .anywhere || wb == .breakAll || wb == .breakWord
        let keepAll = wb == .keepAll
        func segmentWidth(_ s: Int, _ e: Int) -> CGFloat {
            guard e > s else { return 0 }
            let sub = attr.attributedSubstring(from: NSRange(location: s, length: e - s))
            let line = CTLineCreateWithAttributedString(sub)
            let typo = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            return max(0, typo - CoreTextMeasurer.hangingWhitespaceWidth(line, in: sub.string as NSString))
        }
        var widest: CGFloat = 0
        var segStart = 0
        var lineIndent = firstIndent
        var i = 1
        while i <= ns.length {
            let atEnd = i == ns.length
            let forced = !atEnd && ns.character(at: i - 1) == 0x0A
            var cut = atEnd || forced
            if !cut, wraps {
                cut = anywhere ? ns.rangeOfComposedCharacterSequence(at: i).location == i
                    : Self.isBreakOpportunity(in: ns, view: breakView, at: i, keepAll: keepAll)
            }
            if cut {
                let e = forced ? i - 1 : i
                let w = segmentWidth(segStart, e)
                if w > 0 { widest = max(widest, w + lineIndent) }
                segStart = i
                lineIndent = forced ? breakIndent : softIndent
            }
            i += 1
        }
        return widest
    }

    /// CSS Sizing 3 §5.1 / Text 3 §5.1: the min-content width of an inline run is its widest *unbreakable segment*, and
    /// a segment runs across inline-element boundaries — `AI Rank:&nbsp;<b>12</b>` in a `white-space: nowrap` badge is
    /// one segment (a page's game tables, 2026-10-06), `aa<b>bb</b>` is `aabb`, and so are adjacent text nodes (`248`
    /// `/` `66` from React is `248/66`). The per-child path of `measureMinContentWidth` takes the widest *child*, which
    /// cuts at every element edge. This measures each inline run of `node` that holds inline elements as one string
    /// (inline padding/border/margin included, `<br>` forced breaks, `<wbr>`), cut at the inline formatter's break
    /// opportunities (`indentedMinContentWidthOfInlineRun`, indent 0). Only runs whose elements are plain non-atomic
    /// inlines with the container's `white-space` / `word-break` / `overflow-wrap` / `line-break` qualify (a nested
    /// nowrap span, an inline-block, a replaced box, a float keep the per-child path). Returns the widest qualifying
    /// run and the run members it covered, nil when none qualified.
    @inline(never)
    func inlineRunsMinContentAsText(_ node: HNode, depth: Int) -> (width: CGFloat, covered: Set<UUID>)? {
        guard let ps = styleMap[node.id]?.style else { return nil }
        let children = node.flatTreeChildren
        guard children.count > 1 || children.first?.nodeType == .element else { return nil }
        func qualifies(_ run: [HNode]) -> Bool {
            var hasElement = false
            var stack = run
            var visited = 0
            var textLength = 0   // one CTLine per segment: long runs keep the cheaper per-child path
            while let n = stack.popLast() {
                visited += 1
                if visited > 256 { return false }
                switch n.nodeType {
                case .text:
                    textLength += n.textContent?.utf16.count ?? 0
                    if textLength > 1024 { return false }
                case .comment:
                    continue
                case .element:
                    guard let tag = n.tagName else { return false }
                    if Self.skipTags.contains(tag) || Self.textSkipTags.contains(tag) { continue }
                    if tag == "br" || tag == "wbr" { hasElement = true; continue }
                    guard let cs = styleMap[n.id]?.style else { return false }
                    if cs.display == .none { continue }
                    guard cs.display == .inline, !cs.isFloatingBox,
                          cs.position != .absolute, cs.position != .fixed,
                          !usesReplacedSizing(n), !Self.replacedElements.contains(tag),
                          !isSizedFormControl(n),
                          cs.whiteSpace == ps.whiteSpace, cs.wordBreak == ps.wordBreak,
                          cs.overflowWrap == ps.overflowWrap, cs.lineBreak == ps.lineBreak
                    else { return false }
                    hasElement = true
                    stack.append(contentsOf: n.flatTreeChildren)
                default:
                    return false
                }
            }
            return hasElement || run.count > 1
        }
        var widest: CGFloat = 0
        var covered = Set<UUID>()
        for group in groupChildren(children, styleMap: styleMap) {
            guard case .inlineRun(let allNodes) = group.group else { continue }
            let nodes = allNodes.filter { $0.nodeType != .comment }
            // Several text nodes (React's `{made}/{attempts}` is three) or any
            // inline element: the per-child path would cut between them.
            let textNodes = nodes.reduce(0) { $0 + ($1.nodeType == .text ? 1 : 0) }
            guard nodes.contains(where: { $0.nodeType == .element }) || textNodes > 1,
                  qualifies(nodes) else { continue }
            let w = indentedMinContentWidthOfInlineRun(nodes, parentNode: node, indent: 0, hanging: false,
                                                       eachLine: false, firstFormattedLine: true,
                                                       depth: depth, elementsAsText: true)
            widest = max(widest, w)
            for n in allNodes { covered.insert(n.id) }
        }
        return covered.isEmpty ? nil : (widest, covered)
    }

    /// CSS Text 3 §3 / Sizing 3 §5.1: inside a box whose content never wraps (`white-space: nowrap` / `pre` on it and
    /// on every descendant) there is no soft wrap opportunity, so its min-content lines are its max-content lines and
    /// min-content width == max-content width — an atomic inline (a bootstrap `.badge` holding an inline-block icon and
    /// `&nbsp;3PM&nbsp;T`, a page 2026-10-06) does not open a break either. Only plain inline / block / inline-block
    /// content qualifies (no flex, grid, table, ruby, float, abspos, replaced or form-control descendants, no
    /// percentage widths, no `text-indent`); at most 256 nodes are looked at.
    @inline(never)
    func nowrapSubtreeMinContentIsMaxContent(_ node: HNode, style: ResolvedStyle) -> Bool {
        func noWrap(_ ws: CSSWhiteSpace?) -> Bool { ws == .nowrap || ws == .pre }
        guard noWrap(style.whiteSpace),
              [.block, .inlineBlock, .listItem, .tableCell, .tableCaption, .inline].contains(style.display)
        else { return false }
        var stack = node.flatTreeChildren
        var visited = 0
        while let n = stack.popLast() {
            visited += 1
            if visited > 256 { return false }
            switch n.nodeType {
            case .text, .comment:
                continue
            case .element:
                guard let tag = n.tagName else { return false }
                if Self.skipTags.contains(tag) || Self.textSkipTags.contains(tag) { continue }
                if tag == "br" { continue }
                guard let cs = styleMap[n.id]?.style else { return false }
                if cs.display == .none { continue }
                guard [.block, .inlineBlock, .inline].contains(cs.display), noWrap(cs.whiteSpace),
                      !cs.isFloatingBox, cs.position != .absolute, cs.position != .fixed,
                      cs.textIndent == 0, cs.textIndentPercent == nil,
                      cs.widthPercent == nil, cs.widthCalcExpr == nil,
                      cs.maxWidthPercent == nil, cs.maxWidthCalcExpr == nil,
                      !usesReplacedSizing(n), !Self.replacedElements.contains(tag),
                      !isSizedFormControl(n), !isRubyContainer(n)
                else { return false }
                stack.append(contentsOf: n.flatTreeChildren)
            default:
                return false
            }
        }
        return true
    }

    // MARK: - Text 3 §7.1 text-indent placement

    /// `availableWidth` when it is a real containing-block width.
    func cbFiniteWidth(_ w: CGFloat) -> CGFloat? {
        (w.isFinite && w < 1e7) ? max(0, w) : nil
    }

    /// Where `text-indent` applies for a run of `parentNode`'s children.
    /// `firstFormattedLine`: nothing in flow precedes the run in its block
    /// container, so its first line is the container's first formatted line
    /// (CSS 2.2 §16.1: "the first line of an anonymous block box is only
    /// affected if it is the first child of its parent element").
    /// `afterForcedBreak`: the run starts right after a `<br>` that ended an
    /// earlier run (the `each-line` case).
    @inline(never)
    func textIndentPlacement(_ nodes: [HNode], parentNode: HNode) -> (firstFormattedLine: Bool, afterForcedBreak: Bool) {
        guard let first = nodes.first else { return (true, false) }
        var sawContent = false
        var lastWasBreak = false
        for child in parentNode.flatTreeChildren {
            if child == first { break }
            switch child.nodeType {
            case .text:
                if !isHTMLWhitespaceOnly(child.textContent ?? "") { sawContent = true; lastWasBreak = false }
            case .element:
                guard let tag = child.tagName, !CSSLayoutEngine.skipTags.contains(tag) else { continue }
                guard let st = styleMap[child.id] else { continue }
                if st.style.display == .none { continue }
                if st.style.position == .absolute || st.style.position == .fixed { continue }
                if st.style.isFloatingBox { continue }
                sawContent = true
                lastWasBreak = (tag == "br")
            default:
                continue
            }
        }
        return (!sawContent, sawContent && lastWasBreak)
    }

}

// out of line so the IFC walk's frame does not grow by another materialised `ResolvedStyle` (the walk is on the layout
// recursion path).
extension CSSLayoutEngine {
    @inline(never)
    /// Replace the static origin of the queued out-of-flow box `node` (the
    /// latest entry for it) once its place on a line is known.
    func updateQueuedStaticOrigin(of node: HNode, to origin: CGPoint) {
        if let i = deferredAbsolutes.lastIndex(where: { $0.node == node }) {
            let p = deferredAbsolutes[i]
            deferredAbsolutes[i] = PendingAbsolute(node: p.node, style: p.style, staticOrigin: origin, depth: p.depth)
        } else if let i = fixedBoxes.lastIndex(where: { $0.node == node }) {
            let p = fixedBoxes[i]
            fixedBoxes[i] = PendingAbsolute(node: p.node, style: p.style, staticOrigin: origin, depth: p.depth)
        }
    }

    func queueOutOfFlowInlineDescendant(_ node: HNode, boxed: BoxedStyle, staticOrigin: CGPoint, depth: Int) {
        let style = boxed.style
        let pending = PendingAbsolute(node: node, style: style, staticOrigin: staticOrigin, depth: depth)
        if style.position == .fixed { fixedBoxes.append(pending) } else { deferredAbsolutes.append(pending) }
    }
}
