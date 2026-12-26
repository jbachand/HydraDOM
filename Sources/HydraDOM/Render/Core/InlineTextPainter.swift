#if canImport(UIKit)
import UIKit
import CoreText
import SwiftUI

// The view-free half of inline text painting (moved from Renderer/InlineTextPainting.swift 2026-12-22):
// the run model (pieces, shadows, decorations) and `InlineTextPainter.makeRun`, which the display-list
// builder calls off the main thread. `makeRunView` and `InlineTextRunView` stay in the renderer.

struct InlineTextPiece {
    let line: CTLine
    /// Left end of the baseline, in this view's coordinates.
    let origin: CGPoint
}

/// One `text-shadow` layer, resolved.
struct InlineTextShadow {
    let offset: CGSize
    let blur: CGFloat
    let color: CGColor
}

/// The `text-shadow` list of a styled range, carried on the attributed
/// string under `shadowKey` so each CTRun knows its own shadows.
final class InlineTextShadowList: NSObject {
    let shadows: [InlineTextShadow]
    init(_ shadows: [InlineTextShadow]) { self.shadows = shadows }
}
extension InlineTextShadowList {
    static let shadowKey = NSAttributedString.Key("HydraTextShadow")
}

/// One decoration line, in its view's coordinates, already at WebKit's position and device-pixel snapping.
struct InlineTextDecoration {
    enum Shape {
        case rects([CGRect])
        /// dotted / dashed / wavy: a stroked path of `width`, `dash` empty = solid.
        case stroke(CGPath, width: CGFloat, dash: [CGFloat])
    }
    var shape: Shape
    let color: CGColor
    /// `line-through` paints over the text; underline/overline under it.
    var overText: Bool = false
    /// The piece whose text this line decorates (painted with it, in its
    /// order, under its shadows); -1 = after all text.
    var piece: Int = -1
    var shadows: [InlineTextShadow] = []
    /// `text-decoration-skip-ink` (TD4 §4.3): the line is drawn only inside
    /// these rects (the gaps between dilated glyph intersections).
    var clip: [CGRect]? = nil

    init(rect: CGRect, color: CGColor) {
        self.shape = .rects([rect])
        self.color = color
    }
    init(shape: Shape, color: CGColor) {
        self.shape = shape
        self.color = color
    }

    var bounds: CGRect {
        switch shape {
        case .rects(let rs): return rs.reduce(CGRect.null) { $0.union($1) }
        case .stroke(let p, let w, _): return p.boundingBoxOfPath.insetBy(dx: -w, dy: -w)
        }
    }
}

/// Where a run's characters come from (HydraDOM text selection, `HydraTextSelection.swift`): the text node, its
/// formatter text (collapsed, transformed: `TextItem.text`) and where that text's index 0 sits in the attributed
/// string carrying this attribute (rebased at every cut, `rebased(_:cut:)`), so a CTRun's string index `i` is
/// item index `i - itemStart`. `selectable` = the used `user-select` is not `none`.
/// `HYDRADOM_TEXT_SELECTION_LEGACY=1`: not attached (no page-text selection; old).
nonisolated final class InlineTextSource: NSObject {
    let node: HNode
    let itemText: NSString
    let itemStart: Int
    let selectable: Bool
    init(node: HNode, itemText: NSString, itemStart: Int, selectable: Bool) {
        self.node = node
        self.itemText = itemText
        self.itemStart = itemStart
        self.selectable = selectable
    }
    static let key = NSAttributedString.Key("HydraTextSource")
    nonisolated static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_TEXT_SELECTION_LEGACY"] == "1"
        if on { print("[HydraSelection] page text is not selectable (HYDRADOM_TEXT_SELECTION_LEGACY=1)") }
        return on
    }()

    /// `s` = a substring cut at `cut` of a string whose sources were right: each source range gets `itemStart - cut`.
    static func rebased(_ s: NSAttributedString, cut: Int) -> NSAttributedString {
        guard !legacy, cut != 0, s.length > 0 else { return s }
        let m = NSMutableAttributedString(attributedString: s)
        m.enumerateAttribute(key, in: NSRange(location: 0, length: m.length), options: []) { value, range, _ in
            guard let src = value as? InlineTextSource else { return }
            m.addAttribute(key, value: InlineTextSource(node: src.node, itemText: src.itemText,
                                                        itemStart: src.itemStart - cut, selectable: src.selectable),
                           range: range)
        }
        return m
    }

    /// The used `user-select` of text whose parent is `parent`: `none` on the nearest ancestor that is not `auto`
    /// (CSS UI 4 §6.1: `auto` takes the parent's used `none`; `text` / `all` / `contain` start a selectable subtree).
    static func isSelectable(parent: HNode?, styles: BoxedStyleMap) -> Bool {
        var n = parent
        var hops = 0
        while let cur = n, hops < 96 {
            hops += 1
            if let st = styles[cur.id]?.style {
                switch st.userSelect {
                case .none: return false
                case .text, .all: return true
                case .auto: break
                }
            }
            n = cur.parent
        }
        return true
    }
}

/// One inline run's paint without a view (HydraDOM v2 phase 3): exactly what
/// `makeRunView` puts on an `InlineTextRunView` — its frame (relative to the
/// `origin` passed in), the positioned lines and the decoration lines, both in
/// that frame's coordinates. `InlineTextPainter.makeRun` builds it.
struct InlineTextRun {
    let frame: CGRect
    let pieces: [InlineTextPiece]
    let decorations: [InlineTextDecoration]
}

/// Builds the `InlineTextRunView` for one inline run from the layout's geometry.
struct InlineTextPainter {
    let styleMap: BoxedStyleMap
    let rects: [UUID: CGRect]
    let fragmentRects: [UUID: [CGRect]]
    let inlinePaintBoxes: [UUID: [CGRect]]

    /// The measurer the layout engine sizes text with; its attribute builder
    /// and font resolution are what make paint == measure.
    static let measurer = CoreTextMeasurer()

    /// `HYDRADOM_TEXT_DEBUG=1`: print each text node's fragments and the pieces cut from it.
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_TEXT_DEBUG"] == "1"

    /// Attribute key carrying a text node's paint facts through an attributed
    /// string (decoration flags + colour), so a cut or justified line can
    /// still find where its underline goes.
    private static let paintKey = NSAttributedString.Key("HydraInlinePaint")

    private final class PaintInfo {
        /// The decorating boxes whose lines this text draws, innermost first.
        let decorations: [ActiveDecoration]
        let color: CGColor
        let font: UIFont
        let shadows: [InlineTextShadow]
        /// `text-decoration-skip-ink` of the text (TD4 §4.3).
        let skipInk: Bool
        init(decorations: [ActiveDecoration], color: CGColor, font: UIFont,
             shadows: [InlineTextShadow], skipInk: Bool) {
            self.decorations = decorations
            self.color = color
            self.font = font
            self.shadows = shadows
            self.skipInk = skipInk
        }
    }

    /// A decorating box (TD3 §2.5): an element with `text-decoration-line` that is this text's inline ancestor, or an
    /// in-flow block ancestor — its lines are drawn with *its* colour, style, thickness and offset.
    fileprivate struct ActiveDecoration {
        let box: UUID
        let lines: CSSTextDecoration
        let color: CGColor
        /// The decorating inline box's font, or for a block the root inline
        /// box's (the block container's) font: position and `auto` thickness
        /// come from it, the same across the whole line box (TD3 §2.2).
        let font: UIFont
        let fontSize: CGFloat
        let underlineOffset: CSSTextDecorationLength
        let underlinePosition: CSSTextUnderlinePosition
        /// An inline box of this run (its own baseline) vs a block (the line's
        /// root baseline).
        let inRun: Bool
    }

    /// The decorating boxes of text whose nearest element is `start`,
    /// innermost first. TD3 §2.5: decorations propagate to in-flow inline
    /// children and to the in-flow content of block descendants, but not
    /// into atomic inline-level boxes (inline-block, inline-table, replaced),
    /// floats or out-of-flow boxes — such a box still draws its *own*.
    private func activeDecorations(from start: HNode?, owner: HNode) -> [ActiveDecoration] {
        var out: [ActiveDecoration] = []
        var node = start
        var inRun = true
        var depth = 0
        while let n = node, depth < 128 {
            depth += 1
            if n.id == owner.id { inRun = false }
            guard n.nodeType == .element, let boxed = styleMap[n.id] else { node = n.parent; continue }
            let st = boxed.style
            if st.textDecoration.hasLines {
                let metrics = inRun ? boxed : (styleMap[owner.id] ?? boxed)
                let size = max(0.01, metrics.style.fontSize ?? 16)
                out.append(ActiveDecoration(
                    box: n.id, lines: st.textDecoration,
                    color: UIColor(st.textDecoration.color ?? st.color ?? .black).cgColor,
                    font: Self.font(metrics), fontSize: size,
                    underlineOffset: st.textUnderlineOffset ?? .auto,
                    underlinePosition: st.textUnderlinePosition ?? .auto,
                    inRun: inRun))
            }
            if st.position == .absolute || st.position == .fixed || st.cssFloat != .none { break }
            switch st.display {
            case .inlineBlock, .inlineFlex, .inlineGrid, .inlineTable: return out
            default: break
            }
            if CSSLayoutEngine.replacedElements.contains(n.tagName?.lowercased() ?? "") { break }
            node = n.parent
        }
        return out
    }

    // MARK: - Run collection

    private struct TextItem {
        let node: HNode
        let text: String
        let boxed: BoxedStyle?
        /// `visibility: hidden` text still takes its room on the line.
        var hidden: Bool { (boxed?.style.visibility ?? .visible) != .visible }
    }

    private struct RunContent {
        var items: [TextItem] = []
        /// Inline (non-atomic) elements the run descends into.
        var inlineElements: [HNode] = []
        /// Atomic inline-level boxes (inline-block, replaced, sized block).
        var atomics: [HNode] = []
    }

