import Foundation
import CoreGraphics
import CoreText

// MARK: - Ruby (CSS Ruby Annotation Layout 1)
//
// The model is WebKit's inline-formatting-context ruby (`RubyFormattingContext`,
// iOS 17+), which is what the reference WKWebView reports:
//
//  * `ruby` (`display: ruby`) is an ordinary inline box on the line. Its flow
//    children are cut into *columns*: the base content up to a `ruby-text`
//    child (an anonymous ruby base) plus that annotation. Base content is laid
//    out on the line like any inline content; it is unbreakable (WebKit's
//    anonymous base is `white-space: nowrap`, and html.css gives the element
//    children `ruby > :not(rb, rbc, ruby) { white-space: nowrap }`).
//  * The annotation (`rt`, `display: ruby-text`) takes no room on the line. It
//    is laid out off to the side as an atomic box, then stretched to the
//    column width and put right over (`ruby-position: over`) or under the
//    base's content box (the ruby's own font, whatever the base content is).
//  * The column is `max(base, annotation)` wide: a narrower base gets the
//    difference as trailing space at its end (`baseEndAdditionalLogicalWidth`)
//    and its content is centred in the column (`ruby-align: space-around` with
//    no justification opportunity); the annotation's content is centred the
//    same way.
//  * The base's layout bounds grow by the annotation: on the first formatted
//    line the annotation must fit inside the line box; on later lines only the
//    total height is checked, so the annotation may leak into the previous
//    line's half-leading (`adjustLayoutBoundsAndStretchAncestorRubyBase`).
//  * An annotation wider than its base overhangs the content before/after the
//    column by up to half its font size (`overhangForAnnotationBefore/After`)
//    unless it would then overlap that content (another column's annotation,
//    taller text, an atomic box). The ruby container keeps its box; the base
//    content and everything after it on the line move.
//
// `rtc` / `rb` get no special layout (WebKit: "we don't support <rb> or <rbc>";
// `rtc` and the `rt`s in it are base content). The inline formatter
// (`CSSInlineFormatting.swift`) calls into this file; nothing here is on the
// recursive layout frames.

/// One ruby column met by the inline formatting context (character indices
/// into the run's attributed string).
struct InlineRubyColumn {
    let ruby: HNode
    let annotation: HNode?
    /// First index of the base content, end of the base content, and the end
    /// of the column (after the trailing space of a base narrower than its
    /// annotation, which is one U+FFFC spacer at `baseEnd`).
    var baseStart: Int
    var baseEnd: Int
    var end: Int
    /// `max(0, annotation width - base width)`: the spacer's width.
    let extra: CGFloat
    /// The annotation's box as laid out on its own (shrink-to-fit).
    let annotationSize: CGSize
    /// Half of the annotation's font size: the most it may overhang.
    let annotationHalfEm: CGFloat
    let under: Bool
    /// The ruby container's (= the anonymous base's) content-area ascent and
    /// descent, and its used line-height.
    let ascent: CGFloat
    let descent: CGFloat
    let lineHeight: CGFloat
    let lineHeightIsNormal: Bool
    /// §10.8.1 raise / alignment root of the ruby box (as `InlineEntry`).
    let shift: CGFloat
    let alignRoot: Int
    var overhangBefore: CGFloat = 0
    var overhangAfter: CGFloat = 0

    var hasAnnotation: Bool { annotation != nil }
    /// `ruby-align: space-around` on content with no opportunity: centred.
    /// A blank base needs no alignment (WebKit `applyRubyAlignOnBaseContent`).
    var alignOffset: CGFloat { baseEnd > baseStart ? extra / 2 : 0 }

    mutating func remapAfterDeleting(_ index: Int) {
        if baseStart > index { baseStart -= 1 }
        if baseEnd > index { baseEnd -= 1 }
        if end > index { end -= 1 }
    }

