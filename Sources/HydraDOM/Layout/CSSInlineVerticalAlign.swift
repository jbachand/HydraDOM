import Foundation
import CoreText
import CoreGraphics
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Vertical alignment of inline-level boxes (CSS 2.2 §10.8.1)
//
// The inline formatting context (`CSSInlineFormatting.swift`) gives every inline box on a line a *raise*: how far its
// baseline sits above the baseline of its alignment root. The alignment root is the line's root inline box (the strut),
// or — for a box inside a `vertical-align: top | bottom` subtree — that subtree's top box, which is aligned to the line
// box itself once the baseline group's height is known (§10.8.1's two passes; WebKit's `adjustMaxAscentAndDescent`).
//
// Raises nest: a `super` box inside a `super` span is raised twice, because
// each raise is measured from the *parent* box's baseline.

extension CSSLayoutEngine {

    /// The parent-box metrics `vertical-align` is measured against: its content
    /// area (the ceil'd ascent/descent of its first available font, as the line
    /// box model uses everywhere), its font size (`sub`/`super`) and its
    /// x-height (`middle`).
    struct InlineAlignParent {
        let ascent: CGFloat
        let descent: CGFloat
        let fontSize: CGFloat
        let xHeight: CGFloat
    }

    /// Metrics of the parent inline box (or of the block's strut).
    /// Out of line on purpose: the IFC is on the layout recursion path.
    @inline(never)
    func inlineAlignParent(_ boxed: BoxedStyle?, measurer: CoreTextMeasurer) -> InlineAlignParent {
        let size = boxed?.style.fontSize ?? 16
        guard size > 0 else { return InlineAlignParent(ascent: 0, descent: 0, fontSize: 0, xHeight: 0) }
        // at the used size of `font-size-adjust`.
        let uiFont = CoreTextMeasurer.sizeAdjusted(measurer.buildFont(fontFamily: boxed?.style.fontFamily,
                                                                      fontWeight: boxed?.style.fontWeight,
                                                                      fontStyle: boxed?.style.fontStyle,
                                                                      size: size),
                                                   adjust: boxed?.style.fontSizeAdjust)
        let font = uiFont as CTFont
        // WebKit's x-height is the glyph box of "x" (`FontCocoa` measures it), not the OS/2 table value —
        // `FontMetrics.relativeUnits` measures it that way, on the face layout uses.
        let ex = FontMetrics.relativeUnits(of: uiFont).ex
        return InlineAlignParent(ascent: FontMetrics.contentAscent(font),
                                 descent: FontMetrics.contentDescent(font),
                                 fontSize: size, xHeight: ex)
    }

    /// True when `vertical-align` aligns the box to the line box (`top` /
    /// `bottom`) rather than to its parent's baseline.
    static func alignsToLineBox(_ style: ResolvedStyle) -> Bool {
        style.verticalAlignLength == nil && style.verticalAlignPercent == nil
            && (style.verticalAlign == .top || style.verticalAlign == .bottom)
    }

    /// True when the box's baseline is its parent's (no raise to compute).
    static func alignsOnParentBaseline(_ style: ResolvedStyle) -> Bool {
        style.verticalAlignLength == nil && style.verticalAlignPercent == nil
            && style.verticalAlign == .baseline
    }

    /// CSS 2.2 §10.8.1: how far the box's baseline is **raised** above its
    /// parent's baseline (negative = lowered). `boxAscent`/`boxDescent` are the
    /// box's own extent around its baseline — the half-leading-adjusted inline
    /// box of a non-replaced inline, the margin box of an atomic one.
    /// `ownLineHeight` is the element's own used `line-height` (percentages).
    /// Returns nil for `top`/`bottom`, which are aligned to the line box.
    ///
    /// The values are WebKit's (`LineBoxVerticalAligner` / legacy `InlineFlowBox::verticalPositionForBox`), measured on
    /// `sub` lowers by font-size/5 + 1, `super` raises by font-size/3 + 1.
    static func verticalAlignRaise(_ style: ResolvedStyle, boxAscent: CGFloat, boxDescent: CGFloat,
                                   ownLineHeight: CGFloat, parent: InlineAlignParent) -> CGFloat? {
        if let length = style.verticalAlignLength { return length }
        if let percent = style.verticalAlignPercent { return percent * ownLineHeight }
        switch style.verticalAlign {
        case .baseline: return 0
        case .top, .bottom: return nil
        case .sub: return -(parent.fontSize / 5 + 1)
        case .super: return parent.fontSize / 3 + 1
        // Box top at the top of the parent's content area.
        case .textTop: return parent.ascent - boxAscent
        // Box bottom at the bottom of the parent's content area.
        case .textBottom: return boxDescent - parent.descent
        // Box midpoint at the parent's baseline + half its x-height.
        case .middle: return parent.xHeight / 2 + (boxAscent + boxDescent) / 2 - boxAscent
        }
    }
}