    /// True when the inline formatter treats `node` as an atomic inline-level
    /// box (it reserves a U+FFFC for it and lays it out as a whole), which the
    /// renderer paints with a view of its own. Mirrors
    /// `CSSLayoutEngine.layoutInlineFormattingContext`'s walk.
    static func isAtomicInRun(_ node: HNode, style: ResolvedStyle) -> Bool {
        let tag = node.tagName?.lowercased() ?? ""
        if CSSLayoutEngine.replacedElements.contains(tag) { return true }
        // CSS 2.2 §9.2.2 / Display 3 §2: inline-block, inline-flex, inline-grid and inline-table are all atomic
        // inline-level boxes — the formatter lays every one out whole (`isAtomicInlineLevel`). Only `.inlineBlock` was
        // atomic here, so an inline-flex's text was pulled into the enclosing run and painted there, re-wrapped and
        // outside the box's own overflow clip and opacity: a retail site's collapsed assistant FAB label (`max-width:
        // 0; overflow: hidden; opacity: 0; white-space: nowrap` inside an inline-flex button) painted "Ask / a /
        // question …" one word per line below the button.
        if style.display.isAtomicInlineLevel { return true }
        // A block-level box met inside an inline box is its own box either way: a definitely sized one the formatter
        // lays out whole, any other one the layout *splits* the inline around (CSS 2.2 §9.2.1.1, `splitBlockInInline`)
        // — it is a block in the enclosing BFC with its own line boxes, `overflow` clip and `-webkit-line-clamp`.
        // Leaving the second kind's text to the enclosing run painted every one of its lines at the run's owner,
        // unclipped and unclamped: a retail site's PLP titles (`<a><div inline><h3 line-clamp-3>`) drew all 7 lines
        // over the model number and price below.
        let isBlockish = style.display == .block || style.display == .flex
            || style.display == .grid || style.display == .listItem
        return isBlockish
    }

    /// A float met inside a run takes no inline space and paints in its own view.
    static func isFloatInRun(_ node: HNode, style: ResolvedStyle, styleMap: BoxedStyleMap) -> Bool {
        guard style.cssFloat != .none, style.position != .absolute, style.position != .fixed else { return false }
        if let parent = node.parent, let ps = styleMap[parent.id]?.style {
            switch ps.display {
            case .flex, .inlineFlex, .grid, .inlineGrid, .table, .inlineTable, .tableRow, .tableRowGroup:
                return false
            default: break
            }
        }
        return true
    }

    private func collect(_ nodes: [HNode], owner: HNode) -> RunContent {
        var content = RunContent()
        var collapser = InlineWhitespaceCollapser()
        let ownerBoxed = styleMap[owner.id]
        let ownerWS = ownerBoxed?.style.whiteSpace ?? .normal

        func walk(_ node: HNode, inherited: BoxedStyle?, isRunRoot: Bool, depth: Int) {
            guard depth < 24 else { return }
            switch node.nodeType {
            case .text:
                guard let raw = node.textContent else { return }
                let boxed = node.parent.flatMap { styleMap[$0.id] } ?? inherited
                let ws = boxed?.style.whiteSpace ?? ownerWS
                let normalized = normalizeWhitespace(raw, whiteSpace: ws)
                let collapsed = collapser.process(normalized, whiteSpace: ws)
                // the formatter's text — `hyphens` (U+00AD removed for `none`, inserted for `auto`), Text 3 §5.4.
                let transformed = CSSLayoutEngine.applyingHyphens(
                    applyTextTransform(collapsed, transform: boxed?.style.textTransform ?? .none),
                    hyphens: boxed?.style.hyphens, node: node)
                guard !transformed.isEmpty else { return }
                content.items.append(TextItem(node: node, text: transformed, boxed: boxed))
            case .element:
                guard let tag = node.tagName else { return }
                if CSSLayoutEngine.skipTags.contains(tag) { return }
                let boxed = styleMap[node.id]
                switch runMemberKind(node, tag: tag, boxed: boxed, isRunRoot: isRunRoot) {
                case .skip:
                    return
                case .lineBreak:
                    collapser.hardBreak()
                    return
                case .atomic:
                    collapser.atomic()
                    content.atomics.append(node)
                    return
                case .inline:
                    break
                }
                content.inlineElements.append(node)
                // `flowChildren`: an inline box's `::before`/`::after` are its
                // first/last inline children (CSS 2.2 §12.1). Walking
                // `node.children` left the generated text of an inline
                // originator — `<q>`'s UA quotes, `span::before { content }` —
                // laid out but never painted (a gap where the text belongs).
                for child in PseudoElementStore.shared.flowChildren(of: node) {
                    walk(child, inherited: boxed, isRunRoot: false, depth: depth + 1)
                }
            default:
                return
            }
        }
        for node in nodes { walk(node, inherited: ownerBoxed, isRunRoot: true, depth: 0) }
        return content
    }

    private enum RunMemberKind { case skip, lineBreak, atomic, inline }

    /// `HYDRADOM_INLINE_NESTED_ABSPOS_LEGACY=1`: only run-root positioned boxes leave the run (see `runMemberKind`).
    static let nestedAbsposLegacy = ProcessInfo.processInfo.environment["HYDRADOM_INLINE_NESTED_ABSPOS_LEGACY"] == "1"

    /// What an element of a run is to `collect`. Out of `walk`'s recursive frame (main-thread stack fix): the
    /// `ResolvedStyle` it reads made that frame 11.8 KB per inline level in the Release device build.
    @inline(never)
    private func runMemberKind(_ node: HNode, tag: String, boxed: BoxedStyle?, isRunRoot: Bool) -> RunMemberKind {
        let style = boxed?.style ?? ResolvedStyle()
        if style.display == .none { return .skip }
        // A positioned run member paints in the view the positioned-
        // children loop gives it. A nested one (an abspos box inside an inline
        // `<a>`) paints in its own box too: the HydraDOM builder lists it as a
        // layer, the UIKit renderer gives it a view (`atomicInlineDescendants`).
        // Its text in this run was painted a second time, at its own line
        // fragments but outside its `overflow` clip: stackoverflow's
        // visually-hidden "Commented" labels (1 px, `overflow: hidden`) showed
        // one word per line. `HYDRADOM_INLINE_NESTED_ABSPOS_LEGACY=1` = run roots only.
        if isRunRoot || !Self.nestedAbsposLegacy, style.position == .absolute || style.position == .fixed,
           rects[node.id] != nil {
            if !isRunRoot, Self.debug { print("[InlineTextPainter] nested positioned \(tag) skipped in run") }
            return .skip
        }
        if Self.isFloatInRun(node, style: style, styleMap: styleMap) { return .skip }
        if tag == "br" { return .lineBreak }
        if Self.isAtomicInRun(node, style: style) { return .atomic }
        return .inline
    }

    // MARK: - Attributes