    /// The base's layout bounds on a line, grown by the annotation — WebKit
    /// `RubyFormattingContext::adjustLayoutBoundsAndStretchAncestorRubyBase`.
    func layoutBounds(firstFormattedLine: Bool) -> (ascent: CGFloat, descent: CGFloat) {
        let bounds = CSSLayoutEngine.inlineBoxExtent(ascent: ascent, descent: descent, lineHeight: lineHeight)
        var la = bounds.0
        var ld = bounds.1
        guard hasAnnotation else { return (la, ld) }
        let over = under ? 0 : annotationSize.height
        let below = under ? annotationSize.height : 0
        if lineHeightIsNormal {
            // "annotation may leak into the half leading space (gap between lines)"
            let leak = firstFormattedLine ? 0 : max(0, (lineHeight - (ascent + descent)) / 2)
            la = max(ascent + over - leak, la)
            ld = max(descent + below - leak, ld)
        } else if firstFormattedLine {
            la = max(ascent + over, la)
            ld = max(descent + below, ld)
        } else if la + ld < ascent + over + descent + below {
            let needed = (ascent + over + descent + below) - (la + ld)
            if under { ld += needed } else { la += needed }
        }
        return (la, ld)
    }

    /// The annotation's top relative to the base's baseline (y down).
    var annotationTopFromBaseline: CGFloat {
        under ? descent : -ascent - annotationSize.height
    }
}

extension CSSLayoutEngine {

    /// A `display: ruby` box laid out by this file (the `ruby` element;
    /// WebKit lays `display: ruby` on any other element out as `inline`).
    @inline(never)
    func isRubyContainer(_ node: HNode) -> Bool {
        guard node.nodeType == .element, node.tagName == "ruby",
              let boxed = styleMap[node.id] else { return false }
        return boxed.style.computedDisplay == "ruby" && boxed.style.display == .inline
    }

    /// An in-flow `display: ruby-text` child: an annotation.
    @inline(never)
    func isRubyAnnotationBox(_ node: HNode) -> Bool {
        guard node.nodeType == .element, let boxed = styleMap[node.id] else { return false }
        return boxed.style.computedDisplay == "ruby-text" && boxed.style.display != .none
            && boxed.style.position != .absolute && boxed.style.position != .fixed
    }

    /// The ruby's columns: each run of base content paired with the
    /// annotation that follows it (Ruby 1 §2.2 pairing, one annotation level).
    /// Comments are dropped; base content after the last annotation is a
    /// column without one.
    @inline(never)
    func rubyColumnsOfChildren(_ ruby: HNode) -> [(base: [HNode], annotation: HNode?)] {
        var out: [(base: [HNode], annotation: HNode?)] = []
        var base: [HNode] = []
        for child in PseudoElementStore.shared.flowChildren(of: ruby) {
            if child.nodeType == .comment { continue }
            if isRubyAnnotationBox(child) {
                out.append((base, child))
                base = []
            } else {
                base.append(child)
            }
        }
        if !base.isEmpty { out.append((base, nil)) }
        return out
    }

    /// Lays an annotation box out on its own at the zero origin (it is moved
    /// over its base once the line is known): (margin-box size, half its font
    /// size). Out of line: the `ResolvedStyle` copy stays in this frame.
    @inline(never)
    func layoutRubyAnnotation(_ rt: HNode, availableWidth: CGFloat, depth: Int) -> (size: CGSize, halfEm: CGFloat) {
        let style = styleMap[rt.id]?.style ?? ResolvedStyle()
        let size = layoutInlineBlock(rt, style: style, availableWidth: availableWidth,
                                     parentContentOrigin: .zero, depth: depth)
        return (size, max(0, style.fontSize ?? 16) / 2)
    }