extension CSSLayoutEngine {
    /// CSS 2.2 §9.4.3: a relatively positioned non-replaced inline box (and
    /// everything inside it) moves after line layout; the line is unchanged.
    /// `relativeOffset` of a node's own style, read through `BoxedStyle`
    /// (out of line: keeps a `ResolvedStyle` temporary off the IFC's frame).
    @inline(never)
    func relativeOffset(of node: HNode, availableWidth: CGFloat) -> CGSize {
        guard let boxed = styleMap[node.id], boxed.style.position == .relative else { return .zero }
        return relativeOffset(style: boxed.style, availableWidth: availableWidth,
                              rtl: containingBlockIsRTL(of: node))
    }

    @inline(never)
    func applyInlineBoxRelativeOffsets(_ entries: [InlineEntry], availableWidth: CGFloat) {
        for entry in entries where entry.isElement {
            guard let boxed = styleMap[entry.node.id], boxed.style.position == .relative else { continue }
            let off = relativeOffset(style: boxed.style, availableWidth: availableWidth,
                                     rtl: containingBlockIsRTL(of: entry.node))
            if off != .zero { offsetSubtree(entry.node, dx: off.width, dy: off.height) }
        }
    }
}

extension CSSLayoutEngine {
    /// Size of an inline `<svg>` from its `width`/`height` attributes and
    /// `viewBox` (CSS 2.2 §10.3.2 / §10.6.2 for a replaced box; 300×150 when it
    /// has neither a size nor a ratio). `usedWidth` is the width already
    /// resolved (by CSS or this function) when asking for the height.
    func inlineSVGSize(_ node: HNode, availableWidth: CGFloat, usedWidth: CGFloat? = nil) -> CGSize {
        func num(_ name: String) -> CGFloat? {
            guard let raw = node.attributes[name]?.trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: "px", with: ""),
                  let v = Double(raw), v.isFinite, v >= 0 else { return nil }
            return CGFloat(v)
        }
        var ratio: CGFloat?
        if let vb = node.attributes["viewBox"] ?? node.attributes["viewbox"] {
            let parts = vb.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
            if parts.count == 4, parts[2] > 0, parts[3] > 0 { ratio = CGFloat(parts[2] / parts[3]) }
        }
        let attrW = num("width")
        let attrH = num("height")
        let width: CGFloat = usedWidth ?? attrW
            ?? attrH.flatMap { h in ratio.map { h * $0 } }
            ?? (ratio != nil ? availableWidth : 300)
        let height: CGFloat = attrH ?? ratio.map { width / $0 } ?? 150
        return CGSize(width: width, height: height)
    }
}

/// One line box's §10.8.1 height computation. The baseline-aligned boxes
/// (root group) are unioned first, each shifted by its raise; every
/// `top`/`bottom` subtree is unioned on its own, then aligned to the line box,
/// which grows only when the subtree is taller than the baseline group.
struct InlineLineAligner {
    private(set) var ascent: CGFloat
    private(set) var descent: CGFloat
    /// False when nothing (not even a strut with a font) sized the line.
    private(set) var contributed: Bool
    private var rootAscent: [CGFloat]
    private var rootDescent: [CGFloat]

    init(strut: (CGFloat, CGFloat)?, strutHasFont: Bool, roots: Int) {
        ascent = strut?.0 ?? 0
        descent = strut?.1 ?? 0
        contributed = strut != nil && strutHasFont
        rootAscent = [CGFloat](repeating: -.greatestFiniteMagnitude, count: roots)
        rootDescent = [CGFloat](repeating: -.greatestFiniteMagnitude, count: roots)
    }

    /// A box whose baseline is `shift` above its alignment root's baseline.
    mutating func add(ascent a: CGFloat, descent d: CGFloat, shift: CGFloat, root: Int) {
        contributed = true
        if root < 0 || root >= rootAscent.count {
            ascent = max(ascent, a + shift)
            descent = max(descent, d - shift)
        } else {
            rootAscent[root] = max(rootAscent[root], a + shift)
            rootDescent[root] = max(rootDescent[root], d - shift)
        }
    }

    /// (line height, root baseline from the line top, each top/bottom
    /// subtree's baseline from the line top).
    func resolve(_ roots: [CSSVerticalAlign]) -> (height: CGFloat, baseline: CGFloat, rootBaselines: [CGFloat]) {
        var a = ascent
        var d = descent
        guard !roots.isEmpty else { return (a + d, a, []) }
        for r in roots.indices where rootAscent[r] > -.greatestFiniteMagnitude {
            let h = rootAscent[r] + rootDescent[r]
            guard a + d < h else { continue }
            // WebKit `adjustMaxAscentAndDescent`: a top box grows the line
            // downwards, a bottom box pushes the baseline group down.
            if roots[r] == .bottom { a = h - d } else { d = h - a }
        }
        var baselines = [CGFloat](repeating: 0, count: roots.count)
        for r in roots.indices where rootAscent[r] > -.greatestFiniteMagnitude {
            baselines[r] = roots[r] == .bottom ? (a + d) - rootDescent[r] : rootAscent[r]
        }
        return (a + d, a, baselines)
    }
}