    private func paintAttributes(_ boxed: BoxedStyle?, hidden: Bool = false,
                                 decorations: [ActiveDecoration] = []) -> [NSAttributedString.Key: Any] {
        var attrs = Self.measurer.layoutAttributes(forBoxed: boxed)
        let color = hidden ? UIColor.clear.cgColor : UIColor(boxed?.style.color ?? .black).cgColor
        // the glyphs are filled with `-webkit-text-fill-color` (initial `currentcolor` = `color`) and stroked with
        // `-webkit-text-stroke-*` over the fill, centred on the outline; `color` stays the currentColor of shadows and
        // decorations.
        let fill = hidden ? UIColor.clear.cgColor
            : UIColor(boxed?.style.usedTextFillColor ?? .black).cgColor
        attrs[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = fill
        let font = (attrs[.font] as? UIFont) ?? UIFont.systemFont(ofSize: boxed?.style.fontSize ?? 16)
        if !hidden, let st = boxed?.style, st.usedTextStrokeWidth > 0, font.pointSize > 0 {
            // CoreText: a percentage of the point size; negative = fill, then stroke.
            attrs[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] =
                -(st.usedTextStrokeWidth / font.pointSize * 100)
            attrs[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] =
                UIColor(st.usedTextStrokeColor ?? .black).cgColor
        }
        // `text-shadow` (TD3 §5), colour defaulting to the text's `currentColor`.
        let shadows: [InlineTextShadow] = hidden ? [] : (boxed?.style.textShadows ?? []).map {
            InlineTextShadow(offset: CGSize(width: $0.offsetX, height: $0.offsetY), blur: $0.blur,
                                     color: $0.color.map { UIColor($0).cgColor } ?? color)
        }
        if !shadows.isEmpty { attrs[InlineTextShadowList.shadowKey] = InlineTextShadowList(shadows) }
        attrs[Self.paintKey] = PaintInfo(decorations: hidden ? [] : decorations, color: color, font: font,
                                         shadows: shadows, skipInk: boxed?.style.textDecorationSkipInk ?? true)
        return attrs
    }

    private static func font(_ boxed: BoxedStyle?) -> UIFont {
        // the full font description (exact weight, stretch). at the used size of `font-size-adjust`, as layout's.
        if let boxed {
            return CoreTextMeasurer.sizeAdjusted(
                CoreTextMeasurer.resolvedFace(boxed.style, size: max(0.01, boxed.style.fontSize ?? 16)).font,
                adjust: boxed.style.fontSizeAdjust)
        }
        return measurer.buildFont(fontFamily: nil, fontWeight: nil, fontStyle: nil, size: 16)
    }

    /// The half-leading-adjusted (ascent, descent) of an inline box in `boxed`'s
    /// font — `CSSLayoutEngine.inlineBoxExtent`, the formatter's own rule.
    private static func extent(_ boxed: BoxedStyle?) -> (CGFloat, CGFloat) {
        let size = boxed?.style.fontSize ?? 16
        guard size > 0 else { return (0, boxed?.style.lineHeight ?? 0) }
        let f = font(boxed)
        let m = CoreTextMeasurer.contentAreaMetrics(f)
        let lh = boxed?.style.lineHeight ?? CoreTextMeasurer.normalLineHeight(f)
        return CSSLayoutEngine.inlineBoxExtent(ascent: m.0, descent: m.1, lineHeight: lh)
    }

    /// An inline element's own half-leading-adjusted extent — the formatter's
    /// `fontMetrics` + `inlineBoxExtent` (a `font-size: 0` box has no glyph
    /// extent, only its line-height).
    private static func elementExtent(_ boxed: BoxedStyle?) -> (CGFloat, CGFloat) {
        let size = boxed?.style.fontSize ?? 16
        if size <= 0 {
            return CSSLayoutEngine.inlineBoxExtent(ascent: 0, descent: 0, lineHeight: boxed?.style.lineHeight ?? 0)
        }
        let f = font(boxed)
        let lh = boxed?.style.lineHeight ?? CoreTextMeasurer.normalLineHeight(f)
        let ct = f as CTFont
        return CSSLayoutEngine.inlineBoxExtent(ascent: FontMetrics.contentAscent(ct), descent: FontMetrics.contentDescent(ct),
                                               lineHeight: lh)
    }

    // MARK: - Pending pieces (before ellipsis / clamp)

    /// The paragraph embedding a piece is shaped in (Writing Modes 3 §2): the
    /// block's `direction`, and whether `unicode-bidi: plaintext` lets the
    /// first strong character decide.
    struct Bidi { let rtl: Bool; let plaintext: Bool }

    private struct Pending {
        var text: NSAttributedString
        var x: CGFloat
        var baseline: CGFloat
        var line: Int
        /// Shaped with the bidi algorithm; drawn so its glyphs' *visual* left
        /// edge lands on `x` (the formatter measures such lines by glyph extent).
        var bidi: Bidi? = nil
        /// Per decorating box (TD3 §2.5): the baseline its lines hang from on this piece's line — an inline box's own
        /// baseline, a block's root inline box baseline. Missing = `baseline`.
        var decoBaselines: [UUID: CGFloat] = [:]
        /// Top of the piece's line box (page coordinates): which band of a
        /// banded run the piece belongs to (perf fix "tall units split into bands").
        var lineTop: CGFloat = 0
    }

    /// A line for `text`: `word-spacing` resolved into `.kern`, and on a
    /// right-to-left block the Unicode bidi algorithm run with an RTL paragraph
    /// embedding (the explicit `unicode-bidi` embeddings/overrides of the inline
    /// boxes are already on the string). Not `kCTTypesetterOptionForcedEmbeddingLevel`:
    /// that switches the algorithm off, so every Latin word of an RTL block was
    /// drawn with its letters reversed ("abc" as "cba").
    ///
    /// A left-to-right block gets its base direction too (UAX #9 P3 overridden
    /// by `direction`, Writing Modes 3 §2.1): left to CoreText's first-strong
    /// guess, `אב aa.` in an LTR block was shaped as an RTL paragraph and drawn
    /// `.aa בא` while the formatter (`makeBidiTypesetter`, which sets the
    /// paragraph style's `baseWritingDirection`) had laid it out `בא aa.`.
    /// Mirrors that typesetter: a piece carrying an explicit `unicode-bidi`
    /// embedding keeps CoreText's own paragraph level, as layout does.
    static func makeLine(_ text: NSAttributedString, bidi: Bidi?) -> CTLine {
        guard let bidi, !bidi.plaintext else {
            return CTLineCreateWithAttributedString(CoreTextMeasurer.resolveWordSpacing(text))
        }
        let m = NSMutableAttributedString(attributedString: text)
        if bidi.rtl {
            CSSLayoutEngine.applyBidiEmbedding(m, NSRange(location: 0, length: m.length), rtl: true, unicodeBidi: .embed)
            return CTLineCreateWithAttributedString(CoreTextMeasurer.resolveWordSpacing(m))
        }
        var hasEmbeddings = false
        m.enumerateAttribute(.writingDirection, in: NSRange(location: 0, length: m.length), options: []) { value, _, stop in
            if value != nil { hasEmbeddings = true; stop.pointee = true }
        }
        guard !hasEmbeddings else {
            return CTLineCreateWithAttributedString(CoreTextMeasurer.resolveWordSpacing(m))
        }
        let resolved = NSMutableAttributedString(attributedString: CoreTextMeasurer.resolveWordSpacing(m))
        CSSLayoutEngine.setBaseWritingDirection(resolved, rtl: false)
        return CTLineCreateWithAttributedString(resolved)
    }

    /// Text 3 §6.4 `text-justify: auto`: the justification opportunities of a
    /// piece — word separators (U+0020, U+00A0) and the gap after an ideograph
    /// that is followed by another glyph — the formatter's `justifyOpportunity`.
    static func justificationOpportunities(_ ns: NSString, upTo end: Int) -> [Int] {
        var out: [Int] = []
        var k = 0
        while k < end {
            let c = ns.character(at: k)
            if c == 0x20 || c == 0xA0 {
                out.append(k)
            } else if CSSLayoutEngine.isIdeographic(c), k + 1 < end {
                let nx = ns.character(at: k + 1)
                if nx != 0x20 && nx != 0x09 && nx != 0x0A && nx != 0xA0 { out.append(k) }
            }
            k += 1
        }
        return out
    }

    /// `text` with `per` extra advance after each justification opportunity
    /// before `end` (the formatter adds it after the character, as `.kern` does).
    static func justified(_ text: NSAttributedString, per: CGFloat, upTo end: Int) -> NSAttributedString {
        let ns = text.string as NSString
        let spots = justificationOpportunities(ns, upTo: min(end, ns.length))
        guard per > 0, !spots.isEmpty else { return text }
        let m = NSMutableAttributedString(attributedString: text)
        for k in spots {
            let base = (m.attribute(.kern, at: k, effectiveRange: nil) as? CGFloat) ?? 0
            m.addAttribute(.kern, value: base + per, range: NSRange(location: k, length: 1))
        }
        return m
    }

    // MARK: - Entry point

    /// The view-free half of `makeRunView` (HydraDOM v2 phase 3, 2026-10-01): the
    /// positioned lines and decoration lines `InlineTextRunView` would draw, and the
    /// frame it would have, without creating a view — callable off the main thread
    /// (the display-list builder). `scale` is the device scale the decoration lines
    /// snap to (`makeRunView` passes the screen's).
    func makeRun(nodes: [HNode], owner: HNode, runRect: CGRect?, origin: CGPoint,
                 lineBand: Range<CGFloat>? = nil, scale: CGFloat) -> InlineTextRun? {
        let content = collect(nodes, owner: owner)
        guard !content.items.isEmpty else { return nil }
        // A generated box's text node is re-created whenever the style pass
        // re-syncs its `content` parts (`PseudoElementStore.syncChildren`), so
        // an incremental patch that relabels without a relayout meets a text
        // node the layout never saw — `<q>`'s quotes vanished after the first
        // restyle. The generated box itself is stable and its fragments cover
        // exactly that text (it is its only child), so paint from those.
        var frags = fragmentRects
        var adopted = false
        for item in content.items where frags[item.node.id] == nil {
            guard let box = item.node.parent, box.tagName == PseudoElementStore.tagName,
                  box.flatTreeChildren.filter({ $0.nodeType == .text }).count == 1,
                  let boxFrags = fragmentRects[box.id] else { continue }
            frags[item.node.id] = boxFrags
            adopted = true
        }
        let painter = adopted
            ? InlineTextPainter(styleMap: styleMap, rects: rects, fragmentRects: frags, inlinePaintBoxes: inlinePaintBoxes)
            : self
        let usesFragments = content.items.contains { frags[$0.node.id] != nil }
        var pending: [Pending]
        if usesFragments {
            pending = painter.fragmentPieces(content, owner: owner, lineBand: lineBand)
        } else {
            guard let runRect else { return nil }
            pending = pureTextPieces(content, owner: owner, runRect: runRect, lineBand: lineBand)
        }
        guard !pending.isEmpty else { return nil }
        if lineBand == nil { pending = applyLineClampAndEllipsis(pending, owner: owner) }
        return makeRunContent(pending, runRect: lineBand == nil ? runRect : nil, origin: origin, owner: owner, scale: scale)
    }

    // MARK: - Inline formatting context runs

    private func lineKey(_ r: CGRect) -> Int { Int((r.minY * 8).rounded()) }

    /// True when a run of `owner` may be painted in line bands: nothing on it is
    /// laid out per whole run (`line-clamp`, `text-overflow`, `background-clip: text`).
    static func runIsBandable(_ style: ResolvedStyle?) -> Bool {
        guard let style else { return false }
        if let clamp = style.lineClamp, clamp > 0 { return false }
        if style.textOverflowEllipsis { return false }
        if style.resolvedBackgroundLayers.contains(where: { $0.clip == .text }) { return false }
        return true
    }

    private func fragmentPieces(_ content: RunContent, owner: HNode, lineBand: Range<CGFloat>? = nil) -> [Pending] {
        let ownerBoxed = styleMap[owner.id]
        let ownerStyle = ownerBoxed?.style
        let ownerWS = ownerStyle?.whiteSpace ?? .normal
        // The formatter trims collapsible space off a fragment's end only for
        // these (`collapsesSpaces` in `layoutInlineFormattingContext`).
        let trimsTrailing = ownerWS == .normal || ownerWS == .preLine
        let justify = ownerStyle?.textAlign == .justify || ownerStyle?.textAlignLast == .justify
        let ownerRTL = ownerStyle?.direction == .rtl
        let ownerPlaintext = ownerStyle?.unicodeBidi == .plaintext

        // --- baselines ---------------------------------------------------------
        // Text sits on the baseline of the inline box it is a child of (CSS 2.2
        // §10.8.1). An inline element's border-box fragment is placed by the
        // formatter at `baseline - ascent - padTop` — its *own* baseline, after
        // any `vertical-align` shift — so that is read straight back.
        let ownerID = owner.id
        var elementBaseline: [UUID: [Int: CGFloat]] = [:]
        for el in content.inlineElements {
            guard let frags = fragmentRects[el.id], let boxes = inlinePaintBoxes[el.id],
                  frags.count == boxes.count else { continue }
            if let lineBand, !frags.contains(where: { lineBand.contains($0.minY) }) { continue }
            let boxed = styleMap[el.id]
            let s = boxed?.style
            let padTop = (s?.border.topWidth ?? s?.border.width ?? 0) + (s?.padding.top ?? 0)
            let size = s?.fontSize ?? 16
            let ascent = size > 0 ? FontMetrics.contentAscent(Self.font(boxed) as CTFont) : 0
            var map: [Int: CGFloat] = [:]
            for (k, frag) in frags.enumerated() where map[lineKey(frag)] == nil {
                map[lineKey(frag)] = boxes[k].minY + padTop + ascent
            }
            elementBaseline[el.id] = map
        }
        // The root inline box's baseline (text directly in the block): an
        // element that is a direct child of the block sits `raise` above it —
        // the formatter's own `verticalAlignRaise` against the block's font.
        var rootBaselineByLine: [Int: CGFloat] = [:]
        let rootParent: CSSLayoutEngine.InlineAlignParent = {
            let size = ownerStyle?.fontSize ?? 16
            guard size > 0 else { return .init(ascent: 0, descent: 0, fontSize: 0, xHeight: 0) }
            let f = Self.font(ownerBoxed) as CTFont
            let ex = CoreTextMeasurer.fontRelativeUnits(fontFamily: ownerStyle?.fontFamily,
                                                        fontWeight: ownerStyle?.fontWeight,
                                                        fontStyle: ownerStyle?.fontStyle, size: size).ex
            return .init(ascent: FontMetrics.contentAscent(f), descent: FontMetrics.contentDescent(f),
                         fontSize: size, xHeight: ex)
        }()
        for el in content.inlineElements where el.parent?.id == ownerID {
            guard let map = elementBaseline[el.id], let boxed = styleMap[el.id],
                  !CSSLayoutEngine.alignsToLineBox(boxed.style) else { continue }
            let lh = boxed.style.lineHeight ?? CoreTextMeasurer.normalLineHeight(Self.font(boxed))
            let ext = Self.elementExtent(boxed)
            let raise = CSSLayoutEngine.verticalAlignRaise(boxed.style, boxAscent: ext.0, boxDescent: ext.1,
                                                           ownLineHeight: lh, parent: rootParent) ?? 0
            for (key, b) in map where rootBaselineByLine[key] == nil { rootBaselineByLine[key] = b + raise }
        }
        // Otherwise: the strut and the atomic boxes on the line. A
        // baseline-aligned atomic whose baseline is its bottom margin edge
        // (replaced, `overflow` not visible, no line box of its own) pins it;
        // else the strut's ascent or descent must touch the line box edge.
        let strut = Self.extent(ownerBoxed)
        struct AtomicOnLine { let top: CGFloat; let bottom: CGFloat; let align: CSSVerticalAlign
                              let onBaseline: Bool; let pinned: Bool; let ascent: CGFloat }
        let atomicBoxes: [AtomicOnLine] = content.atomics.compactMap { node in
            // A relatively positioned box was moved after line layout (§9.4.3).
            guard let rect = rects[node.id], let boxed = styleMap[node.id], node.parent?.id == ownerID,
                  boxed.style.position != .relative else { return nil }
            let st = boxed.style
            let top = rect.minY - st.margin.top
            let h = rect.height + st.margin.top + st.margin.bottom
            let asc = atomicBaselineOffset(node, boxed: boxed, marginBoxTop: top, height: h)
            let onBaseline = CSSLayoutEngine.alignsOnParentBaseline(st)
            return AtomicOnLine(top: top, bottom: top + h, align: st.verticalAlign,
                                onBaseline: onBaseline, pinned: onBaseline && abs(asc - h) < 0.01, ascent: asc)
        }
        func rootBaseline(for frag: CGRect) -> CGFloat {
            if let b = rootBaselineByLine[lineKey(frag)] { return b }
            let lineTop = frag.minY, lineBottom = frag.maxY
            let onLine = atomicBoxes.filter { $0.top >= lineTop - 0.5 && $0.bottom <= lineBottom + 0.5 }
            if let pin = onLine.first(where: { $0.pinned }) { return pin.bottom }
            let bs = lineTop + strut.0
            let bd = lineBottom - strut.1
            if abs(bs - bd) < 0.5 || onLine.isEmpty { return bs }
            // A candidate is consistent when the strut at it, unioned with the
            // atomic boxes, reproduces the line box.
            func consistent(_ b: CGFloat) -> Bool {
                var top = b - strut.0, bottom = b + strut.1
                for a in onLine { top = min(top, a.top); bottom = max(bottom, a.bottom) }
                return abs(top - lineTop) < 0.75 && abs(bottom - lineBottom) < 0.75
            }
            let consistentS = consistent(bs)
            let consistentD = consistent(bd)
            if consistentS && !consistentD { return bs }
            if consistentD && !consistentS { return bd }
            if onLine.contains(where: { $0.align == .top && $0.top <= lineTop + 0.5 }) { return bs }
            if onLine.contains(where: { $0.align == .bottom && $0.bottom >= lineBottom - 0.5 }) { return bd }
            // A baseline-aligned box with a text baseline of its own spans the line.
            if let a = onLine.first(where: { $0.onBaseline }) { return min(max(a.top + a.ascent, bs), bd) }
            return bd
        }
        func baseline(for item: TextItem, frag: CGRect) -> CGFloat {
            if let parent = item.node.parent, parent.id != ownerID,
               let b = elementBaseline[parent.id]?[lineKey(frag)] { return b }
            return rootBaseline(for: frag)
        }

        // --- lines, in order ---------------------------------------------------
        var lineKeys: [Int] = []
        for item in content.items {
            for f in fragmentRects[item.node.id] ?? [] { lineKeys.append(lineKey(f)) }
        }
        let orderedKeys = Array(Set(lineKeys)).sorted()
        var lineIndex: [Int: Int] = [:]
        for (i, k) in orderedKeys.enumerated() { lineIndex[k] = i }
        // Each line's left and right content edges: the formatter trims
        // collapsible space only where it hangs at the *end* of a line, and a
        // line never starts with one.
        var lineLeft: [Int: CGFloat] = [:]
        var lineRight: [Int: CGFloat] = [:]
        func note(_ r: CGRect, key: Int) {
            lineLeft[key] = min(lineLeft[key] ?? .greatestFiniteMagnitude, r.minX)
            lineRight[key] = max(lineRight[key] ?? -.greatestFiniteMagnitude, r.maxX)
        }
        for item in content.items { for f in fragmentRects[item.node.id] ?? [] { note(f, key: lineKey(f)) } }
        for el in content.inlineElements { for f in fragmentRects[el.id] ?? [] { note(f, key: lineKey(f)) } }
        var lineBoxes: [Int: CGRect] = [:]
        for item in content.items {
            for f in fragmentRects[item.node.id] ?? [] { lineBoxes[lineKey(f)] = lineBoxes[lineKey(f)]?.union(f) ?? f }
        }
        for node in content.atomics {
            guard let r = rects[node.id],
                  let key = lineBoxes.first(where: { r.midY >= $0.value.minY && r.midY <= $0.value.maxY })?.key
            else { continue }
            note(r, key: key)
        }

        // --- split each text node over its fragments ---------------------------
        var out: [Pending] = []
        for item in content.items {
            if Self.debug, fragmentRects[item.node.id] == nil {
                print("[TextPaint] \(item.text.debugDescription) has no fragments (node \(item.node.id), parent \(item.node.parent?.tagName ?? "-") \(item.node.parent?.id.uuidString ?? "-") pfrag=\(item.node.parent.flatMap { fragmentRects[$0.id] }?.count ?? -1))")
            }
            guard !item.hidden, let frags = fragmentRects[item.node.id], !frags.isEmpty else { continue }
            // A banded run: a text node none of whose lines is in the band.
            if let lineBand, !frags.contains(where: { lineBand.contains($0.minY) }) { continue }
            let itemDecorations = activeDecorations(from: item.node.parent, owner: owner)
            var attrs = paintAttributes(item.boxed, decorations: itemDecorations)
            if !InlineTextSource.legacy {
                attrs[InlineTextSource.key] = InlineTextSource(
                    node: item.node, itemText: item.text as NSString, itemStart: 0,
                    selectable: InlineTextSource.isSelectable(parent: item.node.parent, styles: styleMap))
            }
            let mutableWhole = NSMutableAttributedString(string: item.text, attributes: attrs)
            // `unicode-bidi` on the inline boxes between the text and the block
            // (innermost first: `applyBidiEmbedding` only fills unclaimed ranges).
            var bidiAncestor = item.node.parent
            var hasEmbedding = false
            while let a = bidiAncestor, a.id != ownerID {
                if let st = styleMap[a.id]?.style, st.unicodeBidi != .normal, st.unicodeBidi != .plaintext {
                    CSSLayoutEngine.applyBidiEmbedding(mutableWhole, NSRange(location: 0, length: mutableWhole.length),
                                                       rtl: st.direction == .rtl, unicodeBidi: st.unicodeBidi)
                    hasEmbedding = true
                }
                bidiAncestor = a.parent
            }
            let whole: NSAttributedString = mutableWhole
            let ns = item.text as NSString
            let n = ns.length
            let bidi: Bidi? = (ownerRTL || hasEmbedding || CSSLayoutEngine.containsStrongRTL(ns))
                ? Bidi(rtl: ownerRTL, plaintext: ownerPlaintext) : nil
            let line = Self.makeLine(whole, bidi: nil)
            // Memoised: the piece search asks for the same offsets over and over.
            var offsets = [CGFloat](repeating: .nan, count: n + 1)
            func offset(_ i: Int) -> CGFloat {
                guard i >= 0, i <= n else { return CTLineGetOffsetForStringIndex(line, i, nil) }
                if offsets[i].isNaN { offsets[i] = CTLineGetOffsetForStringIndex(line, i, nil) }
                return offsets[i]
            }
            // a piece ending at a soft hyphen is as wide as its hyphen more (the formatter's fragment is).
            let hyphenW = ns.range(of: "\u{00AD}").location != NSNotFound ? CoreTextMeasurer.hyphenWidth(attrs) : 0
            func isSpace(_ i: Int) -> Bool {
                let c = ns.character(at: i)
                return c == 0x20 || c == 0x09
            }
            // Set per fragment: false when the fragment ends mid-line, where
            // its trailing space is kept (Text 3 §4.1.1 keeps the first space).
            var trimHere = trimsTrailing
            func trimmedEnd(_ s: Int, _ e: Int) -> Int {
                var e = e
                if trimHere { while e > s, isSpace(e - 1) { e -= 1 } }
                return e
            }
            func width(_ s: Int, _ e: Int) -> CGFloat {
                let t = trimmedEnd(s, e)
                guard t > s else { return 0 }
                if bidi != nil {
                    // Reordered text: offsets are not monotonic, measure the piece.
                    let sub = whole.attributedSubstring(from: NSRange(location: s, length: t - s))
                    return CGFloat(CTLineGetTypographicBounds(Self.makeLine(sub, bidi: bidi), nil, nil, nil))
                }
                return offset(t) - offset(s) + (ns.character(at: t - 1) == 0xAD ? hyphenW : 0)
            }
            // Grapheme boundaries: a piece never ends inside a cluster.
            var bounds: [Int] = [0]
            var i = 0
            while i < n {
                let r = ns.rangeOfComposedCharacterSequence(at: i)
                i = r.location + max(1, r.length)
                bounds.append(i)
            }
            // Where the formatter ended this node's part of a line. The fragment's width is measured inside the whole
            // line, so kerning and tracking against the neighbouring runs leave it a fraction of a pixel off a
            // standalone measurement (". Swift" is 44.6 in the line and 45.3 alone on a reference site). A legal break
            // closest in width wins; a mid-word cut (break-all, overflow-wrap) only when no break is anywhere near.
            let fontSize = item.boxed?.style.fontSize ?? 16
            let tolerance = max(2, fontSize * 0.2)
            func isBreak(_ b: Int) -> Bool {
                b >= n || ns.character(at: b - 1) == 0x0A
                    || CSSLayoutEngine.isBreakOpportunity(in: ns, at: b)
            }
            func bestEnd(from s: Int, fit: CGFloat) -> (e: Int, err: CGFloat, atBreak: Bool) {
                var bestBreak: (e: Int, err: CGFloat)?
                var bestAny: (e: Int, err: CGFloat)?
                for b in bounds where b > s {
                    let w = width(s, b)
                    if w > fit + tolerance { break }
                    let err = abs(w - fit)
                    // `<=`: of equal widths the later end keeps the trailing space.
                    if isBreak(b), bestBreak.map({ err <= $0.err }) ?? true { bestBreak = (b, err) }
                    if bestAny.map({ err <= $0.err }) ?? true { bestAny = (b, err) }
                    if ns.character(at: b - 1) == 0x0A { break }   // a forced break ends the line
                }
                // A justified line is wider than its words by the expansion, so
                // there the widest break that fits is the one.
                if let bb = bestBreak, bb.err <= tolerance || justify { return (bb.e, bb.err, true) }
                if let ba = bestAny { return (ba.e, ba.err, false) }
                return (s, fit, false)
            }
            let collapses = (item.boxed?.style.whiteSpace ?? ownerWS)
            let collapsible = collapses == .normal || collapses == .nowrap || collapses == .preLine
            var p = 0
            for (k, frag) in frags.enumerated() {
                guard p < n else { break }
                let isLast = k == frags.count - 1
                let key = lineKey(frag)
                trimHere = trimsTrailing && frag.maxX >= (lineRight[key] ?? frag.maxX) - 0.5
                let atLineStart = frag.minX <= (lineLeft[key] ?? frag.minX) + 0.5
                // A line may begin after collapsible space the previous line kept
                // (CoreText leaves it at the end of the earlier line, where the
                // formatter trimmed it off that node's fragment).
                var starts = [p]
                if collapsible {
                    var q = p
                    while q < n, isSpace(q) { q += 1 }
                    if q != p { starts.append(q) }
                }
                var best: (s: Int, e: Int, err: CGFloat, atBreak: Bool)?
                for s in starts {
                    let c: (s: Int, e: Int, err: CGFloat, atBreak: Bool)
                    if isLast {
                        c = (s, n, abs(width(s, n) - frag.width), true)
                    } else {
                        let r = bestEnd(from: s, fit: frag.width)
                        c = (s, r.e, r.err, r.atBreak)
                    }
                    guard let b = best else { best = c; continue }
                    // A break beats a mid-word cut, then the smaller error; on a
                    // tie at the start of a line the space was left on the line
                    // before (a line box never starts with collapsible space).
                    if c.atBreak != b.atBreak {
                        if c.atBreak && (c.err <= tolerance || justify) { best = c }
                    } else if c.err < b.err - 0.01 {
                        best = c
                    } else if abs(c.err - b.err) <= 0.01, atLineStart, c.s > b.s {
                        best = c
                    }
                }
                if Self.debug {
                    let shown = best.map { ns.substring(with: NSRange(location: $0.s, length: $0.e - $0.s)) } ?? "-"
                    let f = attrs[.font] as? UIFont
                    print("[TextPaint] \(item.text.debugDescription) frag#\(k)/\(frags.count) \(frag) -> \(shown.debugDescription) err=\(best?.err ?? -1) font=\(f?.fontName ?? "-")@\(f?.pointSize ?? 0) full=\(offset(n))")
                }
                guard let pick = best, pick.e > pick.s else { continue }
                p = pick.e
                if let lineBand, !lineBand.contains(frag.minY) {
                    if frag.minY >= lineBand.upperBound { break }
                    continue
                }
                var piece = InlineTextSource.rebased(
                    whole.attributedSubstring(from: NSRange(location: pick.s, length: pick.e - pick.s)), cut: pick.s)
                // a line broken at a soft hyphen shows the hyphen the formatter made room for.
                if hyphenW > 0, ns.character(at: pick.e - 1) == 0xAD,
                   frag.maxX >= (lineRight[key] ?? frag.maxX) - 0.5, let hf = attrs[.font] as? UIFont {
                    let m = NSMutableAttributedString(attributedString: piece)
                    m.replaceCharacters(in: NSRange(location: m.length - 1, length: 1),
                                        with: CoreTextMeasurer.hyphenString(for: hf))
                    piece = m
                }
                let b = baseline(for: item, frag: frag)
                let natural = width(pick.s, pick.e)
                // The renderer's runs end at a float where the formatter's run
                // goes on, so a text node right after a float (`…<div
                // style=float:left></div> aaaa`) lost its leading space here
                // while the formatter kept it on the line: the glyphs are the
                // fragment's right-hand part.
                var x = frag.minX
                let spaceWidth = CGFloat(CTLineGetTypographicBounds(
                    CTLineCreateWithAttributedString(NSAttributedString(string: " ", attributes: attrs)), nil, nil, nil))
                if k == 0, pick.s == 0, !justify, abs(frag.width - natural - spaceWidth) < 0.5,
                   let raw = item.node.textContent, let first = raw.first, isCollapsibleHTMLSpace(first),
                   ns.length > 0, !isSpace(0) {
                    x = frag.maxX - natural
                }
                // Text 3 §6.4: a justified line's expansion sits after each
                // opportunity; the fragment is wider than the glyphs by exactly
                // that, so the per-opportunity amount is read back from it.
                if justify, frag.width > natural + 0.25 {
                    let pieceNS = piece.string as NSString
                    // Space hanging at the line's end is not an opportunity.
                    let end = trimmedEnd(pick.s, pick.e) - pick.s
                    let count = Self.justificationOpportunities(pieceNS, upTo: end).count
                    if count > 0 {
                        piece = Self.justified(piece, per: (frag.width - natural) / CGFloat(count), upTo: end)
                    }
                }
                var decoBaselines: [UUID: CGFloat] = [:]
                for d in itemDecorations {
                    decoBaselines[d.box] = d.inRun ? (elementBaseline[d.box]?[lineKey(frag)] ?? b) : rootBaseline(for: frag)
                }
                out.append(Pending(text: piece, x: x, baseline: b,
                                   line: lineIndex[lineKey(frag)] ?? 0, bidi: bidi, decoBaselines: decoBaselines,
                                   lineTop: frag.minY))
            }
        }
        return out
    }

    /// mirror of `CSSLayoutEngine.firstLineBaselineIfAny` over the laid-out rects — the first in-flow text line's strut
    /// baseline, or the bottom of the first atomic/replaced box, in document coordinates.
    private func firstAtomicContainerBaseline(_ item: HNode) -> CGFloat? {
        var stack: [HNode] = Array(PseudoElementStore.shared.flowChildren(of: item).reversed())
        var guardCount = 0
        func strut(_ b: BoxedStyle, top: CGFloat) -> CGFloat {
            let f = Self.font(b)
            let asc = FontMetrics.contentAscent(f as CTFont), desc = FontMetrics.contentDescent(f as CTFont)
            let lh = b.style.lineHeight ?? CoreTextMeasurer.normalLineHeight(f)
            return top + (lh - (asc + desc)) / 2 + asc
        }
        while let current = stack.popLast() {
            guardCount += 1
            if guardCount > 4000 { break }
            switch current.nodeType {
            case .text:
                guard let t = current.textContent, !t.allSatisfy({ $0.isWhitespace }),
                      let owner = current.parent, let ob = styleMap[owner.id] else { continue }
                if let frag = fragmentRects[current.id]?.first { return strut(ob, top: frag.minY) }
                if let r = rects[current.id] { return strut(ob, top: r.minY) }
                continue
            case .element:
                guard let tag = current.tagName, !CSSLayoutEngine.skipTags.contains(tag),
                      let s = styleMap[current.id]?.style else { continue }
                if s.display == .none || s.isFloatingBox || s.position == .absolute || s.position == .fixed {
                    continue
                }
                if s.display.isAtomicInlineLevel || CSSLayoutEngine.replacedElements.contains(tag) {
                    if let r = rects[current.id] { return r.maxY }
                    continue
                }
                for child in PseudoElementStore.shared.flowChildren(of: current).reversed() {
                    stack.append(child)
                }
            default:
                continue
            }
        }
        return nil
    }

    /// The atomic box's baseline, measured from its margin-box top — a mirror of
    /// `CSSLayoutEngine.atomicBaselineOffset` over the laid-out rects.
    private func atomicBaselineOffset(_ node: HNode, boxed: BoxedStyle, marginBoxTop: CGFloat,
                                      height h: CGFloat) -> CGFloat {
        let style = boxed.style
        let tag = node.tagName?.lowercased() ?? ""
        let clamp: (CGFloat) -> CGFloat = { v in v.isFinite ? min(max(0, v), h) : h }
        let bt = style.border.topWidth ?? style.border.width
        let bb = style.border.bottomWidth ?? style.border.width
        let contentTop = style.margin.top + bt + style.padding.top
        let fontSize = style.fontSize ?? 16
        if tag == "input" || tag == "select" {
            let type = tag == "input" ? (node.attributes["type"] ?? "text").lowercased() : ""
            if type == "checkbox" || type == "radio" { return max(0, h - 2) }
            if type == "hidden" || type == "image" || type == "range" || type == "color" { return h }
            let contentHeight = max(0, h - contentTop - style.padding.bottom - bb - style.margin.bottom)
            guard fontSize > 0 else { return clamp(contentTop + contentHeight / 2) }
            let ascent = Self.measurer.firstLineAscent(boxedStyle: boxed)
            guard ascent > 0 else { return h }
            let inner = style.lineHeight ?? CoreTextMeasurer.normalLineHeight(Self.font(boxed))
            return clamp(contentTop + max(0, (contentHeight - inner) / 2) + ascent)
        }
        guard fontSize > 0 else { return h }
        if style.computedOverflowY != .visible { return h }
        if CSSLayoutEngine.nonBaselineReplacedTags.contains(tag) { return h }
        // `inline-flex`/`inline-grid` sit on their FIRST baseline (Flexbox 1 §8.5 / Grid 2 §11.8), as layout's
        // `firstBaselineOfAtomicContainer` places them.
        if style.display == .inlineFlex || style.display == .inlineGrid {
            guard let b = firstAtomicContainerBaseline(node) else { return h }
            return clamp(b - marginBoxTop)
        }
        func lastTextOwner() -> HNode? {
            var found: HNode?
            var stack: [HNode] = [node]
            var guardCount = 0
            while let current = stack.popLast() {
                guardCount += 1
                if guardCount > 4000 { break }
                if current.nodeType == .text, let t = current.textContent,
                   !t.allSatisfy({ $0.isWhitespace }) {
                    found = current
                    continue
                }
                if current.nodeType == .element, let t = current.tagName,
                   CSSLayoutEngine.skipTags.contains(t) { continue }
                for child in current.flatTreeChildren { stack.append(child) }
            }
            return found
        }
        func lastLineBaseline(_ owner: HNode) -> CGFloat? {
            let ob = owner.parent.flatMap { styleMap[$0.id] } ?? boxed
            let ascent = Self.measurer.firstLineAscent(boxedStyle: ob)
            guard ascent > 0 else { return nil }
            var lineTop = contentTop
            if let r = rects[owner.id], r.height > 0 {
                let lh = ob.style.lineHeight ?? CoreTextMeasurer.normalLineHeight(Self.font(ob))
                lineTop = max(contentTop, (r.maxY - marginBoxTop) - lh)
            }
            return lineTop + ascent
        }
        if tag == "button" {
            if let o = lastTextOwner() {
                guard let b = lastLineBaseline(o) else { return h }
                return clamp(b)
            }
            let a = Self.measurer.firstLineAscent(boxedStyle: boxed)
            return a > 0 ? clamp(contentTop + a) : h
        }
        guard let o = lastTextOwner(), let b = lastLineBaseline(o) else { return h }
        return clamp(b)
    }

    // MARK: - Pure text runs

    private func pureTextPieces(_ content: RunContent, owner: HNode, runRect: CGRect,
                                lineBand: Range<CGFloat>? = nil) -> [Pending] {
        let ownerStyle = styleMap[owner.id]?.style
        let ownerWS = ownerStyle?.whiteSpace ?? .normal
        // `collectAttributedTextForMeasurement`: the run's string, trailing
        // collapsible space removed, word-spacing resolved.
        let built = NSMutableAttributedString()
        for item in content.items {
            let attrs = paintAttributes(
                item.boxed, hidden: item.hidden,
                decorations: item.hidden ? [] : activeDecorations(from: item.node.parent, owner: owner))
            // the measurers' shaping break between text nodes.
            CSSLayoutEngine.appendShapingBreak(built, attributes: attrs)
            let itemStart = built.length
            built.append(NSAttributedString(string: item.text, attributes: attrs))
            if !InlineTextSource.legacy {
                built.addAttribute(InlineTextSource.key, value: InlineTextSource(
                    node: item.node, itemText: item.text as NSString, itemStart: itemStart,
                    selectable: !item.hidden && InlineTextSource.isSelectable(parent: item.node.parent, styles: styleMap)),
                                   range: NSRange(location: itemStart, length: built.length - itemStart))
            }
        }
        let trailing = trailingCollapsibleSpaceCount(built.string)
        if trailing > 0, built.length >= trailing {
            built.deleteCharacters(in: NSRange(location: built.length - trailing, length: trailing))
        }
        guard built.length > 0 else { return [] }
        let text = CoreTextMeasurer.resolveWordSpacing(built)
        let wraps = !(ownerWS == .nowrap || ownerWS == .pre)
        let width = runRect.width
        // The run frame is the line box (layout's `layoutPureTextInlineRun`),
        // `nowrap`/`pre` included: those only never break, they still align.
        let boxed = width.isFinite && width > 0 && width < 1e7
        let breaks = wraps && boxed
        // `CoreTextMeasurer.lineCount` breaks at the LayoutUnit fit width.
        let fitWidth = CoreTextMeasurer.lineFitWidth(width)
        let rtl = ownerStyle?.direction == .rtl
        let bidi: Bidi? = (rtl || CSSLayoutEngine.containsStrongRTL(built.string as NSString))
            ? Bidi(rtl: rtl, plaintext: ownerStyle?.unicodeBidi == .plaintext) : nil

        var out: [Pending] = []
        var y = runRect.minY
        var lineNo = 0
        let ns = text.string as NSString
        var start = 0
        while start <= ns.length {
            let search = NSRange(location: start, length: ns.length - start)
            let br = ns.range(of: "\n", options: [], range: search)
            let end = br.location == NSNotFound ? ns.length : br.location
            if end > start {
                let paragraph = text.attributedSubstring(from: NSRange(location: start, length: end - start))
                let box = Self.lineBox(of: paragraph)
                let ts = CTTypesetterCreateWithAttributedString(paragraph)
                var s = 0
                let len = paragraph.length
                while s < len {
                    var count = breaks ? CTTypesetterSuggestLineBreak(ts, s, Double(fitWidth)) : len - s
                    if count <= 0 { count = len - s }
                    // A banded run: lines above the band only advance; below it, stop.
                    if let lineBand, !lineBand.contains(y) {
                        if y >= lineBand.upperBound { return out }
                        lineNo += 1
                        y += box.height
                        s += count
                        continue
                    }
                    let range = CFRange(location: s, length: count)
                    let ctLine = CTTypesetterCreateLine(ts, range)
                    let typo = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
                    let visible = max(0, typo - CGFloat(CTLineGetTrailingWhitespaceWidth(ctLine)))
                    let isLastOfParagraph = s + count >= len
                    var x = runRect.minX
                    var lineText = paragraph.attributedSubstring(from: NSRange(location: s, length: count))
                    let align = CSSLayoutEngine.physicalLineAlign(
                        textAlign: ownerStyle?.textAlign, logical: ownerStyle?.textAlignLogical,
                        last: ownerStyle?.textAlignLast, isLastLine: isLastOfParagraph, rtl: rtl)
                    let extra = boxed ? width - visible : 0
                    switch align {
                    case .center: x += max(0, extra / 2)
                    case .right: x += max(0, extra)
                    case .justify:
                        // Text 3 §6.4: at the word separators / between
                        // ideographs, never inside a word.
                        let lineNS = lineText.string as NSString
                        var end = lineNS.length
                        while end > 0 {
                            let c = lineNS.character(at: end - 1)
                            guard c == 0x20 || c == 0x09 || c == 0x0A else { break }
                            end -= 1
                        }
                        let count = Self.justificationOpportunities(lineNS, upTo: end).count
                        if extra > 0.01, count > 0 {
                            lineText = Self.justified(lineText, per: extra / CGFloat(count), upTo: end)
                        } else if rtl {
                            x += max(0, extra)
                        }
                    case .left: break
                    }
                    lineText = InlineTextSource.rebased(lineText, cut: start + s)
                    out.append(Pending(text: lineText, x: x, baseline: y + box.ascent, line: lineNo, bidi: bidi,
                                       lineTop: y))
                    lineNo += 1
                    y += box.height
                    s += count
                    if lineNo > 20000 { break }
                }
            } else {
                // An empty paragraph still generates a full line box.
                y += Self.emptyLineHeight(of: text, at: min(start, max(0, ns.length - 1)))
                lineNo += 1
            }
            if br.location == NSNotFound { break }
            start = end + 1
        }
        return out
    }

    /// `CoreTextMeasurer.lineBoxHeight`: the tallest half-leading-adjusted
    /// extent of the fonts in the string, and that extent's ascent.
    private static func lineBox(of s: NSAttributedString) -> (height: CGFloat, ascent: CGFloat) {
        var best: (CGFloat, CGFloat) = (0, 0)
        s.enumerateAttributes(in: NSRange(location: 0, length: s.length), options: []) { attrs, _, _ in
            guard let font = attrs[.font] as? UIFont else { return }
            let used = (attrs[.paragraphStyle] as? NSParagraphStyle)?.maximumLineHeight ?? 0
            let lh = used > 0 ? used : CoreTextMeasurer.normalLineHeight(font)
            let m = CoreTextMeasurer.contentAreaMetrics(font)
            let e = CSSLayoutEngine.inlineBoxExtent(ascent: m.0, descent: m.1, lineHeight: lh)
            if e.0 + e.1 > best.0 { best = (e.0 + e.1, e.0) }
        }
        return (best.0, best.1)
    }

    private static func emptyLineHeight(of s: NSAttributedString, at index: Int) -> CGFloat {
        guard s.length > 0 else { return 0 }
        let i = min(max(0, index), s.length - 1)
        if let ps = s.attribute(.paragraphStyle, at: i, effectiveRange: nil) as? NSParagraphStyle,
           ps.minimumLineHeight > 0 { return ps.minimumLineHeight }
        if let font = s.attribute(.font, at: i, effectiveRange: nil) as? UIFont {
            return CoreTextMeasurer.normalLineHeight(font)
        }
        return 0
    }

    // MARK: - line-clamp and text-overflow

    private func applyLineClampAndEllipsis(_ input: [Pending], owner: HNode) -> [Pending] {
        guard let ownerBoxed = styleMap[owner.id] else { return input }
        let style = ownerBoxed.style
        var pieces = input
        var ellipsisLines: Set<Int> = []
        // `-webkit-line-clamp`: only the first n lines are painted, and the last
        // of them ends in an ellipsis when content was dropped.
        if let clamp = style.lineClamp, clamp > 0 {
            let lastLine = pieces.map(\.line).max() ?? 0
            if lastLine >= clamp {
                pieces.removeAll { $0.line >= clamp }
                ellipsisLines.insert(clamp - 1)
            }
        }
        // CSS Overflow 3 §3.2: `text-overflow` applies to a block container
        // whose `overflow` is not `visible`; every line box that overflows its
        // end edge is cut so the "…" fits.
        let overflowX = style.computedOverflowX
        let wantsEllipsis = style.textOverflowEllipsis && overflowX != .visible
        guard (wantsEllipsis || !ellipsisLines.isEmpty), let ownerRect = rects[owner.id] else { return pieces }
        let br = style.border.rightWidth ?? style.border.width
        let contentRight = ownerRect.maxX - br - style.padding.right

        func trimmedWidth(_ p: Pending) -> CGFloat {
            let l = Self.makeLine(p.text, bidi: p.bidi)
            let typo = CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil))
            return max(0, typo - CGFloat(CTLineGetTrailingWhitespaceWidth(l)))
        }
        if wantsEllipsis {
            var lineRight: [Int: CGFloat] = [:]
            for p in pieces {
                let r = p.x + trimmedWidth(p)
                lineRight[p.line] = max(lineRight[p.line] ?? -.greatestFiniteMagnitude, r)
            }
            for (line, right) in lineRight where right > contentRight + 0.5 { ellipsisLines.insert(line) }
        }
        guard !ellipsisLines.isEmpty else { return pieces }