    /// Typographic width of `[s, e)` of an attributed string.
    static func rubyBaseWidth(_ text: NSAttributedString, _ s: Int, _ e: Int) -> CGFloat {
        guard e > s, e <= text.length else { return 0 }
        let line = CTLineCreateWithAttributedString(text.attributedSubstring(from: NSRange(location: s, length: e - s)))
        return max(0, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
    }

    /// Soft wrap opportunities in and around ruby columns: none inside a
    /// column (its base is `nowrap`); next to a column's trailing spacer
    /// (U+FFFC, which UAX #14 would break around) the characters on either
    /// side decide. nil = no ruby rule applies at `i`.
    static func rubyBreakDecision(_ columns: [InlineRubyColumn], chars: NSString, at i: Int) -> Bool? {
        for c in columns where i > c.baseStart && i < c.end { return false }
        func isSpacer(_ k: Int) -> Bool {
            columns.contains { $0.extra > 0 && $0.baseEnd == k }
        }
        guard (i > 0 && isSpacer(i - 1)) || (i < chars.length && isSpacer(i)) else { return nil }
        var a = i - 1
        while a >= 0, isSpacer(a) || isZeroWidthMarker(chars.character(at: a)) { a -= 1 }
        var b = i
        while b < chars.length, isSpacer(b) || isZeroWidthMarker(chars.character(at: b)) { b += 1 }
        guard a >= 0, b < chars.length else { return nil }
        let pair = NSString(characters: [chars.character(at: a), chars.character(at: b)], length: 2)
        return isBreakOpportunity(in: pair, at: 1)
    }

    /// Every annotated column on the line `[s, e)` adds its grown layout
    /// bounds (out of line: the inline formatter is on the recursion path).
    @inline(never)
    static func addRubyLineContributions(_ columns: [InlineRubyColumn], _ s: Int, _ e: Int,
                                         _ firstFormattedLine: Bool, _ aligner: inout InlineLineAligner) {
        for c in columns where c.hasAnnotation && c.baseStart < e && c.end > s {
            let b = c.layoutBounds(firstFormattedLine: firstFormattedLine)
            aligner.add(ascent: b.ascent, descent: b.descent, shift: c.shift, root: c.alignRoot)
        }
    }

    /// Strict overlap (touching edges do not count).
    static func rubyRectsOverlap(_ a: CGRect, _ b: CGRect) -> Bool {
        a.minX < b.maxX - 0.01 && b.minX < a.maxX - 0.01 && a.minY < b.maxY - 0.01 && b.minY < a.maxY - 0.01
    }

    // MARK: Intrinsic widths

    /// The ruby's text for the max-content measurers
    /// (`collectSingleNodeText`): base content plus, for a base narrower than
    /// its annotation, the difference as a spacer — the same trailing space
    /// the inline formatter puts on the line.
    @inline(never)
    func appendRubyTextForMeasurement(_ ruby: HNode, into result: NSMutableAttributedString,
                                      collapser: inout InlineWhitespaceCollapser) {
        let edges = inlineBoxHorizontalEdges(styleMap[ruby.id])
        if edges.lead != 0 { result.append(Self.inlineEdgeSpacer(edges.lead, edge: Self.inlineEdgeStart)) }
        for column in rubyColumnsOfChildren(ruby) {
            let start = result.length
            for node in column.base { collectSingleNodeText(node, into: result, collapser: &collapser) }
            if let rt = column.annotation {
                let extra = rubyAnnotationMaxContentWidth(rt) - Self.rubyBaseWidth(result, start, result.length)
                if extra > 0 { result.append(Self.inlineEdgeSpacer(extra)) }
            }
        }
        if edges.trail != 0 { result.append(Self.inlineEdgeSpacer(edges.trail)) }
    }

    /// Min-content of a ruby: every column is unbreakable, so its widest
    /// column (`max(base, annotation)`), plus the box's own edges.
    @inline(never)
    func rubyMinContentWidth(_ ruby: HNode, depth: Int) -> CGFloat {
        guard depth < maxDepth else { return 0 }
        var widest: CGFloat = 0
        for column in rubyColumnsOfChildren(ruby) {
            let attr = NSMutableAttributedString()
            var collapser = InlineWhitespaceCollapser()
            for node in column.base { collectSingleNodeText(node, into: attr, collapser: &collapser) }
            var w = attr.length > 0 ? textMeasurer.maxContentWidth(attributed: attr).width : 0
            if let rt = column.annotation { w = max(w, rubyAnnotationMaxContentWidth(rt)) }
            widest = max(widest, w)
        }
        let edges = inlineBoxHorizontalEdges(styleMap[ruby.id])
        return widest + edges.lead + edges.trail
    }

    @inline(never)
    private func rubyAnnotationMaxContentWidth(_ rt: HNode) -> CGFloat {
        let style = styleMap[rt.id]?.style ?? ResolvedStyle()
        return measureMaxContentWidth(rt, style: style, depth: 1)
            + (style.marginAutoLeft ? 0 : style.margin.left) + (style.marginAutoRight ? 0 : style.margin.right)
    }
}