        let ellipsisAttrs = paintAttributes(ownerBoxed, decorations: activeDecorations(from: owner, owner: owner))
        let ellipsis = NSAttributedString(string: "\u{2026}", attributes: ellipsisAttrs)
        let ellipsisWidth = CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(ellipsis), nil, nil, nil))
        let limit = contentRight - ellipsisWidth

        var result: [Pending] = []
        var byLine: [Int: [Pending]] = [:]
        for p in pieces { byLine[p.line, default: []].append(p) }
        for line in byLine.keys.sorted() {
            let linePieces = byLine[line]!.sorted { $0.x < $1.x }
            guard ellipsisLines.contains(line) else { result.append(contentsOf: linePieces); continue }
            var end: CGFloat = linePieces.first?.x ?? limit
            var baseline = linePieces.first?.baseline ?? 0
            for var p in linePieces {
                if p.x >= limit - 0.01 { break }
                let l = Self.makeLine(p.text, bidi: nil)
                let ns = p.text.string as NSString
                var keep = 0
                var i = 0
                while i < ns.length {
                    let r = ns.rangeOfComposedCharacterSequence(at: i)
                    let next = r.location + max(1, r.length)
                    if p.x + CTLineGetOffsetForStringIndex(l, next, nil) > limit + 0.01 { break }
                    keep = next
                    i = next
                }
                if keep < ns.length {
                    guard keep > 0 else { break }
                    p.text = p.text.attributedSubstring(from: NSRange(location: 0, length: keep))
                    end = p.x + CTLineGetOffsetForStringIndex(l, keep, nil)
                    baseline = p.baseline
                    result.append(p)
                    break
                }
                end = p.x + CTLineGetOffsetForStringIndex(l, keep, nil)
                baseline = p.baseline
                result.append(p)
            }
            result.append(Pending(text: ellipsis, x: min(end, limit), baseline: baseline, line: line))
        }
        return result
    }

    // MARK: - View

    private struct Built {
        let line: CTLine
        let x: CGFloat
        let baseline: CGFloat
        let text: NSAttributedString
        let lineNo: Int
        let decoBaselines: [UUID: CGFloat]
    }

    /// A page coordinate a text run may use: finite and inside ±1e6 pt. Layout
    /// output is always inside that; anything else is a measurement sentinel
    /// (`greatestFiniteMagnitude`, "unconstrained") that leaked into a
    /// fragment rect or run frame ("Ladder fix: text run frames are always
    /// finite": a `pre` + `text-align: right` line at x = 1.8e308 made a
    /// 1.8e308-wide view, and `layer.render(in:)` captured the page blank).
    static let maxPaintExtent: CGFloat = 1e6
    static func isPaintable(_ v: CGFloat) -> Bool { v.isFinite && abs(v) <= maxPaintExtent }
    static func isPaintable(_ r: CGRect) -> Bool {
        !r.isNull && isPaintable(r.minX) && isPaintable(r.minY) && isPaintable(r.maxX) && isPaintable(r.maxY)
    }

    private func makeRunContent(_ pending: [Pending], runRect: CGRect?, origin: CGPoint,
                                owner: HNode, scale: CGFloat) -> InlineTextRun? {
        var built: [Built] = []
        // Defensive clamp: a run frame or piece outside the paintable range is
        // dropped (and reported under HYDRADOM_TEXT_DEBUG=1) instead of growing the
        // view to it — the rule itself lives in layout (`lineBand`).
        func reject(_ what: String) {
            guard Self.debug else { return }
            let st = styleMap[owner.id]?.style
            print("[TextPaint] non-finite run geometry dropped: \(what) owner=<\(owner.tagName ?? "#text")> "
                  + "id=\(owner.attributes["id"] ?? "-") class=\(owner.attributes["class"] ?? "-") "
                  + "rect=\(rects[owner.id].map { "\($0)" } ?? "-") ws=\(st?.whiteSpace.map { "\($0)" } ?? "-") "
                  + "align=\(st?.textAlign.map { "\($0)" } ?? "-") text=\(pending.map { $0.text.string }.joined().prefix(60).debugDescription)")
        }
        var ink = CGRect.null
        if let runRect {
            if Self.isPaintable(runRect) { ink = runRect } else { reject("runRect=\(runRect)") }
        }
        for p in pending {
            guard Self.isPaintable(p.x), Self.isPaintable(p.baseline) else {
                reject("piece x=\(p.x) baseline=\(p.baseline)")
                continue
            }
            let line = Self.makeLine(p.text, bidi: p.bidi)
            // A reordered line is placed by its glyphs' visual left edge, the
            // way the formatter measured it (`glyphExtent`).
            var x = p.x
            if p.bidi != nil, CSSLayoutEngine.lineHasRTLRuns(line),
               let ext = CSSLayoutEngine.glyphExtent(line, 0, p.text.length) {
                x -= ext.x
            }
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let w = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            // Glyph ink can reach a little past the typographic box (italic
            // overhang). Kept small: an `overflow: auto` box sizes its scroll
            // content from its subviews' frames.
            let pad: CGFloat = 1
            ink = ink.union(CGRect(x: x - pad, y: p.baseline - ascent - pad,
                                   width: w + 2 * pad, height: ascent + descent + 2 * pad))
            built.append(Built(line: line, x: x, baseline: p.baseline, text: p.text,
                               lineNo: p.line, decoBaselines: p.decoBaselines))
        }
        guard !built.isEmpty, !ink.isNull, ink.width.isFinite, ink.height.isFinite else { return nil }

        // Text decorations, in page coordinates so the device-pixel snapping is WebKit's (root coordinates): per styled
        // range, every decorating box's lines (TD3 §2.5), outermost first.
        var rightmost: [Int: Int] = [:]
        for (i, b) in built.enumerated() where rightmost[b.lineNo].map({ b.x > built[$0].x }) ?? true {
            rightmost[b.lineNo] = i
        }
        var decorations: [InlineTextDecoration] = []
        var shadowed: [(CGRect, [InlineTextShadow])] = []
        for (i, b) in built.enumerated() {
            let s = b.text
            let ns = s.string as NSString
            s.enumerateAttribute(Self.paintKey, in: NSRange(location: 0, length: s.length), options: []) { value, range, _ in
                guard let info = value as? PaintInfo else { return }
                var end = range.location + range.length
                // White space hanging at the end of a line is not decorated;
                // a space inside the line is (it belongs to its text box).
                let hangs = end == s.length && rightmost[b.lineNo] == i
                while end > range.location {
                    let c = ns.character(at: end - 1)
                    if c == 0x0A || (hangs && (c == 0x20 || c == 0x09)) { end -= 1 } else { break }
                }
                guard end > range.location else { return }
                var x0 = b.x + CTLineGetOffsetForStringIndex(b.line, range.location, nil)
                var x1 = b.x + CTLineGetOffsetForStringIndex(b.line, end, nil)
                if CSSLayoutEngine.lineHasRTLRuns(b.line),
                   let ext = CSSLayoutEngine.glyphExtent(b.line, range.location, end) {
                    x0 = b.x + ext.x
                    x1 = x0 + ext.width
                }
                let lo = min(x0, x1), hi = max(x0, x1)
                let textRange = NSRange(location: range.location, length: end - range.location)
                let skip: (CGRect, CGFloat) -> [CGRect]? = { band, dilation in
                    Self.skipInkGaps(band: band, dilation: dilation,
                                     intersections: Self.glyphIntersections(b.line, origin: CGPoint(x: b.x, y: b.baseline),
                                                                            range: textRange, band: band))
                }
                var rangeInk = CGRect.null
                for d in info.decorations.reversed() {
                    var lines = Self.decorationLines(d, x0: lo, x1: hi, baseline: b.decoBaselines[d.box] ?? b.baseline,
                                                     scale: scale, skip: info.skipInk ? skip : nil)
                    for k in lines.indices {
                        lines[k].piece = i
                        lines[k].shadows = info.shadows
                        rangeInk = rangeInk.union(lines[k].bounds)
                    }
                    decorations += lines
                }
                if !info.shadows.isEmpty {
                    var a: CGFloat = 0, dsc: CGFloat = 0
                    CTLineGetTypographicBounds(b.line, &a, &dsc, nil)
                    shadowed.append((rangeInk.union(CGRect(x: lo - 1, y: b.baseline - a - 1, width: hi - lo + 2, height: a + dsc + 2)),
                                     info.shadows))
                }
            }
        }
        for d in decorations { ink = ink.union(d.bounds) }
        // `text-shadow` paints outside the glyphs' box (TD3 §5): the backing
        // store must hold every shadow (offset, plus the blur's reach).
        for (r, shadows) in shadowed {
            for sh in shadows {
                let reach = 2 * sh.blur + 1
                ink = ink.union(r.offsetBy(dx: sh.offset.width, dy: sh.offset.height).insetBy(dx: -reach, dy: -reach))
            }
        }
        guard Self.isPaintable(ink) else {
            if !ink.isNull { reject("ink=\(ink)") }
            return nil
        }
        // Whole-point edges: a backing store at a fractional offset is
        // resampled when composited, which blurs every glyph.
        ink = CGRect(x: floor(ink.minX), y: floor(ink.minY),
                     width: ceil(ink.maxX) - floor(ink.minX), height: ceil(ink.maxY) - floor(ink.minY))
        let frame = CGRect(x: ink.minX - origin.x, y: ink.minY - origin.y,
                           width: max(0, ink.width), height: max(0, ink.height))
        let run = InlineTextRun(
            frame: frame,
            pieces: built.map {
                InlineTextPiece(line: $0.line, origin: CGPoint(x: $0.x - ink.minX, y: $0.baseline - ink.minY))
            },
            decorations: decorations.map { $0.offsetBy(dx: -ink.minX, dy: -ink.minY) })
        if Self.debug, !decorations.isEmpty {
            // every decoration line (page coordinates) and the baselines they hang from.
            print("[TextDeco] frame=\(frame) decos=\(decorations.map { $0.bounds }) baselines=\(built.map { ($0.text.string, $0.baseline, $0.decoBaselines.values.sorted()) })")
        }
        return run
    }

    // MARK: - Text decoration geometry

    /// WebKit's decoration geometry (`TextBoxPainter` / `TextDecorationPainter`
    /// / `GraphicsContext::computeLineBoundsAndAntialiasingModeForText`), in
    /// page coordinates, for decorating box `d` over [x0, x1] of a line whose
    /// baseline for `d` is `B`:
    ///   * thickness (TD4 §4.1): `auto` = font-size / 16, `from-font` = the
    ///     font's underline thickness, else the length / % of 1em — ceiled to
    ///     a device pixel;
    ///   * underline (§3.3, `text-underline-position: auto`): its top edge at
    ///     `B + max(1, ceil(font-size / 32))`, or at `B + text-underline-offset`;
    ///     `from-font` at the font's underline position, `under` below the
    ///     descent;
    ///   * overline at the top of the content area (`B - ascent`);
    ///   * line-through centred at `2/3 ascent + auto thickness / 2` below it;
    ///   * the top edge is ceiled and the left edge rounded to device pixels;
    ///   * `double`: a second line 2 × thickness lower; `dotted`/`dashed`:
    ///     a stroked line; `wavy`: WebKit's cubic wave (control-point distance
    ///     1.5/16 em, step em/4.5), pushed away from the text by the distance.
    /// `skip` (TD4 §4.3 `text-decoration-skip-ink: auto`) returns the parts of
    /// a band left between the glyphs; underline and overline only.
    private static func decorationLines(_ d: ActiveDecoration, x0: CGFloat, x1: CGFloat, baseline B: CGFloat,
                                        scale D: CGFloat,
                                        skip: ((CGRect, CGFloat) -> [CGRect]?)?) -> [InlineTextDecoration] {
        let lines = d.lines
        guard lines.underline || lines.overline || lines.lineThrough, x1 > x0 else { return [] }
        let S = d.fontSize
        let ct = d.font as CTFont
        let A = FontMetrics.contentAscent(ct), De = FontMetrics.contentDescent(ct)
        func ceilDev(_ v: CGFloat) -> CGFloat { ceil(v * D - 0.001) / D }
        let autoT = max(ceilDev(S / 16), 1 / D)
        var T: CGFloat
        switch lines.thickness {
        case .auto: T = autoT
        case .fromFont:
            let f = CTFontGetUnderlineThickness(ct)
            T = f > 0 ? ceilDev(f) : autoT
        case .px(let v): T = ceilDev(v)
        case .percent(let f): T = ceilDev(f * S)
        }
        T = max(T, 1 / D)
        func length(_ l: CSSTextDecorationLength) -> CGFloat? {
            switch l {
            case .px(let v): return v
            case .percent(let f): return f * S
            case .auto, .fromFont: return nil
            }
        }
        let wavy = lines.style == .wavy
        let cpd = S * 1.5 / 16, step = max(0.5, S / 4.5)
        let left = (x0 * D).rounded() / D
        let width = x1 - x0
        var out: [InlineTextDecoration] = []
        func emit(_ y: CGFloat, over: Bool, skipsInk: Bool) {
            let top = ceilDev(y)
            var bandHeight = T
            var dec: InlineTextDecoration
            switch lines.style {
            case .solid:
                dec = .init(shape: .rects([CGRect(x: left, y: top, width: width, height: T)]), color: d.color)
            case .double:
                bandHeight = 3 * T
                dec = .init(shape: .rects([CGRect(x: left, y: top, width: width, height: T),
                                           CGRect(x: left, y: top + 2 * T, width: width, height: T)]), color: d.color)
            case .dotted, .dashed:
                let r = CGRect(x: left, y: top, width: width, height: T)
                let p = CGMutablePath()
                p.move(to: CGPoint(x: r.minX, y: r.midY))
                p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
                let w = r.height
                dec = .init(shape: .stroke(p, width: w, dash: lines.style == .dotted ? [w, w] : [3 * w, 3 * w]),
                            color: d.color)
            case .wavy:
                let p = CGMutablePath()
                var x = left - 2 * step
                let end = left + width + 2 * step
                p.move(to: CGPoint(x: x, y: top))
                while x + 2 * step <= end + 2 * step {
                    p.addCurve(to: CGPoint(x: x + 2 * step, y: top),
                               control1: CGPoint(x: x + step, y: top + cpd),
                               control2: CGPoint(x: x + step, y: top - cpd))
                    x += 2 * step
                }
                dec = .init(shape: .stroke(p, width: T, dash: []), color: d.color)
                dec.clip = [CGRect(x: left, y: top - cpd - T / 2, width: width, height: T + 2 * cpd)]
            }
            dec.overText = over
            if skipsInk, !wavy, let skip, let gaps = skip(CGRect(x: left, y: top, width: width, height: bandHeight), T) {
                if gaps.isEmpty { return }
                dec.clip = gaps
            }
            out.append(dec)
        }
        if lines.underline {
            let gap = max(1, ceil(S / 16 / 2))
            var y: CGFloat
            switch d.underlinePosition {
            // `under`: below the text run's content box plus the gap; `from-font`:
            // the font's underline position, which CoreText gives as the
            // line's centre.
            case .under: y = B + De + gap + max(0, length(d.underlineOffset) ?? 0)
            case .fromFont: y = B - CTFontGetUnderlinePosition(ct) - T / 2 + (length(d.underlineOffset) ?? 0)
            case .auto: y = B + (length(d.underlineOffset) ?? gap)
            }
            if wavy { y += cpd }
            emit(y, over: false, skipsInk: true)
        }
        if lines.overline {
            emit(B - A - (wavy ? cpd : 0), over: false, skipsInk: true)
        }
        if lines.lineThrough {
            emit(B - A + 2 * A / 3 + autoT / 2 - T / 2, over: true, skipsInk: false)
        }
        return out
    }

    /// The x-ranges (page coordinates) where the glyphs of `range` in `line`
    /// (baseline-left at `origin`) cross `band` — WebKit's
    /// `Font::dashesForIntersectionsWithRect`, one interval per glyph.
    private static func glyphIntersections(_ line: CTLine, origin: CGPoint, range: NSRange,
                                           band: CGRect) -> [(CGFloat, CGFloat)] {
        var out: [(CGFloat, CGFloat)] = []
        let bandPath = CGPath(rect: band, transform: nil)
        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            let sr = CTRunGetStringRange(run)
            guard sr.location < range.location + range.length, sr.location + sr.length > range.location else { continue }
            let attrs = CTRunGetAttributes(run) as NSDictionary
            guard let fontRef = attrs[kCTFontAttributeName] else { continue }
            let font = fontRef as! CTFont
            let n = CTRunGetGlyphCount(run)
            guard n > 0 else { continue }
            var glyphs = [CGGlyph](repeating: 0, count: n)
            var pos = [CGPoint](repeating: .zero, count: n)
            var idx = [CFIndex](repeating: 0, count: n)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &pos)
            CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &idx)
            for k in 0..<n {
                guard idx[k] >= range.location, idx[k] < range.location + range.length else { continue }
                var g = glyphs[k]
                var box = CGRect.zero
                CTFontGetBoundingRectsForGlyphs(font, .horizontal, &g, &box, 1)
                let gx = origin.x + pos[k].x, gy = origin.y - pos[k].y
                let glyphBox = CGRect(x: gx + box.minX, y: gy - box.maxY, width: box.width, height: box.height)
                guard glyphBox.intersects(band) else { continue }
                var t = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: gx, ty: gy)
                guard let path = CTFontCreatePathForGlyph(font, g, &t) else { continue }
                let hit = path.intersection(bandPath).boundingBoxOfPath
                guard !hit.isNull, hit.width > 0 else { continue }
                out.append((hit.minX, hit.maxX))
            }
        }
        return out
    }

    /// WebKit's `translateIntersectionPointsToSkipInkBoundaries`: each glyph
    /// interval dilated by `dilation` (the line's thickness), overlaps merged,
    /// and the line kept only in the gaps longer than `dilation`. nil = no
    /// glyph crosses the band (draw it whole); [] = nothing is left.
    private static func skipInkGaps(band: CGRect, dilation: CGFloat, intersections: [(CGFloat, CGFloat)]) -> [CGRect]? {
        guard !intersections.isEmpty else { return nil }
        let tuples = intersections.map { ($0.0 - band.minX - dilation, $0.1 - band.minX + dilation) }
            .sorted { $0.0 < $1.0 }
        var merged: [(CGFloat, CGFloat)] = []
        for t in tuples {
            if let last = merged.last, t.0 <= last.1 {
                merged[merged.count - 1] = (last.0, max(last.1, t.1))
            } else {
                merged.append(t)
            }
        }
        let slack = max(4, band.height)
        func gap(_ a: CGFloat, _ b: CGFloat) -> CGRect {
            CGRect(x: band.minX + a, y: band.minY - slack, width: b - a, height: band.height + 2 * slack)
        }
        var gaps: [CGRect] = []
        var previous: CGFloat = 0
        for iv in merged {
            if iv.0 - previous > dilation { gaps.append(gap(previous, iv.0)) }
            previous = iv.1
        }
        if band.width - previous > dilation { gaps.append(gap(previous, band.width)) }
        return gaps
    }
}

extension InlineTextDecoration {
    /// The same line moved by (dx, dy) — page to view coordinates.
    func offsetBy(dx: CGFloat, dy: CGFloat) -> InlineTextDecoration {
        var d = self
        switch shape {
        case .rects(let rs): d.shape = .rects(rs.map { $0.offsetBy(dx: dx, dy: dy) })
        case .stroke(let p, let w, let dash):
            var t = CGAffineTransform(translationX: dx, y: dy)
            d.shape = .stroke(p.copy(using: &t) ?? p, width: w, dash: dash)
        }
        d.clip = clip?.map { $0.offsetBy(dx: dx, dy: dy) }
        return d
    }
}
#endif
