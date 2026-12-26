import SwiftUI

// MARK: - CSS Enums

nonisolated public enum CSSDisplay: Sendable, Hashable {
    case block, inline, flex, inlineFlex, inlineBlock, none, listItem, contents, grid, inlineGrid
    // CSS 2.1 §17.2 internal table display types. These used to collapse to
    // `.block`, so `display: table` on a `<div>` (and the whole
    // `div/display:table-row/table-cell` idiom) never reached the table
    // algorithm and laid out as a full-width stack of blocks.
    case table, inlineTable, tableRow, tableRowGroup, tableCell, tableCaption
    case tableColumn, tableColumnGroup

    /// True for the display types that participate in a table formatting
    /// context rather than generating a block box of their own.
    public var isInternalTable: Bool {
        switch self {
        case .tableRow, .tableRowGroup, .tableCell, .tableCaption,
             .tableColumn, .tableColumnGroup:
            return true
        default:
            return false
        }
    }

    /// Display 3 §2.1: the inline-level boxes that are one atomic box on a line — `inline flow-root`, `inline flex`,
    /// `inline grid`, `inline table`.
    public var isAtomicInlineLevel: Bool {
        switch self {
        case .inlineBlock, .inlineFlex, .inlineGrid, .inlineTable: return true
        default: return false
        }
    }
}

/// Lists 3 §3.4.
nonisolated public enum CSSListStylePosition: Sendable, Hashable {
    case outside, inside
}

nonisolated public enum CSSTextAlign: Sendable, Hashable {
    case left, center, right, justify
}

/// Text Decoration 3/4: the non-inherited `text-decoration-*` longhands of one element. They do not inherit; they
/// *propagate* at paint (TD3 §2.5): `InlineTextPainter` walks from each text run to its decorating ancestors and draws
/// each one's lines with that box's style, colour and thickness.
nonisolated public struct CSSTextDecoration: Sendable, Hashable {
    public var underline: Bool = false
    public var lineThrough: Bool = false
    public var overline: Bool = false
    /// `blink` is valid (and computed) but never painted (TD3 §2.1).
    public var blink: Bool = false
    /// `text-decoration-style` (TD3 §2.3).
    public var style: CSSTextDecorationStyle = .solid
    /// `text-decoration-color` (TD3 §2.4); nil = `currentColor` of this element.
    public var color: Color? = nil
    /// `text-decoration-thickness` (TD4 §4.1).
    public var thickness: CSSTextDecorationLength = .auto

    public var hasLines: Bool { underline || lineThrough || overline }
}

/// `text-decoration-style` (TD3 §2.3).
nonisolated public enum CSSTextDecorationStyle: Sendable, Hashable {
    case solid, double, dotted, dashed, wavy
}

/// `auto | from-font | <length> | <percentage>` — `text-decoration-thickness`
/// and `text-underline-offset` (TD4 §4.1, §4.2; a percentage is of 1em and
/// stays a percentage in the computed value).
nonisolated public enum CSSTextDecorationLength: Sendable, Hashable {
    case auto, fromFont, px(CGFloat), percent(CGFloat)
}

/// `text-underline-position` (TD4 §3.1; inherited).
nonisolated public enum CSSTextUnderlinePosition: Sendable, Hashable {
    case auto, fromFont, under
}

/// One `text-shadow` layer (TD3 §5; the first layer paints on top).
nonisolated public struct CSSTextShadow: Sendable, Hashable {
    public var offsetX: CGFloat = 0
    public var offsetY: CGFloat = 0
    public var blur: CGFloat = 0
    /// nil = `currentColor` (the text's own `color`).
    public var color: Color? = nil
}

nonisolated public enum CSSFlexDirection: Sendable, Hashable {
    case row, column, rowReverse, columnReverse
}

nonisolated public enum CSSFlexWrap: Sendable, Hashable {
    case nowrap, wrap, wrapReverse
}

// Box Alignment 3 keywords: `start`/`end` follow the container's writing mode, `self-start`/`self-end` the item's,
// `left`/`right` are physical — under `row-reverse`, `rtl` or `wrap-reverse` each differs from `flex-start`/`flex-end`,
// so they are kept as computed. `first baseline` is `baseline`. Flex layout maps them onto its axes
// (`CSSFlexLayout.swift`); an axis that is never reversed uses `unreversed`.
nonisolated public enum CSSJustifyContent: Sendable, Hashable {
    case flexStart, flexEnd, center, spaceBetween, spaceAround, spaceEvenly
    case start, end, left, right

    public var cssKeyword: String {
        switch self {
        case .flexStart: "flex-start"; case .flexEnd: "flex-end"; case .center: "center"
        case .spaceBetween: "space-between"; case .spaceAround: "space-around"; case .spaceEvenly: "space-evenly"
        case .start: "start"; case .end: "end"; case .left: "left"; case .right: "right"
        }
    }
}

nonisolated public enum CSSAlignItems: Sendable, Hashable {
    case flexStart, flexEnd, center, baseline, stretch
    case start, end, selfStart, selfEnd, lastBaseline

    public var cssKeyword: String {
        switch self {
        case .flexStart: "flex-start"; case .flexEnd: "flex-end"; case .center: "center"
        case .baseline: "baseline"; case .stretch: "stretch"
        case .start: "start"; case .end: "end"; case .selfStart: "self-start"; case .selfEnd: "self-end"
        case .lastBaseline: "last baseline"
        }
    }

    /// The value in an axis that is never reversed (grid, block): start-like
    /// keywords are `flex-start`, end-like ones `flex-end`, `last baseline` is
    /// `baseline`.
    public var unreversed: CSSAlignItems {
        switch self {
        case .start, .selfStart: .flexStart
        case .end, .selfEnd: .flexEnd
        case .lastBaseline: .baseline
        default: self
        }
    }
}

nonisolated public enum CSSAlignSelf: Sendable, Hashable {
    case auto, flexStart, flexEnd, center, baseline, stretch
    case start, end, selfStart, selfEnd, lastBaseline

    public var cssKeyword: String {
        switch self {
        case .auto: "auto"; case .flexStart: "flex-start"; case .flexEnd: "flex-end"; case .center: "center"
        case .baseline: "baseline"; case .stretch: "stretch"
        case .start: "start"; case .end: "end"; case .selfStart: "self-start"; case .selfEnd: "self-end"
        case .lastBaseline: "last baseline"
        }
    }

    /// `align-self` with `auto` resolved to the container's `align-items`.
    public func resolved(_ alignItems: CSSAlignItems) -> CSSAlignItems {
        switch self {
        case .auto: alignItems
        case .flexStart: .flexStart; case .flexEnd: .flexEnd; case .center: .center
        case .baseline: .baseline; case .stretch: .stretch
        case .start: .start; case .end: .end; case .selfStart: .selfStart; case .selfEnd: .selfEnd
        case .lastBaseline: .lastBaseline
        }
    }
}

nonisolated public enum CSSAlignContent: Sendable, Hashable {
    case flexStart, flexEnd, center, spaceBetween, spaceAround, spaceEvenly, stretch
    case start, end

    public var cssKeyword: String {
        switch self {
        case .flexStart: "flex-start"; case .flexEnd: "flex-end"; case .center: "center"
        case .spaceBetween: "space-between"; case .spaceAround: "space-around"; case .spaceEvenly: "space-evenly"
        case .stretch: "stretch"; case .start: "start"; case .end: "end"
        }
    }
}

nonisolated public enum CSSFlexBasis: Sendable, Hashable {
    case auto
    /// `flex-basis: content` (Flexbox 1 §7.2.1): the max-content size, ignoring `width`/`height`.
    case content
    case length(CGFloat)
    case percent(CGFloat)
}

nonisolated public enum CSSOverflow: Sendable, Hashable {
    /// `clip`: clips like `hidden` (at the padding box, `overflow-clip-margin: 0`) but is not a scroll container and
    /// makes no BFC (Overflow 3 §3).
    case visible, hidden, scroll, auto, clip
}

nonisolated public enum CSSVisibility: Sendable, Hashable {
    case visible, hidden, collapse
}

/// CSS Images 3 §6.1 `image-rendering`: `pixelated` / `crisp-edges` magnify with nearest-neighbour sampling.
nonisolated public enum CSSImageRendering: Sendable, Hashable {
    case auto, smooth, highQuality, pixelated, crispEdges
    public var usesNearestNeighbour: Bool { self == .pixelated || self == .crispEdges }
}

nonisolated public enum CSSWhiteSpace: Sendable, Hashable {
    case normal, nowrap, pre, preWrap, preLine, breakSpaces

    /// CSS Text 4 §3: `white-space` is the shorthand of `white-space-collapse` and
    /// `text-wrap-mode`; this value with its wrap mode replaced (`text-wrap: nowrap`, Tailwind's
    /// `text-nowrap`). preserve-breaks / break-spaces have no legacy keyword without wrapping,
    /// so `pre-line` + nowrap stays `pre-line` and `break-spaces` + nowrap becomes `pre`.
    public func withWrapMode(_ mode: CSSTextWrapMode) -> CSSWhiteSpace {
        switch (self, mode) {
        case (.normal, .nowrap), (.nowrap, .nowrap): return .nowrap
        case (.normal, .wrap), (.nowrap, .wrap): return .normal
        case (.pre, .nowrap), (.preWrap, .nowrap), (.breakSpaces, .nowrap): return .pre
        case (.pre, .wrap), (.preWrap, .wrap): return .preWrap
        case (.preLine, _): return .preLine
        case (.breakSpaces, .wrap): return .breakSpaces
        }
    }
}

/// CSS Text 4 `text-wrap-mode` (also set by the `text-wrap` shorthand).
nonisolated public enum CSSTextWrapMode: Sendable, Hashable { case wrap, nowrap }

nonisolated public enum CSSTextTransform: Sendable, Hashable {
    case none, uppercase, lowercase, capitalize
    /// Text 3 §2.1 `full-width`: ASCII → the U+FF01…FF5E forms.
    case fullWidth
}

// Text 3 §6.1/§6.3, Writing Modes 3 §2.
/// The flow-relative `text-align` keywords. `textAlign` keeps the LTR physical
/// mapping (every paint site switches over it); this remembers that the author
/// wrote `start`/`end` so the computed value and an RTL line can resolve it.
nonisolated public enum CSSTextAlignLogical: Sendable, Hashable { case start, end }
/// `text-align-last` (Text 3 §6.3). `auto` is nil.
nonisolated public enum CSSTextAlignLast: Sendable, Hashable { case start, end, left, right, center, justify }
/// `direction` (Writing Modes 3 §2.1).
nonisolated public enum CSSDirection: Sendable, Hashable { case ltr, rtl }
/// `unicode-bidi` (Writing Modes 3 §2.2).
nonisolated public enum CSSUnicodeBidi: Sendable, Hashable { case normal, embed, isolate, bidiOverride, isolateOverride, plaintext }
/// `line-break` (Text 3 §5.3); only `anywhere` changes our breaking.
nonisolated public enum CSSLineBreak: Sendable, Hashable { case auto, loose, normal, strict, anywhere }
/// `hyphens` (Text 3 §5.4).
nonisolated public enum CSSHyphens: Sendable, Hashable { case none, manual, auto }

nonisolated public enum CSSWordBreak: Sendable, Hashable {
    case normal, breakAll, keepAll, breakWord
}

/// CSS Text §5.5 `overflow-wrap` (and its legacy alias `word-wrap`). This used to
/// be folded into `CSSWordBreak.breakWord`, which lost the distinction that
/// matters: `anywhere` also changes the element's **min-content** size, while
/// `break-word` does not.
nonisolated public enum CSSOverflowWrap: Sendable, Hashable {
    case normal, breakWord, anywhere
}

nonisolated public enum CSSObjectFit: Sendable, Hashable {
    case fill, contain, cover, none, scaleDown
}

nonisolated public enum CSSPointerEvents: Sendable, Hashable {
    case auto, none
}

nonisolated public enum CSSUserSelect: Sendable, Hashable {
    case auto, text, none, all
}

nonisolated public enum CSSFloat: Sendable, Hashable {
    case none, left, right
}

/// CSS 2.2 §9.5.2 `clear` (layout: `Layout/CSSFloatLayout.swift`).
nonisolated public enum CSSClear: Sendable, Hashable {
    case none, left, right, both

    public var cssKeyword: String {
        switch self {
        case .none: return "none"
        case .left: return "left"
        case .right: return "right"
        case .both: return "both"
        }
    }

    /// `inline-start`/`inline-end` are the logical spellings (Logical 1); in a
    /// horizontal-tb LTR document they are `left`/`right`, which is also what
    /// WebKit's `getComputedStyle` reports.
    static func parse(_ raw: String) -> CSSClear? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "none": return CSSClear.none
        case "left", "inline-start": return .left
        case "right", "inline-end": return .right
        case "both": return .both
        default: return nil
        }
    }
}

nonisolated public enum CSSPosition: Sendable, Hashable {
    case `static`, relative, absolute, fixed, sticky
}

nonisolated public struct CSSBorder: Sendable, Equatable {   // Equatable: `ResolvedStyleFields.sameContent`
    /// Specified `border-width`. Read `width` (or the per-side `*Width`) for the **used** value, which CSS 2.2 §8.5.1
    /// forces to 0 when the matching `border-style` is `none` or `hidden`. The initial value is `medium` (3 px,
    /// Backgrounds 3 §3.3), so `border-style: solid` alone draws a 3 px border; a 0 width only comes from
    /// `border-style: none`.
    public var specifiedWidth: CGFloat = 3
    public var style: String = "none"

    // Colours. Color 4 §6.3 / Backgrounds 3 §4.2: `border-color`'s initial value is `currentColor`, and `border: 4px
    // solid` (colour omitted) resets it to that — the element's own computed `color`, which the cascade may not know
    // yet when the border is parsed. A colour flagged as `currentColor` is therefore re-resolved by `ResolvedStyle`
    // whenever `color` changes (`resolveCurrentColor(_:)`), so every reader — paint, collapsed table borders, CSSOM —
    // sees the used colour. Writing a colour through the public setters clears the flag. This used to store `.clear`,
    // which painted nothing.
    private var storedColor: Color = .black
    public var colorIsCurrentColor = true
    private var storedTopColor: Color?
    private var storedRightColor: Color?
    private var storedBottomColor: Color?
    private var storedLeftColor: Color?
    /// Per-side `currentColor` (`border-top-color: currentColor`, or a side
    /// shorthand without a colour).
    public var topColorIsCurrentColor = false
    public var rightColorIsCurrentColor = false
    public var bottomColorIsCurrentColor = false
    public var leftColorIsCurrentColor = false

    public var color: Color {
        get { storedColor }
        set { storedColor = newValue; colorIsCurrentColor = false }
    }
    // Per-side colors (when set, override `color` for that side)
    public var topColor: Color? {
        get { storedTopColor }
        set { storedTopColor = newValue; topColorIsCurrentColor = false }
    }
    public var rightColor: Color? {
        get { storedRightColor }
        set { storedRightColor = newValue; rightColorIsCurrentColor = false }
    }
    public var bottomColor: Color? {
        get { storedBottomColor }
        set { storedBottomColor = newValue; bottomColorIsCurrentColor = false }
    }
    public var leftColor: Color? {
        get { storedLeftColor }
        set { storedLeftColor = newValue; leftColorIsCurrentColor = false }
    }

    /// Resolves every `currentColor`-flagged colour against the element's
    /// computed `color`.
    public mutating func resolveCurrentColor(_ current: Color) {
        if colorIsCurrentColor { storedColor = current }
        if topColorIsCurrentColor { storedTopColor = current }
        if rightColorIsCurrentColor { storedRightColor = current }
        if bottomColorIsCurrentColor { storedBottomColor = current }
        if leftColorIsCurrentColor { storedLeftColor = current }
    }

    /// Marks one side (or, with `nil`, the shorthand colour) as `currentColor`,
    /// provisionally resolved to `current` until `color` is known.
    public mutating func setCurrentColor(side: String?, provisional current: Color) {
        switch side {
        case "top": storedTopColor = current; topColorIsCurrentColor = true
        case "right": storedRightColor = current; rightColorIsCurrentColor = true
        case "bottom": storedBottomColor = current; bottomColorIsCurrentColor = true
        case "left": storedLeftColor = current; leftColorIsCurrentColor = true
        default: storedColor = current; colorIsCurrentColor = true
        }
    }
    // Per-side *specified* widths (when set, override `specifiedWidth` for that side)
    public var specifiedTopWidth: CGFloat?
    public var specifiedRightWidth: CGFloat?
    public var specifiedBottomWidth: CGFloat?
    public var specifiedLeftWidth: CGFloat?
    // Per-side styles (when set, override `style` for that side)
    public var topStyle: String?
    public var rightStyle: String?
    public var bottomStyle: String?
    public var leftStyle: String?

    /// `color: nil` is `currentColor`.
    public init(width: CGFloat = 3, color: Color? = nil, style: String = "none") {
        self.specifiedWidth = width
        if let color {
            self.storedColor = color
            self.colorIsCurrentColor = false
        }
        self.style = style
    }

    /// CSS 2.2 §8.5.1 / Backgrounds 3 §4.1: "the used value of border-width is 0
    /// if border-style is none or hidden".
    public static func styleSuppressesBorder(_ style: String) -> Bool {
        switch style.lowercased() {
        case "none", "hidden", "": return true
        default: return false
        }
    }

    /// Used `border-width` for the sides that have no per-side override.
    public var width: CGFloat {
        get { Self.styleSuppressesBorder(style) ? 0 : specifiedWidth }
        set { specifiedWidth = newValue }
    }

    /// Used width for one side: `nil` when the side has neither a per-side width
    /// nor a per-side style, so callers' `topWidth ?? width` fallback still works.
    private func usedSideWidth(_ specified: CGFloat?, _ sideStyle: String?) -> CGFloat? {
        guard specified != nil || sideStyle != nil else { return nil }
        if Self.styleSuppressesBorder(sideStyle ?? style) { return 0 }
        return specified ?? specifiedWidth
    }

    public var topWidth: CGFloat? {
        get { usedSideWidth(specifiedTopWidth, topStyle) }
        set { specifiedTopWidth = newValue }
    }
    public var rightWidth: CGFloat? {
        get { usedSideWidth(specifiedRightWidth, rightStyle) }
        set { specifiedRightWidth = newValue }
    }
    public var bottomWidth: CGFloat? {
        get { usedSideWidth(specifiedBottomWidth, bottomStyle) }
        set { specifiedBottomWidth = newValue }
    }
    public var leftWidth: CGFloat? {
        get { usedSideWidth(specifiedLeftWidth, leftStyle) }
        set { specifiedLeftWidth = newValue }
    }

    public var hasPerSideWidths: Bool {
        specifiedTopWidth != nil || specifiedRightWidth != nil
            || specifiedBottomWidth != nil || specifiedLeftWidth != nil
    }

    public var hasPerSide: Bool {
        topColor != nil || rightColor != nil || bottomColor != nil || leftColor != nil ||
        hasPerSideWidths ||
        topStyle != nil || rightStyle != nil || bottomStyle != nil || leftStyle != nil
    }

    // MARK: Longhand-exact copies

    /// One of the three border longhand families (Backgrounds 3 §3).
    public enum Part: Sendable { case width, style, color }

    /// Copies one longhand family from `source` — all four sides when `side` is nil (`border-width` / `-style` /
    /// `-color`), else one side (0 top, 1 right, 2 bottom, 3 left: `border-top-width` …) — and nothing else. The
    /// CSS-wide keywords and an invalid-at-computed-value-time `var()` declaration act on exactly the longhands of
    /// their property (Cascade 4 §7.3, Variables 1 §3.1): `border-style: solid; border-width: var(--x)` must keep the
    /// `solid` whatever `--x` does. Copying the whole `CSSBorder` struct used to reset the other two families.
    public mutating func copy(_ part: Part, side: Int?, from s: CSSBorder) {
        switch part {
        case .width:
            if let side {
                let w = [s.specifiedTopWidth, s.specifiedRightWidth, s.specifiedBottomWidth, s.specifiedLeftWidth][side]
                    ?? s.specifiedWidth
                switch side {
                case 0: specifiedTopWidth = w
                case 1: specifiedRightWidth = w
                case 2: specifiedBottomWidth = w
                default: specifiedLeftWidth = w
                }
            } else {
                specifiedWidth = s.specifiedWidth
                specifiedTopWidth = s.specifiedTopWidth; specifiedRightWidth = s.specifiedRightWidth
                specifiedBottomWidth = s.specifiedBottomWidth; specifiedLeftWidth = s.specifiedLeftWidth
            }
        case .style:
            if let side {
                let st = [s.topStyle, s.rightStyle, s.bottomStyle, s.leftStyle][side] ?? s.style
                switch side {
                case 0: topStyle = st
                case 1: rightStyle = st
                case 2: bottomStyle = st
                default: leftStyle = st
                }
            } else {
                style = s.style
                topStyle = s.topStyle; rightStyle = s.rightStyle
                bottomStyle = s.bottomStyle; leftStyle = s.leftStyle
            }
        case .color:
            if let side {
                let stored = [s.storedTopColor, s.storedRightColor, s.storedBottomColor, s.storedLeftColor][side]
                let flag = [s.topColorIsCurrentColor, s.rightColorIsCurrentColor,
                            s.bottomColorIsCurrentColor, s.leftColorIsCurrentColor][side]
                let color = stored ?? s.storedColor
                let current = stored != nil ? flag : s.colorIsCurrentColor
                switch side {
                case 0: storedTopColor = color; topColorIsCurrentColor = current
                case 1: storedRightColor = color; rightColorIsCurrentColor = current
                case 2: storedBottomColor = color; bottomColorIsCurrentColor = current
                default: storedLeftColor = color; leftColorIsCurrentColor = current
                }
            } else {
                storedColor = s.storedColor; colorIsCurrentColor = s.colorIsCurrentColor
                storedTopColor = s.storedTopColor; topColorIsCurrentColor = s.topColorIsCurrentColor
                storedRightColor = s.storedRightColor; rightColorIsCurrentColor = s.rightColorIsCurrentColor
                storedBottomColor = s.storedBottomColor; bottomColorIsCurrentColor = s.bottomColorIsCurrentColor
                storedLeftColor = s.storedLeftColor; leftColorIsCurrentColor = s.leftColorIsCurrentColor
            }
        }
    }

    /// Clears the per-side overrides of one family, so a one-value
    /// `border-width` / `-style` / `-color` sets all four sides (the per-side
    /// fields of an earlier longhand used to survive it).
    public mutating func clearPerSide(_ part: Part) {
        switch part {
        case .width:
            specifiedTopWidth = nil; specifiedRightWidth = nil; specifiedBottomWidth = nil; specifiedLeftWidth = nil
        case .style:
            topStyle = nil; rightStyle = nil; bottomStyle = nil; leftStyle = nil
        case .color:
            storedTopColor = nil; storedRightColor = nil; storedBottomColor = nil; storedLeftColor = nil
            topColorIsCurrentColor = false; rightColorIsCurrentColor = false
            bottomColorIsCurrentColor = false; leftColorIsCurrentColor = false
        }
    }
}

nonisolated public struct CSSBorderRadius: Sendable, Hashable {
    // Backgrounds 3 §5.1: every corner is a horizontal and a vertical `<length-percentage>` (a percentage of the border
    // box's width / height). `topLeft`… stay the horizontal radius in px — a percentage keeps its number there — so the
    // many "is there a radius" readers keep working; the exact per-axis values live in `axes` and every painter reads
    // the used radii through `used(in:)`. Assigning one of the scalar corners directly (UA sheet, fragment slicing,
    // clip-path `inset(… round r)`) makes that corner a circular px radius again.
    public var topLeft: CGFloat = 0 { didSet { setAxes(0, .px(topLeft), .px(topLeft)) } }
    public var topRight: CGFloat = 0 { didSet { setAxes(1, .px(topRight), .px(topRight)) } }
    public var bottomRight: CGFloat = 0 { didSet { setAxes(2, .px(bottomRight), .px(bottomRight)) } }
    public var bottomLeft: CGFloat = 0 { didSet { setAxes(3, .px(bottomLeft), .px(bottomLeft)) } }
    /// Per corner (top-left, top-right, bottom-right, bottom-left) the
    /// horizontal and vertical radius; `nil` while every corner is a circular
    /// px radius (then the scalars say everything).
    public private(set) var axes: [CSSLengthPercent]? = nil

    public init() {}

    private mutating func setAxes(_ corner: Int, _ h: CSSLengthPercent, _ v: CSSLengthPercent) {
        guard axes != nil else { return }
        axes![corner * 2] = h
        axes![corner * 2 + 1] = v
    }

    /// Sets one corner (0 top-left, 1 top-right, 2 bottom-right, 3
    /// bottom-left) to an elliptical and/or percentage radius.
    public mutating func setCorner(_ corner: Int, horizontal h: CSSLengthPercent, vertical v: CSSLengthPercent) {
        switch corner {
        case 0: topLeft = h.value
        case 1: topRight = h.value
        case 2: bottomRight = h.value
        default: bottomLeft = h.value
        }
        if !h.isPercent, !v.isPercent, h.value == v.value, axes == nil { return }
        if axes == nil {
            axes = [.px(topLeft), .px(topLeft), .px(topRight), .px(topRight),
                    .px(bottomRight), .px(bottomRight), .px(bottomLeft), .px(bottomLeft)]
        }
        setAxes(corner, h, v)
    }

    /// Backgrounds 3 §5.1 + §5.5: the used (horizontal, vertical) radii of
    /// the corners (top-left, top-right, bottom-right, bottom-left) of a box
    /// of `size`, percentages resolved and every radius scaled down by the
    /// worst overflow factor f = min(Li / Si).
    public func used(in size: CGSize) -> [CGSize] {
        var r: [CGSize]
        if let axes {
            r = (0..<4).map { i in
                CGSize(width: max(0, axes[i * 2].resolve(size.width)),
                       height: max(0, axes[i * 2 + 1].resolve(size.height)))
            }
        } else {
            r = [topLeft, topRight, bottomRight, bottomLeft].map { CGSize(width: max(0, $0), height: max(0, $0)) }
        }
        // A corner with a zero radius on either axis is square.
        for i in 0..<4 where r[i].width <= 0 || r[i].height <= 0 { r[i] = .zero }
        var f: CGFloat = 1
        func fit(_ length: CGFloat, _ sum: CGFloat) { if sum > 0 { f = min(f, length / sum) } }
        fit(size.width, r[0].width + r[1].width)
        fit(size.width, r[3].width + r[2].width)
        fit(size.height, r[0].height + r[3].height)
        fit(size.height, r[1].height + r[2].height)
        if f < 1 { r = r.map { CGSize(width: $0.width * f, height: $0.height * f) } }
        return r
    }

    public var isUniform: Bool {
        topLeft == topRight && topRight == bottomLeft && bottomLeft == bottomRight
            && (axes.map { a in a.allSatisfy { $0 == a[0] } && !a[0].isPercent } ?? true)
    }

    public var uniform: CGFloat { topLeft }

    public mutating func setAll(_ value: CGFloat) {
        topLeft = value
        topRight = value
        bottomLeft = value
        bottomRight = value
    }
}

/// One `<filter-function>` (Filter Effects 1 §13). Amounts are already
/// clamped to their valid range by the parser.
nonisolated public enum CSSFilterFunction: Sendable, Hashable {
    /// `blur(<length>)`: the standard deviation, in px.
    case blur(CGFloat)
    case brightness(Double)
    case contrast(Double)
    case grayscale(Double)
    case saturate(Double)
    case opacity(Double)
    case sepia(Double)
    case invert(Double)
    /// `hue-rotate()` in degrees.
    case hueRotate(Double)

    public var isIdentity: Bool {
        switch self {
        case .blur(let v): return v == 0
        case .brightness(let v), .contrast(let v), .saturate(let v), .opacity(let v): return v == 1
        case .grayscale(let v), .sepia(let v), .invert(let v), .hueRotate(let v): return v == 0
        }
    }
}

/// A `filter` / `backdrop-filter` value: the function list **in specified order**. Filter Effects 1 §5: every function
/// is its own primitive applied to the result of the previous one (so the list order matters, a repeated function
/// applies twice, and each result is clamped to [0, 1] before the next). It used to be one slot per function type,
/// which lost all three.
nonisolated public struct CSSFilter: Sendable, Hashable {
    public var functions: [CSSFilterFunction] = []

    /// Total `blur()` standard deviation (Gaussians compose: σ² add).
    public var blur: CGFloat {
        var v: CGFloat = 0
        for case .blur(let s) in functions { v += s * s }
        return v.squareRoot()
    }

    /// Product of the `opacity()` amounts.
    public var opacity: Double {
        var v = 1.0
        for case .opacity(let a) in functions { v *= a }
        return v
    }

    public var isIdentity: Bool { functions.allSatisfy { $0.isIdentity } }

    /// True when anything other than `blur()`/`opacity()` needs a real colour pipeline.
    public var needsColorPipeline: Bool {
        functions.contains { f in
            switch f {
            case .blur, .opacity: return false
            default: return !f.isIdentity
            }
        }
    }
}

nonisolated public struct CSSBoxShadow: Sendable, Equatable {   // Equatable: `ResolvedStyleFields.sameContent`
    public var offsetX: CGFloat = 0
    public var offsetY: CGFloat = 0
    public var blur: CGFloat = 0
    public var spread: CGFloat = 0
    public var color: Color = Color.black.opacity(0.3)
    public var inset: Bool = false
    /// Backgrounds 3 §7.1: an omitted colour (or `currentColor`) is the element's `color`, resolved at paint.
    public var colorIsCurrentColor: Bool = false
}

nonisolated public enum CSSGradientKind: Sendable, Hashable {
    case linear
    /// `radial-gradient(circle|ellipse at center, ...)`
    case radial(circle: Bool)
    /// `conic-gradient(...)` — painted from `spec` only.
    case conic
}

/// A parsed CSS gradient (linear or radial). Named for historical reasons —
/// `kind` distinguishes the two; the renderer feeds both into `CAGradientLayer`.
nonisolated public struct CSSLinearGradient: Sendable {
    public var colors: [Color] = []
    public var startPoint: UnitPoint = .top
    public var endPoint: UnitPoint = .bottom
    /// Normalised stop positions (0...1), parallel to `colors`. Positions the author
    /// omitted are interpolated so this always has `colors.count` entries.
    public var locations: [CGFloat] = []
    public var kind: CSSGradientKind = .linear
    /// The gradient as specified: angle / corner, stop lengths and hints, repeating, radial shape/size/`at`, conic. The
    /// fields above are the `CAGradientLayer` approximation kept for `mask-image`; background layers paint from this
    /// (`CSSGradientRenderer`).
    public var spec: CSSGradientSpec? = nil

    public init(colors: [Color] = [], startPoint: UnitPoint = .top, endPoint: UnitPoint = .bottom,
                locations: [CGFloat] = [], kind: CSSGradientKind = .linear) {
        self.colors = colors
        self.startPoint = startPoint
        self.endPoint = endPoint
        self.locations = locations
        self.kind = kind
    }

    /// A cheap identity for equality/hashing. `Color` is not usefully
    /// `Hashable` across construction paths, so the description is what the
    /// rest of the engine already compares gradients by.
    public var signature: String {
        var s = "\(kind)|\(startPoint.x),\(startPoint.y)|\(endPoint.x),\(endPoint.y)|"
        for c in colors { s += "\(c)," }
        s += "|"
        for l in locations { s += "\(l)," }
        if let spec { s += "|" + spec.cssText }
        return s
    }

    /// True when every stop sits at its evenly-spaced default position.
    public var hasCustomLocations: Bool {
        guard locations.count == colors.count, colors.count > 1 else { return false }
        let n = CGFloat(colors.count - 1)
        for (i, loc) in locations.enumerated() where abs(loc - CGFloat(i) / n) > 0.001 {
            return true
        }
        return false
    }
}

nonisolated public struct CSSEdgeInsets: Sendable, Hashable {
    public var top: CGFloat = 0
    public var right: CGFloat = 0
    public var bottom: CGFloat = 0
    public var left: CGFloat = 0
}

/// Per-side percentages (0…1) of a `margin` / `padding` shorthand or longhand.
/// CSS 2.2 §8.3 and §8.4: a percentage margin **or** padding resolves against
/// the *width* of the containing block on **all four sides** — `padding-top:
/// 10%` of a 200 px-wide parent is 20 px, not 10 % of anything vertical. The
/// cascade has no containing block, so the percentage is kept here and layout
/// turns it into the px that live in the matching `CSSEdgeInsets` side.
/// `nil` on a side means that side was given a real length.
nonisolated public struct CSSEdgePercents: Sendable, Hashable {
    public var top: CGFloat?
    public var right: CGFloat?
    public var bottom: CGFloat?
    public var left: CGFloat?
    /// A side given as a math function that still holds a percentage after
    /// every other unit was resolved (`padding-left: calc(10% + 5px)`, Values 4
    /// §10.1). Resolved against the same basis as a plain percentage; when set
    /// it wins over the matching fraction.
    public var topCalc: CSSCalcValue?
    public var rightCalc: CSSCalcValue?
    public var bottomCalc: CSSCalcValue?
    public var leftCalc: CSSCalcValue?

    public init(top: CGFloat? = nil, right: CGFloat? = nil,
                bottom: CGFloat? = nil, left: CGFloat? = nil) {
        self.top = top
        self.right = right
        self.bottom = bottom
        self.left = left
    }

    public var isEmpty: Bool {
        top == nil && right == nil && bottom == nil && left == nil
            && topCalc == nil && rightCalc == nil && bottomCalc == nil && leftCalc == nil
    }

    /// The used px of every percentage-bearing side against `base` (the
    /// containing block's width, CSS 2.2 §8.3/§8.4); `nil` for a side that is
    /// a plain length.
    public func resolved(against base: CGFloat)
        -> (top: CGFloat?, right: CGFloat?, bottom: CGFloat?, left: CGFloat?) {
        func side(_ fraction: CGFloat?, _ calc: CSSCalcValue?) -> CGFloat? {
            if let calc { return calc.evaluate(percentBase: Double(base)).map { CGFloat($0) } ?? 0 }
            return fraction.map { base * $0 }
        }
        return (side(top, topCalc), side(right, rightCalc), side(bottom, bottomCalc), side(left, leftCalc))
    }
}

/// The percentage forms of the four insets: a plain percentage (`top: 50%`, the fraction) and a math function that
/// still holds a percentage after every other unit was resolved (`left: calc(10% + 5px)`, Values 4 §10.1 — 06-7).
/// Boxed, so `ResolvedStyle` carries one reference instead of four `CGFloat?` (it is materialised on the stack of every
/// recursive layout frame); immutable, so the struct stays `Sendable`. A side's calc wins over its fraction; the px
/// field is nil while either is set.
nonisolated public final class CSSInsetExtras: Sendable, Hashable {
    public let topPercent: CGFloat?
    public let rightPercent: CGFloat?
    public let bottomPercent: CGFloat?
    public let leftPercent: CGFloat?
    /// The calc forms; named like the sides so `style.insetCalc?.left` reads well.
    public let top: CSSCalcValue?
    public let right: CSSCalcValue?
    public let bottom: CSSCalcValue?
    public let left: CSSCalcValue?

    init(percents: [CGFloat?], calcs: [CSSCalcValue?]) {
        topPercent = percents[0]; rightPercent = percents[1]
        bottomPercent = percents[2]; leftPercent = percents[3]
        top = calcs[0]; right = calcs[1]; bottom = calcs[2]; left = calcs[3]
    }

    var percents: [CGFloat?] { [topPercent, rightPercent, bottomPercent, leftPercent] }
    var calcs: [CSSCalcValue?] { [top, right, bottom, left] }

    /// A copy with side `index` (0 top, 1 right, 2 bottom, 3 left) changed;
    /// nil when nothing is left.
    static func updating(_ base: CSSInsetExtras?, side index: Int,
                         percent: CGFloat??, calc: CSSCalcValue??) -> CSSInsetExtras? {
        var p = base?.percents ?? [nil, nil, nil, nil]
        var c = base?.calcs ?? [nil, nil, nil, nil]
        if let percent { p[index] = percent }
        if let calc { c[index] = calc }
        if p.allSatisfy({ $0 == nil }) && c.allSatisfy({ $0 == nil }) { return nil }
        return CSSInsetExtras(percents: p, calcs: c)
    }

    public static func == (a: CSSInsetExtras, b: CSSInsetExtras) -> Bool {
        a.percents == b.percents && a.calcs == b.calcs
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(percents); hasher.combine(calcs)
    }
}

/// CSS Sizing 3 §5.1 — the intrinsic sizing keywords of `width` / `min-width` /
/// `max-width` (and their logical twins). They are *not* lengths: the used value
/// comes from measuring the box's content, so the keyword is stored and layout
/// resolves it with `measureMinContentWidth` / `measureMaxContentWidth`.
nonisolated public enum CSSIntrinsicSize: Sendable, Hashable {
    case minContent
    case maxContent
    /// `fit-content` — `min(max(min-content, stretch-fit available), max-content)`.
    case fitContent
}

nonisolated public enum CSSBackgroundSize: Sendable, Hashable {
    case auto
    case cover
    case contain
    case length(width: CGFloat?, height: CGFloat?)
    /// Backgrounds 3 §2.9 with a percentage or math function in it: each component is of the positioning area; nil =
    /// auto.
    case lengthPercent(width: CSSBackgroundSizeComponent?, height: CSSBackgroundSizeComponent?)
}

/// One `<length-percentage>` of `background-size`.
nonisolated public enum CSSBackgroundSizeComponent: Sendable, Hashable {
    case px(CGFloat)
    /// 0…1 of the positioning area.
    case percent(CGFloat)
    case calc(CSSCalcValue)

    public func resolve(_ base: CGFloat) -> CGFloat {
        switch self {
        case .px(let v): return v
        case .percent(let f): return f * base
        case .calc(let c): return Swift.max(0, CGFloat(c.evaluate(percentBase: Double(base)) ?? 0))
        }
    }
}

/// One axis of `<repeat-style>` (Backgrounds 3 §2.4).
nonisolated public enum CSSBackgroundRepeatStyle: Sendable, Hashable {
    case `repeat`, noRepeat, space, round
}

nonisolated public enum CSSBackgroundRepeat: Sendable, Hashable {
    case `repeat`
    case noRepeat
    case repeatX
    case repeatY
    /// The two-value form and `space` / `round`.
    case pair(x: CSSBackgroundRepeatStyle, y: CSSBackgroundRepeatStyle)

    public var horizontal: CSSBackgroundRepeatStyle {
        switch self {
        case .repeat, .repeatX: return .repeat
        case .noRepeat, .repeatY: return .noRepeat
        case .pair(let x, _): return x
        }
    }
    public var vertical: CSSBackgroundRepeatStyle {
        switch self {
        case .repeat, .repeatY: return .repeat
        case .noRepeat, .repeatX: return .noRepeat
        case .pair(_, let y): return y
        }
    }
    /// The canonical case for an axis pair.
    public static func make(_ x: CSSBackgroundRepeatStyle, _ y: CSSBackgroundRepeatStyle) -> CSSBackgroundRepeat {
        switch (x, y) {
        case (.repeat, .repeat): return .repeat
        case (.noRepeat, .noRepeat): return .noRepeat
        case (.repeat, .noRepeat): return .repeatX
        case (.noRepeat, .repeat): return .repeatY
        default: return .pair(x: x, y: y)
        }
    }
}

/// `background-attachment` (Backgrounds 3 §2.6).
nonisolated public enum CSSBackgroundAttachment: Sendable, Hashable {
    case scroll, fixed, local
}

/// CSS Backgrounds §2.4/§2.5 `background-origin` / `background-clip`.
nonisolated public enum CSSBackgroundBox: Sendable, Hashable {
    case borderBox
    case paddingBox
    case contentBox
    /// `background-clip: text` (Backgrounds 4 §2.1; `-webkit-background-clip:
    /// text`): painted only under the element's glyphs.
    case text
}

/// One entry of the `background-image` list. A layer is *either* a URL or a
/// gradient — never both — which is what makes the list orderable.
nonisolated public struct CSSBackgroundImageLayer: Sendable, Hashable {
    public var url: String?
    public var gradient: CSSLinearGradient?

    public init(url: String? = nil, gradient: CSSLinearGradient? = nil) {
        self.url = url
        self.gradient = gradient
    }

    public var isEmpty: Bool { url == nil && gradient == nil }

    public static func == (a: CSSBackgroundImageLayer, b: CSSBackgroundImageLayer) -> Bool {
        a.url == b.url && a.gradient?.signature == b.gradient?.signature
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(url)
        hasher.combine(gradient?.signature)
    }
}

/// One `background-image` layer with every other background longhand already
/// cycled onto it (CSS Backgrounds §2.1: the list length comes from
/// `background-image` and the other properties repeat to match).
nonisolated public struct CSSResolvedBackgroundLayer: Sendable {
    public var url: String?
    public var gradient: CSSLinearGradient?
    public var size: CSSBackgroundSize
    public var repeatMode: CSSBackgroundRepeat
    public var position: CSSBackgroundPosition
    public var origin: CSSBackgroundBox
    public var clip: CSSBackgroundBox
    public var attachment: CSSBackgroundAttachment = .scroll
    /// `background-blend-mode` keyword; nil = `normal`.
    public var blendMode: String? = nil
}

nonisolated public struct CSSBackgroundPosition: Sendable, Hashable {
    public enum Value: Sendable, Hashable {
        case percentage(CGFloat)   // 0–1 normalized (0.5 = center)
        case pixels(CGFloat)       // absolute offset from top-left
        /// `percent * (container - image) + px` — an edge offset measured from the right/bottom (`right 10px` = 100% -
        /// 10px)
        case offset(percent: CGFloat, px: CGFloat)
        /// A math function whose percentage is of (container - image).
        case calc(CSSCalcValue)

        func resolve(container: CGFloat, image: CGFloat) -> CGFloat {
            switch self {
            case .percentage(let p): return (container - image) * p
            case .pixels(let px): return px
            case .offset(let p, let px): return (container - image) * p + px
            case .calc(let c): return CGFloat(c.evaluate(percentBase: Double(container - image)) ?? 0)
            }
        }
    }

    public var x: Value = .percentage(0.5)
    public var y: Value = .percentage(0.5)

    /// The initial value of `background-position` is `0% 0%`, **not** the
    /// `50% 50%` this struct defaults to for `object-position`. An undeclared
    /// `background-image` therefore sits at the top-left of its positioning
    /// area, which is what WebKit paints and what RendererPaintTest band 41
    /// samples at x = 1.
    public static let backgroundInitial = CSSBackgroundPosition(x: .percentage(0), y: .percentage(0))

    public init(x: Value = .percentage(0.5), y: Value = .percentage(0.5)) {
        self.x = x
        self.y = y
    }

    /// Resolve x offset given container and image dimensions.
    public func resolveX(container: CGFloat, image: CGFloat) -> CGFloat {
        x.resolve(container: container, image: image)
    }

    /// Resolve y offset given container and image dimensions.
    public func resolveY(container: CGFloat, image: CGFloat) -> CGFloat {
        y.resolve(container: container, image: image)
    }
}

// `CSSTransform`, `CSSTransformOrigin`: Style/CSSTransform.swift.

nonisolated public enum CSSGridTrack: Sendable, Hashable {
    case fixed(CGFloat)         // e.g. 200px
    case fractional(CGFloat)    // e.g. 1fr
    case auto                   // auto
    /// `min-content` / `max-content` / `fit-content()`. Sized from content
    /// exactly like `auto`, but **not** stretched: CSS Grid §12.8 grows only
    /// tracks whose max sizing function is `auto` (case 226's
    /// `grid-template-columns: max-content 12px` must stay at its 15 px word).
    case contentSized
    case minmax(CGFloat, CSSGridTrackBound) // minmax(100px, 1fr)
}

nonisolated public enum CSSGridTrackBound: Sendable, Hashable {
    case fixed(CGFloat)
    case fractional(CGFloat)
    case auto
}

// ===== BEGIN layout additions (grid enums; owned by Layout) =====
nonisolated public enum CSSJustifyItems: Sendable, Hashable {
    case auto, start, end, center, stretch
}

nonisolated public enum CSSGridAutoFlow: Sendable, Hashable {
    case row, column, rowDense, columnDense
}

nonisolated public enum CSSGridAutoRepeat: Sendable, Hashable {
    case none, autoFill, autoFit
}
// ===== END layout additions =====

nonisolated public struct CSSGridPlacement: Sendable, Hashable {
    public var start: Int?
    public var end: Int?
    public var span: Int?
}

// MARK: - Length-or-percentage, basic shapes, masks

/// A CSS `<length-percentage>` kept unresolved until the box size is known.
nonisolated public struct CSSLengthPercent: Sendable, Hashable {
    public var value: CGFloat
    public var isPercent: Bool

    public init(value: CGFloat, isPercent: Bool) {
        self.value = value
        self.isPercent = isPercent
    }

    public static let zero = CSSLengthPercent(value: 0, isPercent: false)
    public static func percent(_ p: CGFloat) -> CSSLengthPercent { CSSLengthPercent(value: p, isPercent: true) }
    public static func px(_ v: CGFloat) -> CSSLengthPercent { CSSLengthPercent(value: v, isPercent: false) }

    /// Resolves against `base` (the relevant box dimension).
    public func resolve(_ base: CGFloat) -> CGFloat {
        isPercent ? value / 100 * base : value
    }
}

/// `clip-path` basic shapes (CSS Shapes §3). `clip: rect(<top>, <right>, <bottom>, <left>)`. Offsets are from the
/// border box's top-left corner; nil = `auto` (the corresponding border edge).
nonisolated public struct CSSClipRect: Sendable, Hashable {
    public var top: CGFloat?
    public var right: CGFloat?
    public var bottom: CGFloat?
    public var left: CGFloat?

    /// The clipping rectangle for a border box of `size`, in its local
    /// coordinates. It may be empty (clips everything).
    public func rect(in size: CGSize) -> CGRect {
        let x0 = left ?? 0, y0 = top ?? 0
        let x1 = right ?? size.width, y1 = bottom ?? size.height
        return CGRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }
}

/// CSS Containment 2 §2 `contain` values. `content` = layout paint style, `strict` = size layout paint style.
nonisolated public struct CSSContain: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let size = CSSContain(rawValue: 1)
    public static let inlineSize = CSSContain(rawValue: 2)
    public static let layout = CSSContain(rawValue: 4)
    public static let style = CSSContain(rawValue: 8)
    public static let paint = CSSContain(rawValue: 16)
}

nonisolated public enum CSSBasicShape: Sendable, Hashable {
    /// `inset(top right bottom left [round r])`
    case inset(top: CSSLengthPercent, right: CSSLengthPercent, bottom: CSSLengthPercent, left: CSSLengthPercent, radius: CGFloat)
    /// `circle(r at cx cy)` — r nil means `closest-side`.
    case circle(radius: CSSLengthPercent?, cx: CSSLengthPercent, cy: CSSLengthPercent)
    /// `ellipse(rx ry at cx cy)`
    case ellipse(rx: CSSLengthPercent?, ry: CSSLengthPercent?, cx: CSSLengthPercent, cy: CSSLengthPercent)
    /// `polygon(x1 y1, x2 y2, ...)`
    case polygon(points: [CSSPolygonPoint])
}

nonisolated public struct CSSPolygonPoint: Sendable, Hashable {
    public var x: CSSLengthPercent
    public var y: CSSLengthPercent
    public init(x: CSSLengthPercent, y: CSSLengthPercent) {
        self.x = x
        self.y = y
    }
}

/// `mask-image` / `-webkit-mask-image` source.
nonisolated public enum CSSMaskSource: Sendable {
    case url(String)
    case gradient(CSSLinearGradient)
}

// MARK: - Transition

nonisolated public struct CSSTransition: Sendable, Equatable {   // Equatable: `ResolvedStyleFields.sameContent`
    public var property: String = "all"
    public var duration: Double = 0          // seconds
    public var timingFunction: CSSTimingFunction = .ease
    public var delay: Double = 0             // seconds

    public init(property: String = "all", duration: Double = 0, timingFunction: CSSTimingFunction = .ease, delay: Double = 0) {
        self.property = property
        self.duration = duration
        self.timingFunction = timingFunction
        self.delay = delay
    }

    /// True when this transition entry applies to `property` (handles `all` and
    /// vendor prefixes; `background` covers `background-color`).
    public func covers(_ property: String) -> Bool {
        let p = self.property.hasPrefix("-webkit-") ? String(self.property.dropFirst(8)) : self.property
        if p == "all" || p == property { return true }
        if p == "background" && property == "background-color" { return true }
        return false
    }
}

nonisolated public enum CSSTimingFunction: Sendable, Hashable {
    case ease
    case linear
    case easeIn
    case easeOut
    case easeInOut
    case cubicBezier(Double, Double, Double, Double)
    /// Easing 1 §3.2 `steps(<n>, <step-position>)` (`step-start` / `step-end` are `steps(1, jump-start)` / `steps(1,
    /// jump-end)`).
    case steps(Int, CSSStepPosition)
}

/// Easing 1 §3.2 `<step-position>`; `start`/`end` are the legacy spellings of
/// `jump-start`/`jump-end`.
nonisolated public enum CSSStepPosition: Sendable, Hashable {
    case jumpStart, jumpEnd, jumpNone, jumpBoth
}

// MARK: - Animation

nonisolated public struct CSSAnimation: Sendable, Equatable {   // Equatable: `ResolvedStyleFields.sameContent`
    public var name: String = "none"
    public var duration: Double = 0          // seconds
    public var timingFunction: CSSTimingFunction = .ease
    public var delay: Double = 0             // seconds
    public var iterationCount: CSSAnimationIterationCount = .finite(1)
    public var direction: CSSAnimationDirection = .normal
    public var fillMode: CSSAnimationFillMode = .none
    /// `animation-play-state: paused` for this entry of the list (Animations 1 §3.8).
    public var paused: Bool = false
}

nonisolated public enum CSSAnimationIterationCount: Sendable, Hashable {
    case finite(Double)
    case infinite
}

nonisolated public enum CSSAnimationDirection: Sendable, Hashable {
    case normal, reverse, alternate, alternateReverse
}

nonisolated public enum CSSAnimationFillMode: Sendable, Hashable {
    case none, forwards, backwards, both
}

// MARK: - Box Sizing

nonisolated public enum CSSBoxSizing: Sendable, Hashable {
    case contentBox
    case borderBox
}

// MARK: - Vertical Align

nonisolated public enum CSSVerticalAlign: Sendable, Hashable {
    case baseline, top, middle, bottom, textTop, textBottom, sub, `super`
}

// MARK: - Border image (Backgrounds 3 §6)

nonisolated public struct CSSBorderImage: Sendable {
    public enum Source: Sendable {
        case url(String)
        case gradient(CSSLinearGradient)
    }
    /// `<number>` (a multiple of the border width / image px) or a length /
    /// percentage, or `auto` (width only).
    public enum Value: Sendable, Equatable {
        case number(CGFloat)
        case length(CGFloat)
        case percent(CGFloat)
        case auto
    }
    /// `border-image-source` (initial `none`).
    public var source: Source?
    /// `border-image-slice`: top, right, bottom, left — numbers are image
    /// pixels, percentages of the image size (initial 100%).
    public var slice: [Value] = Array(repeating: .percent(100), count: 4)
    public var fill = false
    /// `border-image-width`: top, right, bottom, left (initial 1 = the border
    /// width).
    public var width: [Value] = Array(repeating: .number(1), count: 4)
    /// `border-image-outset`: top, right, bottom, left (initial 0).
    public var outset: [Value] = Array(repeating: .number(0), count: 4)
    /// `border-image-repeat`: horizontal, vertical (initial `stretch`).
    public var repeatX = "stretch"
    public var repeatY = "stretch"

    public init() {}
}

// MARK: - Outline

nonisolated public struct CSSOutline: Sendable, Equatable {   // Equatable: `ResolvedStyleFields.sameContent`
    public var width: CGFloat = 0
    public var color: Color?
    public var style: String = "none"
    public var offset: CGFloat = 0
}

// MARK: - Cursor

nonisolated public enum CSSCursor: String, Sendable {
    case auto, `default`, pointer, text, move, wait, progress
    case notAllowed = "not-allowed"
    case crosshair, grab, grabbing, help
    case colResize = "col-resize"
    case rowResize = "row-resize"
    case nResize = "n-resize"
    case sResize = "s-resize"
    case eResize = "e-resize"
    case wResize = "w-resize"
    case none
    case zoomIn = "zoom-in"
    case zoomOut = "zoom-out"
}

// MARK: - Overflow Scrolling

nonisolated public enum CSSOverflowScrolling: Sendable, Hashable {
    case auto
    case touch
}

// MARK: - Scroll Snap

nonisolated public enum CSSScrollSnapType: Sendable, Hashable {
    case none
    case x(strictness: CSSScrollSnapStrictness)
    case y(strictness: CSSScrollSnapStrictness)
    case block(strictness: CSSScrollSnapStrictness)
    case inline(strictness: CSSScrollSnapStrictness)
    case both(strictness: CSSScrollSnapStrictness)
}

nonisolated public enum CSSScrollSnapStrictness: Sendable, Hashable {
    case mandatory
    case proximity
}

/// `touch-action` (Pointer Events 3 §9.1): which native gestures a touch starting on the element may start.
nonisolated public struct CSSTouchAction: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let panX = CSSTouchAction(rawValue: 1)
    public static let panY = CSSTouchAction(rawValue: 2)
    public static let pinchZoom = CSSTouchAction(rawValue: 4)
    public static let doubleTapZoom = CSSTouchAction(rawValue: 8)
    public static let auto: CSSTouchAction = [.panX, .panY, .pinchZoom, .doubleTapZoom]
    public static let none: CSSTouchAction = []
    public static let manipulation: CSSTouchAction = [.panX, .panY, .pinchZoom]
}

nonisolated public enum CSSScrollSnapAlign: Sendable, Hashable {
    case none
    case start
    case end
    case center
}

/// `scroll-margin` / `scroll-padding` (Scroll Snap 1 §5, §6.1): per side in CSS px. A
/// `scroll-padding` side may be a percentage of the scrollport (`percent` bits 1 top, 2 right,
/// 4 bottom, 8 left: the side's value is then the fraction); `auto` is 0 (WebKit's UA value).
nonisolated public struct CSSScrollSpacing: Sendable, Hashable {
    public var top: CGFloat = 0
    public var right: CGFloat = 0
    public var bottom: CGFloat = 0
    public var left: CGFloat = 0
    public var percent: UInt8 = 0
    public init() {}
    public static let zero = CSSScrollSpacing()

    /// Sets side 0 top, 1 right, 2 bottom, 3 left to `v` (value, is a percentage fraction).
    public mutating func set(_ side: Int, _ v: (CGFloat, Bool)) {
        let bit: UInt8 = 1 << UInt8(side)
        if v.1 { percent |= bit } else { percent &= ~bit }
        switch side {
        case 0: top = v.0
        case 1: right = v.0
        case 2: bottom = v.0
        default: left = v.0
        }
    }

    /// Used values against a scrollport of `port` (percentages: top/bottom of its height, left/right of its width).
    public func used(port: CGSize) -> (top: CGFloat, right: CGFloat, bottom: CGFloat, left: CGFloat) {
        (percent & 1 != 0 ? top * port.height : top,
         percent & 2 != 0 ? right * port.width : right,
         percent & 4 != 0 ? bottom * port.height : bottom,
         percent & 8 != 0 ? left * port.width : left)
    }
}

// MARK: - Resolved Style

/// The fully resolved style for a single DOM element.
nonisolated public struct ResolvedStyle: Sendable {
    // Display & layout
    public var display: CSSDisplay { @inline(__always) get { _s.p.pointee.display } @inline(__always) set { _w().pointee.display = newValue } @inline(__always) _modify { yield &_w().pointee.display } }

    /// The string `getComputedStyle().display` must report, when it differs from
    /// the *layout* value in `display`. Two independent reasons:
    ///
    ///  * **Blockification** (CSS Display §2.7). A float, an absolutely-positioned
    ///    box, a flex/grid item and the root element all report the blockified
    ///    outer display — `a.tile-link` on a product site is `position: absolute`, so
    ///    WebKit reports `block` for all nine hero tiles where we reported the
    ///    specified `inline`. Written back by `StyleResolver.applyBlockification`.
    ///  * **Keywords we normalise away.** `-webkit-box` collapses to `.flex` in
    ///    `parseDisplay`, but WebKit's computed value is still `-webkit-box`
    ///    (a product site's `p.media-gallery-longnote`); and `<img>`/`<video>`/`<canvas>`
    ///    have **no** UA `display` rule, so their computed value is `inline`
    ///    even though we lay them out as `inline-block`/`block`.
    ///
    /// `nil` means "whatever `display` says".
    public var computedDisplay: String? { @inline(__always) get { _s.p.pointee.computedDisplay } @inline(__always) set { _w().pointee.computedDisplay = newValue } @inline(__always) _modify { yield &_w().pointee.computedDisplay } }

    /// Nesting-depth render cap (WebKit parity, `StyleResolver.applyRenderTreeDepthCap`): an element deeper than
    /// `StyleResolver.maximumRenderTreeDepth` gets no box — `display` is `.none` for layout, paint, stacking and hit
    /// testing — but `getComputedStyle` still reports its real display (WebKit resolves the style of an element without
    /// a renderer on demand: `block` for a `div`). nil = not capped.
    public var depthCappedDisplay: String? { @inline(__always) get { _s.p.pointee.depthCappedDisplay } @inline(__always) set { _w().pointee.depthCappedDisplay = newValue } @inline(__always) _modify { yield &_w().pointee.depthCappedDisplay } }

    /// `display` as `getComputedStyle` reports it.
    public var computedDisplayCSS: String { depthCappedDisplay ?? computedDisplay ?? Self.displayToCSS(display) }

    // Flex layout
    public var flexDirection: CSSFlexDirection { @inline(__always) get { _s.p.pointee.flexDirection } @inline(__always) set { _w().pointee.flexDirection = newValue } @inline(__always) _modify { yield &_w().pointee.flexDirection } }
    public var flexWrap: CSSFlexWrap { @inline(__always) get { _s.p.pointee.flexWrap } @inline(__always) set { _w().pointee.flexWrap = newValue } @inline(__always) _modify { yield &_w().pointee.flexWrap } }
    public var justifyContent: CSSJustifyContent { @inline(__always) get { _s.p.pointee.justifyContent } @inline(__always) set { _w().pointee.justifyContent = newValue } @inline(__always) _modify { yield &_w().pointee.justifyContent } }
    public var alignItems: CSSAlignItems { @inline(__always) get { _s.p.pointee.alignItems } @inline(__always) set { _w().pointee.alignItems = newValue } @inline(__always) _modify { yield &_w().pointee.alignItems } }
    public var flexGrow: CGFloat { @inline(__always) get { _s.p.pointee.flexGrow } @inline(__always) set { _w().pointee.flexGrow = newValue } @inline(__always) _modify { yield &_w().pointee.flexGrow } }
    public var flexShrink: CGFloat { @inline(__always) get { _s.p.pointee.flexShrink } @inline(__always) set { _w().pointee.flexShrink = newValue } @inline(__always) _modify { yield &_w().pointee.flexShrink } }
    public var flexBasis: CSSFlexBasis { @inline(__always) get { _s.p.pointee.flexBasis } @inline(__always) set { _w().pointee.flexBasis = newValue } @inline(__always) _modify { yield &_w().pointee.flexBasis } }
    public var alignSelf: CSSAlignSelf { @inline(__always) get { _s.p.pointee.alignSelf } @inline(__always) set { _w().pointee.alignSelf = newValue } @inline(__always) _modify { yield &_w().pointee.alignSelf } }
    public var alignContent: CSSAlignContent { @inline(__always) get { _s.p.pointee.alignContent } @inline(__always) set { _w().pointee.alignContent = newValue } @inline(__always) _modify { yield &_w().pointee.alignContent } }
    public var order: Int { @inline(__always) get { _s.p.pointee.order } @inline(__always) set { _w().pointee.order = newValue } @inline(__always) _modify { yield &_w().pointee.order } }
    public var gap: CGFloat { @inline(__always) get { _s.p.pointee.gap } @inline(__always) set { _w().pointee.gap = newValue } @inline(__always) _modify { yield &_w().pointee.gap } }
    public var rowGap: CGFloat? { @inline(__always) get { _s.p.pointee.rowGap } @inline(__always) set { _w().pointee.rowGap = newValue } @inline(__always) _modify { yield &_w().pointee.rowGap } }
    public var columnGap: CGFloat? { @inline(__always) get { _s.p.pointee.columnGap } @inline(__always) set { _w().pointee.columnGap = newValue } @inline(__always) _modify { yield &_w().pointee.columnGap } }
    /// Percentage `row-gap` / `column-gap` as a fraction. Resolved at layout against the container's content box in
    /// that axis (Align 3 §8.3; an indefinite base gives 0), so the px field holds 0 meanwhile — which is also what
    /// intrinsic measurement wants.
    public var rowGapPercent: CGFloat? { @inline(__always) get { _s.p.pointee.rowGapPercent } @inline(__always) set { _w().pointee.rowGapPercent = newValue } @inline(__always) _modify { yield &_w().pointee.rowGapPercent } }
    public var columnGapPercent: CGFloat? { @inline(__always) get { _s.p.pointee.columnGapPercent } @inline(__always) set { _w().pointee.columnGapPercent = newValue } @inline(__always) _modify { yield &_w().pointee.columnGapPercent } }

    // Box model
    public var width: CGFloat? { @inline(__always) get { _s.p.pointee.width } @inline(__always) set { _w().pointee.width = newValue } @inline(__always) _modify { yield &_w().pointee.width } }
    public var height: CGFloat? { @inline(__always) get { _s.p.pointee.height } @inline(__always) set { _w().pointee.height = newValue } @inline(__always) _modify { yield &_w().pointee.height } }
    public var minWidth: CGFloat? { @inline(__always) get { _s.p.pointee.minWidth } @inline(__always) set { _w().pointee.minWidth = newValue } @inline(__always) _modify { yield &_w().pointee.minWidth } }
    public var maxWidth: CGFloat? { @inline(__always) get { _s.p.pointee.maxWidth } @inline(__always) set { _w().pointee.maxWidth = newValue } @inline(__always) _modify { yield &_w().pointee.maxWidth } }
    public var minHeight: CGFloat? { @inline(__always) get { _s.p.pointee.minHeight } @inline(__always) set { _w().pointee.minHeight = newValue } @inline(__always) _modify { yield &_w().pointee.minHeight } }
    public var maxHeight: CGFloat? { @inline(__always) get { _s.p.pointee.maxHeight } @inline(__always) set { _w().pointee.maxHeight = newValue } @inline(__always) _modify { yield &_w().pointee.maxHeight } }
    /// Percentage values (0…1) for dimensions that were specified with `%`.
    /// When non-nil the renderer should use relative sizing instead of the absolute `width`/`height`.
    public var widthPercent: CGFloat? { @inline(__always) get { _s.p.pointee.widthPercent } @inline(__always) set { _w().pointee.widthPercent = newValue } @inline(__always) _modify { yield &_w().pointee.widthPercent } }
    public var heightPercent: CGFloat? { @inline(__always) get { _s.p.pointee.heightPercent } @inline(__always) set { _w().pointee.heightPercent = newValue } @inline(__always) _modify { yield &_w().pointee.heightPercent } }
    public var minWidthPercent: CGFloat? { @inline(__always) get { _s.p.pointee.minWidthPercent } @inline(__always) set { _w().pointee.minWidthPercent = newValue } @inline(__always) _modify { yield &_w().pointee.minWidthPercent } }
    public var maxWidthPercent: CGFloat? { @inline(__always) get { _s.p.pointee.maxWidthPercent } @inline(__always) set { _w().pointee.maxWidthPercent = newValue } @inline(__always) _modify { yield &_w().pointee.maxWidthPercent } }
    public var minHeightPercent: CGFloat? { @inline(__always) get { _s.p.pointee.minHeightPercent } @inline(__always) set { _w().pointee.minHeightPercent = newValue } @inline(__always) _modify { yield &_w().pointee.minHeightPercent } }
    public var maxHeightPercent: CGFloat? { @inline(__always) get { _s.p.pointee.maxHeightPercent } @inline(__always) set { _w().pointee.maxHeightPercent = newValue } @inline(__always) _modify { yield &_w().pointee.maxHeightPercent } }
    /// Raw calc() expressions containing `%` that must be resolved at layout time.
    /// CSS Sizing 3 §5.1 intrinsic sizing keywords. Non-nil overrides the
    /// matching length/percentage: `width: max-content` has no specified length
    /// at all, so layout measures the content instead.
    public var widthSizing: CSSIntrinsicSize? { @inline(__always) get { _s.p.pointee.widthSizing } @inline(__always) set { _w().pointee.widthSizing = newValue } @inline(__always) _modify { yield &_w().pointee.widthSizing } }
    public var minWidthSizing: CSSIntrinsicSize? { @inline(__always) get { _s.p.pointee.minWidthSizing } @inline(__always) set { _w().pointee.minWidthSizing = newValue } @inline(__always) _modify { yield &_w().pointee.minWidthSizing } }
    public var maxWidthSizing: CSSIntrinsicSize? { @inline(__always) get { _s.p.pointee.maxWidthSizing } @inline(__always) set { _w().pointee.maxWidthSizing = newValue } @inline(__always) _modify { yield &_w().pointee.maxWidthSizing } }
    public var heightSizing: CSSIntrinsicSize? { @inline(__always) get { _s.p.pointee.heightSizing } @inline(__always) set { _w().pointee.heightSizing = newValue } @inline(__always) _modify { yield &_w().pointee.heightSizing } }
    public var widthCalcExpr: String? { @inline(__always) get { _s.p.pointee.widthCalcExpr } @inline(__always) set { _w().pointee.widthCalcExpr = newValue } @inline(__always) _modify { yield &_w().pointee.widthCalcExpr } }
    public var heightCalcExpr: String? { @inline(__always) get { _s.p.pointee.heightCalcExpr } @inline(__always) set { _w().pointee.heightCalcExpr = newValue } @inline(__always) _modify { yield &_w().pointee.heightCalcExpr } }
    public var minWidthCalcExpr: String? { @inline(__always) get { _s.p.pointee.minWidthCalcExpr } @inline(__always) set { _w().pointee.minWidthCalcExpr = newValue } @inline(__always) _modify { yield &_w().pointee.minWidthCalcExpr } }
    public var maxWidthCalcExpr: String? { @inline(__always) get { _s.p.pointee.maxWidthCalcExpr } @inline(__always) set { _w().pointee.maxWidthCalcExpr = newValue } @inline(__always) _modify { yield &_w().pointee.maxWidthCalcExpr } }
    public var minHeightCalcExpr: String? { @inline(__always) get { _s.p.pointee.minHeightCalcExpr } @inline(__always) set { _w().pointee.minHeightCalcExpr = newValue } @inline(__always) _modify { yield &_w().pointee.minHeightCalcExpr } }
    public var maxHeightCalcExpr: String? { @inline(__always) get { _s.p.pointee.maxHeightCalcExpr } @inline(__always) set { _w().pointee.maxHeightCalcExpr = newValue } @inline(__always) _modify { yield &_w().pointee.maxHeightCalcExpr } }
    public var aspectRatio: CGFloat? { @inline(__always) get { _s.p.pointee.aspectRatio } @inline(__always) set { _w().pointee.aspectRatio = newValue } @inline(__always) _modify { yield &_w().pointee.aspectRatio } }
    /// `aspect-ratio: auto <ratio>` (Sizing 4 §5.1): a replaced element with a natural ratio uses that instead.
    public var aspectRatioAuto: Bool { @inline(__always) get { _s.p.pointee.aspectRatioAuto } @inline(__always) set { _w().pointee.aspectRatioAuto = newValue } @inline(__always) _modify { yield &_w().pointee.aspectRatioAuto } }
    /// `image-rendering` (inherited; nil = not set, i.e. the parent's / `auto`).
    public var imageRenderingValue: CSSImageRendering? { @inline(__always) get { _s.p.pointee.imageRenderingValue } @inline(__always) set { _w().pointee.imageRenderingValue = newValue } @inline(__always) _modify { yield &_w().pointee.imageRenderingValue } }
    public var imageRendering: CSSImageRendering { imageRenderingValue ?? .auto }
    public var padding: CSSEdgeInsets { @inline(__always) get { _s.p.pointee.padding } @inline(__always) set { _w().pointee.padding = newValue } @inline(__always) _modify { yield &_w().pointee.padding } }
    public var margin: CSSEdgeInsets { @inline(__always) get { _s.p.pointee.margin } @inline(__always) set { _w().pointee.margin = newValue } @inline(__always) _modify { yield &_w().pointee.margin } }
    /// the UA default block margins that the quirk drops at **layout** (bit 1 top, bit 2 bottom). The computed value
    /// keeps the UA margin, as WebKit's `__qem` margins do; an author margin on that side clears the bit.
    public var uaQuirkyMargins: UInt8 { @inline(__always) get { _s.p.pointee.uaQuirkyMargins } @inline(__always) set { _w().pointee.uaQuirkyMargins = newValue } @inline(__always) _modify { yield &_w().pointee.uaQuirkyMargins } }
    /// Percentage `padding` / `margin` sides (CSS 2.2 §8.4). While a side is
    /// non-nil the matching `padding`/`margin` px field holds the *used* value
    /// layout last resolved for it (0 until it has), so every reader that only
    /// knows about lengths keeps working.
    public var paddingPercent: CSSEdgePercents { @inline(__always) get { _s.p.pointee.paddingPercent } @inline(__always) set { _w().pointee.paddingPercent = newValue } @inline(__always) _modify { yield &_w().pointee.paddingPercent } }
    public var marginPercent: CSSEdgePercents { @inline(__always) get { _s.p.pointee.marginPercent } @inline(__always) set { _w().pointee.marginPercent = newValue } @inline(__always) _modify { yield &_w().pointee.marginPercent } }
    /// Per-side `auto` margins (CSS 2.2 §10.3.3 / §10.3.7 / §10.6.4: one auto margin absorbs all the free space, two
    /// share it). While a side is auto its `margin` px field is
    public var marginAutoLeft: Bool { @inline(__always) get { _s.p.pointee.marginAutoLeft } @inline(__always) set { _w().pointee.marginAutoLeft = newValue } @inline(__always) _modify { yield &_w().pointee.marginAutoLeft } }
    public var marginAutoRight: Bool { @inline(__always) get { _s.p.pointee.marginAutoRight } @inline(__always) set { _w().pointee.marginAutoRight = newValue } @inline(__always) _modify { yield &_w().pointee.marginAutoRight } }
    public var marginAutoTop: Bool { @inline(__always) get { _s.p.pointee.marginAutoTop } @inline(__always) set { _w().pointee.marginAutoTop = newValue } @inline(__always) _modify { yield &_w().pointee.marginAutoTop } }
    public var marginAutoBottom: Bool { @inline(__always) get { _s.p.pointee.marginAutoBottom } @inline(__always) set { _w().pointee.marginAutoBottom = newValue } @inline(__always) _modify { yield &_w().pointee.marginAutoBottom } }
    /// True when both `margin-left` and `margin-right` are `auto` (CSS centering pattern).
    /// Setting it sets (or clears) both sides.
    public var marginAutoX: Bool {
        get { marginAutoLeft && marginAutoRight }
        set { marginAutoLeft = newValue; marginAutoRight = newValue }
    }
    /// True when both `margin-top` and `margin-bottom` are `auto` (vertical centering in flex).
    public var marginAutoY: Bool {
        get { marginAutoTop && marginAutoBottom }
        set { marginAutoTop = newValue; marginAutoBottom = newValue }
    }

    // Border
    /// `currentColor` borders track `color` (see `CSSBorder.resolveCurrentColor`):
    /// a border assigned after `color` is known is resolved on the spot.
    public var border: CSSBorder {
        @inline(__always) get { _s.p.pointee.border }
        set {
            let p = _w()
            p.pointee.border = newValue
            // (was `didSet { if let color { border.resolveCurrentColor(color) } }`)
            if let color = p.pointee.color { p.pointee.border.resolveCurrentColor(color) }
        }
    }
    public var borderRadius: CSSBorderRadius { @inline(__always) get { _s.p.pointee.borderRadius } @inline(__always) set { _w().pointee.borderRadius = newValue } @inline(__always) _modify { yield &_w().pointee.borderRadius } }

    // Colors
    /// Color 4 §6.3: the properties whose value is `currentColor` use the
    /// element's own computed `color`, which may only become known after they
    /// were parsed (a later `color` declaration, or the inheritance pass), so
    /// setting `color` re-resolves them.
    public var color: Color? {
        @inline(__always) get { _s.p.pointee.color }
        set {
            let p = _w()
            p.pointee.color = newValue
            // (was a `didSet`): re-resolve on *every* change, including back to `nil`: after
            // `color: red; color: inherit` (under an ancestor chain that never sets `color`) or an
            // IACVT `color: var(--undef)`, `color` is nil — the initial value, black, which is what
            // every reader falls back to — and a `currentColor` border/background must follow it
            // rather than keep the red it resolved against a moment ago. The inheritance pass
            // assigns the parent's colour afterwards, which lands here again.
            let current = newValue ?? .black
            p.pointee.border.resolveCurrentColor(current)
            // (the `border` observer the old `didSet` triggered)
            if let c = newValue { p.pointee.border.resolveCurrentColor(c) }
            if p.pointee.backgroundColorIsCurrentColor { p.pointee.storedBackgroundColor = current }
        }
    }
    public var backgroundColor: Color? {
        get { storedBackgroundColor }
        set { storedBackgroundColor = newValue; backgroundColorIsCurrentColor = false }
    }
    private var storedBackgroundColor: Color? { @inline(__always) get { _s.p.pointee.storedBackgroundColor } @inline(__always) set { _w().pointee.storedBackgroundColor = newValue } @inline(__always) _modify { yield &_w().pointee.storedBackgroundColor } }
    /// `background-color: currentColor` (also through the `background`
    /// shorthand). Set with `setBackgroundCurrentColor()`.
    public private(set) var backgroundColorIsCurrentColor: Bool { @inline(__always) get { _s.p.pointee.backgroundColorIsCurrentColor } @inline(__always) set { _w().pointee.backgroundColorIsCurrentColor = newValue } @inline(__always) _modify { yield &_w().pointee.backgroundColorIsCurrentColor } }

    /// `background-color: currentColor`, provisionally the current `color`.
    public mutating func setBackgroundCurrentColor() {
        storedBackgroundColor = color ?? .black
        backgroundColorIsCurrentColor = true
    }
    /// CSS Color Adjust §2.1 `color-scheme`. `nil` = `normal` (the element only
    /// supports the light scheme). Used by the canvas-background rule and by the
    /// UA default colours; it is NOT inherited as a value (each element declares
    /// its own), but the *used* scheme is inherited, which `StyleResolver` models
    /// by propagating `usedColorScheme`.
    public var colorSchemeSupportsLight: Bool { @inline(__always) get { _s.p.pointee.colorSchemeSupportsLight } @inline(__always) set { _w().pointee.colorSchemeSupportsLight = newValue } @inline(__always) _modify { yield &_w().pointee.colorSchemeSupportsLight } }
    public var colorSchemeSupportsDark: Bool { @inline(__always) get { _s.p.pointee.colorSchemeSupportsDark } @inline(__always) set { _w().pointee.colorSchemeSupportsDark = newValue } @inline(__always) _modify { yield &_w().pointee.colorSchemeSupportsDark } }
    /// CSS Backgrounds §3.10: `background-image` is a **list**, painted front to
    /// back — index 0 is the first-listed layer and is closest to the user.
    /// Everything else here is its own list; `resolvedBackgroundLayers` cycles
    /// them onto the image layers per §2.1.
    ///
    /// This replaced a model that held exactly one URL *plus* one gradient, so a
    /// third layer was dropped at parse and the two that survived could only be
    /// stacked by a `backgroundImageAboveGradient` flag.
    public var backgroundImageLayers: [CSSBackgroundImageLayer] { @inline(__always) get { _s.p.pointee.backgroundImageLayers } @inline(__always) set { _w().pointee.backgroundImageLayers = newValue } @inline(__always) _modify { yield &_w().pointee.backgroundImageLayers } }
    public var backgroundSizes: [CSSBackgroundSize] { @inline(__always) get { _s.p.pointee.backgroundSizes } @inline(__always) set { _w().pointee.backgroundSizes = newValue } @inline(__always) _modify { yield &_w().pointee.backgroundSizes } }
    public var backgroundRepeats: [CSSBackgroundRepeat] { @inline(__always) get { _s.p.pointee.backgroundRepeats } @inline(__always) set { _w().pointee.backgroundRepeats = newValue } @inline(__always) _modify { yield &_w().pointee.backgroundRepeats } }
    public var backgroundPositions: [CSSBackgroundPosition] { @inline(__always) get { _s.p.pointee.backgroundPositions } @inline(__always) set { _w().pointee.backgroundPositions = newValue } @inline(__always) _modify { yield &_w().pointee.backgroundPositions } }
    public var backgroundOrigins: [CSSBackgroundBox] { @inline(__always) get { _s.p.pointee.backgroundOrigins } @inline(__always) set { _w().pointee.backgroundOrigins = newValue } @inline(__always) _modify { yield &_w().pointee.backgroundOrigins } }
    public var backgroundClips: [CSSBackgroundBox] { @inline(__always) get { _s.p.pointee.backgroundClips } @inline(__always) set { _w().pointee.backgroundClips = newValue } @inline(__always) _modify { yield &_w().pointee.backgroundClips } }
    /// `background-attachment` / `background-blend-mode` lists; cycled onto the image layers like the others.
    public var backgroundAttachments: [CSSBackgroundAttachment] { @inline(__always) get { _s.p.pointee.backgroundAttachments } @inline(__always) set { _w().pointee.backgroundAttachments = newValue } @inline(__always) _modify { yield &_w().pointee.backgroundAttachments } }
    public var backgroundBlendModes: [String] { @inline(__always) get { _s.p.pointee.backgroundBlendModes } @inline(__always) set { _w().pointee.backgroundBlendModes = newValue } @inline(__always) _modify { yield &_w().pointee.backgroundBlendModes } }

    /// Backgrounds 3 §2.10: the background colour is clipped like the bottom
    /// (last-listed) image layer — with no image, like `background-clip`'s first
    /// entry.
    public var backgroundColorClip: CSSBackgroundBox {
        guard !backgroundClips.isEmpty else { return .borderBox }
        let i = Swift.max(0, backgroundImageLayers.count - 1)
        return backgroundClips[i % backgroundClips.count]
    }

    /// The first gradient layer, for the callers that only ask "is there one?".
    public var backgroundLinearGradient: CSSLinearGradient? {
        get { backgroundImageLayers.compactMap(\.gradient).first }
        set {
            if let newValue {
                if let i = backgroundImageLayers.firstIndex(where: { $0.gradient != nil }) {
                    backgroundImageLayers[i].gradient = newValue
                } else {
                    backgroundImageLayers.append(CSSBackgroundImageLayer(gradient: newValue))
                }
            } else {
                backgroundImageLayers.removeAll { $0.gradient != nil }
            }
        }
    }
    /// The first URL layer, likewise.
    public var backgroundImageURL: String? {
        get { backgroundImageLayers.compactMap(\.url).first }
        set {
            if let newValue {
                if let i = backgroundImageLayers.firstIndex(where: { $0.url != nil }) {
                    backgroundImageLayers[i].url = newValue
                } else {
                    backgroundImageLayers.append(CSSBackgroundImageLayer(url: newValue))
                }
            } else {
                backgroundImageLayers.removeAll { $0.url != nil }
            }
        }
    }
    public var backgroundSize: CSSBackgroundSize {
        get { backgroundSizes.first ?? .auto }
        set { backgroundSizes = [newValue] }
    }
    public var backgroundRepeat: CSSBackgroundRepeat {
        get { backgroundRepeats.first ?? .repeat }
        set { backgroundRepeats = [newValue] }
    }
    public var backgroundPosition: CSSBackgroundPosition {
        get { backgroundPositions.first ?? .backgroundInitial }
        set { backgroundPositions = [newValue] }
    }

    /// The layer list the painter walks: one entry per `background-image` layer,
    /// each carrying the position/size/repeat/origin/clip that cycles onto it.
    public var resolvedBackgroundLayers: [CSSResolvedBackgroundLayer] {
        guard !backgroundImageLayers.isEmpty else { return [] }
        func cycle<T>(_ list: [T], _ i: Int, _ fallback: T) -> T {
            list.isEmpty ? fallback : list[i % list.count]
        }
        return backgroundImageLayers.enumerated().map { i, image in
            CSSResolvedBackgroundLayer(
                url: image.url,
                gradient: image.gradient,
                size: cycle(backgroundSizes, i, .auto),
                repeatMode: cycle(backgroundRepeats, i, .repeat),
                position: cycle(backgroundPositions, i, .backgroundInitial),
                origin: cycle(backgroundOrigins, i, .paddingBox),
                clip: cycle(backgroundClips, i, .borderBox),
                attachment: cycle(backgroundAttachments, i, .scroll),
                blendMode: backgroundBlendModes.isEmpty ? nil
                    : { let m = backgroundBlendModes[i % backgroundBlendModes.count]; return m == "normal" ? nil : m }()
            )
        }
    }

    /// Resets every `background-*` longhand the `background` shorthand owns.
    public mutating func resetBackgroundLayers() {
        backgroundImageLayers = []
        backgroundSizes = []
        backgroundRepeats = []
        backgroundPositions = []
        backgroundOrigins = []
        backgroundClips = []
        backgroundAttachments = []
    }

    // Typography
    public var fontSize: CGFloat? { @inline(__always) get { _s.p.pointee.fontSize } @inline(__always) set { _w().pointee.fontSize = newValue } @inline(__always) _modify { yield &_w().pointee.fontSize } }
    public var fontWeight: Font.Weight? { @inline(__always) get { _s.p.pointee.fontWeight } @inline(__always) set { _w().pointee.fontWeight = newValue } @inline(__always) _modify { yield &_w().pointee.fontWeight } }
    public var fontFamily: String? { @inline(__always) get { _s.p.pointee.fontFamily } @inline(__always) set { _w().pointee.fontFamily = newValue } @inline(__always) _modify { yield &_w().pointee.fontFamily } }
    public var fontStyle: String? { @inline(__always) get { _s.p.pointee.fontStyle } @inline(__always) set { _w().pointee.fontStyle = newValue } @inline(__always) _modify { yield &_w().pointee.fontStyle } }
    /// the exact numeric `font-weight` (1…1000) when the cascade set one — `fontWeight` only holds the nine named
    /// buckets, so 350/450 used to compute to 400. Trusted only while it still falls in `fontWeight`'s bucket
    /// (`cssFontWeight`). nil = the bucket.
    public var fontWeightNumber: Int16? { @inline(__always) get { _s.p.pointee.fontWeightNumber } @inline(__always) set { _w().pointee.fontWeightNumber = newValue } @inline(__always) _modify { yield &_w().pointee.fontWeightNumber } }
    /// computed `font-stretch` as a percentage; nil = inherit / `normal` (100 %).
    public var fontStretch: CGFloat? { @inline(__always) get { _s.p.pointee.fontStretch } @inline(__always) set { _w().pointee.fontStretch = newValue } @inline(__always) _modify { yield &_w().pointee.fontStretch } }
    /// `font-synthesis` bits — 1 weight, 2 style, 4 small-caps; nil = inherit / initial (all three).
    public var fontSynthesis: UInt8? { @inline(__always) get { _s.p.pointee.fontSynthesis } @inline(__always) set { _w().pointee.fontSynthesis = newValue } @inline(__always) _modify { yield &_w().pointee.fontSynthesis } }
    /// the absolute-size keyword the computed font-size came from, 1…8 = `xx-small`…`xxx-large` (inherited with the
    /// size), 0 = none, -1 = the element declared a *relative* size (em/%/rem/ex/ch/`larger`/`smaller`). A keyword size
    /// follows the family: `medium` is 13 px for `monospace`.
    public var fontSizeKeyword: Int8 { @inline(__always) get { _s.p.pointee.fontSizeKeyword } @inline(__always) set { _w().pointee.fontSizeKeyword = newValue } @inline(__always) _modify { yield &_w().pointee.fontSizeKeyword } }
    public var textAlign: CSSTextAlign? { @inline(__always) get { _s.p.pointee.textAlign } @inline(__always) set { _w().pointee.textAlign = newValue } @inline(__always) _modify { yield &_w().pointee.textAlign } }
    public var textDecoration: CSSTextDecoration { @inline(__always) get { _s.p.pointee.textDecoration } @inline(__always) set { _w().pointee.textDecoration = newValue } @inline(__always) _modify { yield &_w().pointee.textDecoration } }
    // inherited decoration properties (nil = not specified, inherit): `text-shadow` (TD3 §5; [] = `none`),
    // `text-underline-offset` (TD4 §4.2), `text-underline-position` (§3.1), `text-decoration-skip-ink` (§4.3; false =
    // `none`).
    public var textShadows: [CSSTextShadow]? { @inline(__always) get { _s.p.pointee.textShadows } @inline(__always) set { _w().pointee.textShadows = newValue } @inline(__always) _modify { yield &_w().pointee.textShadows } }
    public var textUnderlineOffset: CSSTextDecorationLength? { @inline(__always) get { _s.p.pointee.textUnderlineOffset } @inline(__always) set { _w().pointee.textUnderlineOffset = newValue } @inline(__always) _modify { yield &_w().pointee.textUnderlineOffset } }
    public var textUnderlinePosition: CSSTextUnderlinePosition? { @inline(__always) get { _s.p.pointee.textUnderlinePosition } @inline(__always) set { _w().pointee.textUnderlinePosition = newValue } @inline(__always) _modify { yield &_w().pointee.textUnderlinePosition } }
    public var textDecorationSkipInk: Bool? { @inline(__always) get { _s.p.pointee.textDecorationSkipInk } @inline(__always) set { _w().pointee.textDecorationSkipInk = newValue } @inline(__always) _modify { yield &_w().pointee.textDecorationSkipInk } }
    // Text fill and stroke (Style/CSSTextFillStroke.swift): inherited, nil = not specified (inherit).
    public var webkitTextFillColor: CSSTextPaintColor? { @inline(__always) get { _s.p.pointee.webkitTextFillColor } @inline(__always) set { _w().pointee.webkitTextFillColor = newValue } @inline(__always) _modify { yield &_w().pointee.webkitTextFillColor } }
    public var webkitTextStrokeColor: CSSTextPaintColor? { @inline(__always) get { _s.p.pointee.webkitTextStrokeColor } @inline(__always) set { _w().pointee.webkitTextStrokeColor = newValue } @inline(__always) _modify { yield &_w().pointee.webkitTextStrokeColor } }
    public var webkitTextStrokeWidth: CGFloat? { @inline(__always) get { _s.p.pointee.webkitTextStrokeWidth } @inline(__always) set { _w().pointee.webkitTextStrokeWidth = newValue } @inline(__always) _modify { yield &_w().pointee.webkitTextStrokeWidth } }
    public var lineHeight: CGFloat? { @inline(__always) get { _s.p.pointee.lineHeight } @inline(__always) set { _w().pointee.lineHeight = newValue } @inline(__always) _modify { yield &_w().pointee.lineHeight } }
    /// When line-height is specified as a unitless number (e.g. `1.5`), this
    /// stores the multiplier so it can be re-resolved against each element's
    /// own font-size during inheritance, matching CSS spec behavior.
    public var lineHeightMultiplier: CGFloat? { @inline(__always) get { _s.p.pointee.lineHeightMultiplier } @inline(__always) set { _w().pointee.lineHeightMultiplier = newValue } @inline(__always) _modify { yield &_w().pointee.lineHeightMultiplier } }
    /// `line-height: normal` was specified (by the UA sheet or the author).
    /// Distinct from "not specified": a `normal` line-height must *not* inherit
    /// the parent's computed value, it re-derives from this element's own font.
    /// (WebKit's `font: -webkit-small-control` on form controls relies on this:
    /// a `<button>` inside `body { line-height: 1.5 }` uses `normal`, not 1.5.)
    public var lineHeightIsNormal: Bool { @inline(__always) get { _s.p.pointee.lineHeightIsNormal } @inline(__always) set { _w().pointee.lineHeightIsNormal = newValue } @inline(__always) _modify { yield &_w().pointee.lineHeightIsNormal } }
    /// UA-relative font size (`smaller`, `larger`, `2em` headings, the monospace
    /// 13/16 quirk). Resolved against the *parent's* font-size at inheritance
    /// time, so `<h1>` inside a 20 px block is 40 px like every browser.
    public var fontSizeScale: CGFloat? { @inline(__always) get { _s.p.pointee.fontSizeScale } @inline(__always) set { _w().pointee.fontSizeScale = newValue } @inline(__always) _modify { yield &_w().pointee.fontSizeScale } }
    /// WebKit's `FontDescription::isAbsoluteSize`: true once any ancestor (or the
    /// element itself) states a font-size. The monospace 13/16 quirk only fires
    /// while this is false, which is why `<code>` is 13 px on a plain page but
    /// 16 px inside `font-size: 16px`.
    public var fontSizeIsAbsolute: Bool { @inline(__always) get { _s.p.pointee.fontSizeIsAbsolute } @inline(__always) set { _w().pointee.fontSizeIsAbsolute = newValue } @inline(__always) _modify { yield &_w().pointee.fontSizeIsAbsolute } }
    /// `<pre>/<code>/<kbd>/<samp>/<tt>`: apply the fixed-font size quirk.
    public var monospaceSizeQuirk: Bool { @inline(__always) get { _s.p.pointee.monospaceSizeQuirk } @inline(__always) set { _w().pointee.monospaceSizeQuirk = newValue } @inline(__always) _modify { yield &_w().pointee.monospaceSizeQuirk } }
    public var letterSpacing: CGFloat? { @inline(__always) get { _s.p.pointee.letterSpacing } @inline(__always) set { _w().pointee.letterSpacing = newValue } @inline(__always) _modify { yield &_w().pointee.letterSpacing } }
    /// CSS `word-spacing` — extra advance added to every word-separator space.
    public var wordSpacing: CGFloat? { @inline(__always) get { _s.p.pointee.wordSpacing } @inline(__always) set { _w().pointee.wordSpacing = newValue } @inline(__always) _modify { yield &_w().pointee.wordSpacing } }
    public var whiteSpace: CSSWhiteSpace? { @inline(__always) get { _s.p.pointee.whiteSpace } @inline(__always) set { _w().pointee.whiteSpace = newValue } @inline(__always) _modify { yield &_w().pointee.whiteSpace } }
    /// An own `text-wrap` / `text-wrap-mode` declaration that won the cascade over any own
    /// `white-space` (which resets it). Folded into `whiteSpace` by the inheritance step, then
    /// cleared: `whiteSpace` stays the one value layout reads.
    public var textWrapMode: CSSTextWrapMode? { @inline(__always) get { _s.p.pointee.textWrapMode } @inline(__always) set { _w().pointee.textWrapMode = newValue } @inline(__always) _modify { yield &_w().pointee.textWrapMode } }
    public var textTransform: CSSTextTransform? { @inline(__always) get { _s.p.pointee.textTransform } @inline(__always) set { _w().pointee.textTransform = newValue } @inline(__always) _modify { yield &_w().pointee.textTransform } }
    public var lineClamp: Int? { @inline(__always) get { _s.p.pointee.lineClamp } @inline(__always) set { _w().pointee.lineClamp = newValue } @inline(__always) _modify { yield &_w().pointee.lineClamp } }
    public var textOverflowEllipsis: Bool { @inline(__always) get { _s.p.pointee.textOverflowEllipsis } @inline(__always) set { _w().pointee.textOverflowEllipsis = newValue } @inline(__always) _modify { yield &_w().pointee.textOverflowEllipsis } }
    public var wordBreak: CSSWordBreak? { @inline(__always) get { _s.p.pointee.wordBreak } @inline(__always) set { _w().pointee.wordBreak = newValue } @inline(__always) _modify { yield &_w().pointee.wordBreak } }
    public var overflowWrap: CSSOverflowWrap? { @inline(__always) get { _s.p.pointee.overflowWrap } @inline(__always) set { _w().pointee.overflowWrap = newValue } @inline(__always) _modify { yield &_w().pointee.overflowWrap } }

    // Visual
    public var opacity: Double { @inline(__always) get { _s.p.pointee.opacity } @inline(__always) set { _w().pointee.opacity = newValue } @inline(__always) _modify { yield &_w().pointee.opacity } }
    public var overflow: CSSOverflow { @inline(__always) get { _s.p.pointee.overflow } @inline(__always) set { _w().pointee.overflow = newValue } @inline(__always) _modify { yield &_w().pointee.overflow } }
    public var overflowX: CSSOverflow? { @inline(__always) get { _s.p.pointee.overflowX } @inline(__always) set { _w().pointee.overflowX = newValue } @inline(__always) _modify { yield &_w().pointee.overflowX } }
    public var overflowY: CSSOverflow? { @inline(__always) get { _s.p.pointee.overflowY } @inline(__always) set { _w().pointee.overflowY = newValue } @inline(__always) _modify { yield &_w().pointee.overflowY } }
    public var visibility: CSSVisibility { @inline(__always) get { _s.p.pointee.visibility } @inline(__always) set { _w().pointee.visibility = newValue } @inline(__always) _modify { yield &_w().pointee.visibility } }
    public var visibilitySpecified: Bool { @inline(__always) get { _s.p.pointee.visibilitySpecified } @inline(__always) set { _w().pointee.visibilitySpecified = newValue } @inline(__always) _modify { yield &_w().pointee.visibilitySpecified } }
    /// CSS initial value is `fill` (WebKit stretches an `<img>` to its box).
    public var objectFit: CSSObjectFit { @inline(__always) get { _s.p.pointee.objectFit } @inline(__always) set { _w().pointee.objectFit = newValue } @inline(__always) _modify { yield &_w().pointee.objectFit } }
    public var objectPosition: CSSBackgroundPosition { @inline(__always) get { _s.p.pointee.objectPosition } @inline(__always) set { _w().pointee.objectPosition = newValue } @inline(__always) _modify { yield &_w().pointee.objectPosition } }
    public var pointerEvents: CSSPointerEvents { @inline(__always) get { _s.p.pointee.pointerEvents } @inline(__always) set { _w().pointee.pointerEvents = newValue } @inline(__always) _modify { yield &_w().pointee.pointerEvents } }

    // Position
    public var position: CSSPosition { @inline(__always) get { _s.p.pointee.position } @inline(__always) set { _w().pointee.position = newValue } @inline(__always) _modify { yield &_w().pointee.position } }
    public var top: CGFloat? { @inline(__always) get { _s.p.pointee.top } @inline(__always) set { _w().pointee.top = newValue } @inline(__always) _modify { yield &_w().pointee.top } }
    public var right: CGFloat? { @inline(__always) get { _s.p.pointee.right } @inline(__always) set { _w().pointee.right = newValue } @inline(__always) _modify { yield &_w().pointee.right } }
    public var bottom: CGFloat? { @inline(__always) get { _s.p.pointee.bottom } @inline(__always) set { _w().pointee.bottom = newValue } @inline(__always) _modify { yield &_w().pointee.bottom } }
    public var left: CGFloat? { @inline(__always) get { _s.p.pointee.left } @inline(__always) set { _w().pointee.left = newValue } @inline(__always) _modify { yield &_w().pointee.left } }
    /// Logical 1 §4.3 (06-6): which physical inline insets hold an
    /// `inset-inline-start` (bit 0) / `inset-inline-end` (bit 1) value. They
    /// are written for the direction known at the time and moved when
    /// `direction` changes afterwards (it is often only inherited later).
    /// (Declared after `left` so it sits in that optional's padding.)
    public var logicalInlineInsets: UInt8 { @inline(__always) get { _s.p.pointee.logicalInlineInsets } @inline(__always) set { _w().pointee.logicalInlineInsets = newValue } @inline(__always) _modify { yield &_w().pointee.logicalInlineInsets } }
    /// Percentage / percentage-bearing `calc()` insets, nil when none (the `topPercent`… accessors below read and write
    /// it).
    public var insetExtras: CSSInsetExtras? { @inline(__always) get { _s.p.pointee.insetExtras } @inline(__always) set { _w().pointee.insetExtras = newValue } @inline(__always) _modify { yield &_w().pointee.insetExtras } }
    public var topPercent: CGFloat? {
        get { insetExtras?.topPercent }
        set { insetExtras = CSSInsetExtras.updating(insetExtras, side: 0, percent: .some(newValue), calc: nil) }
    }
    public var rightPercent: CGFloat? {
        get { insetExtras?.rightPercent }
        set { insetExtras = CSSInsetExtras.updating(insetExtras, side: 1, percent: .some(newValue), calc: nil) }
    }
    public var bottomPercent: CGFloat? {
        get { insetExtras?.bottomPercent }
        set { insetExtras = CSSInsetExtras.updating(insetExtras, side: 2, percent: .some(newValue), calc: nil) }
    }
    public var leftPercent: CGFloat? {
        get { insetExtras?.leftPercent }
        set { insetExtras = CSSInsetExtras.updating(insetExtras, side: 3, percent: .some(newValue), calc: nil) }
    }
    /// The percentage-bearing `calc()` insets (06-7): `insetCalc?.left`.
    public var insetCalc: CSSInsetExtras? { insetExtras }
    /// Set one side's calc (0 top, 1 right, 2 bottom, 3 left).
    public mutating func setInsetCalc(side: Int, _ calc: CSSCalcValue?) {
        insetExtras = CSSInsetExtras.updating(insetExtras, side: side, percent: nil, calc: .some(calc))
    }
    public var zIndex: Int? { @inline(__always) get { _s.p.pointee.zIndex } @inline(__always) set { _w().pointee.zIndex = newValue } @inline(__always) _modify { yield &_w().pointee.zIndex } }
    /// `isolation: isolate` — forces a stacking context (CSS Compositing §2.2).
    public var isolationIsolate: Bool { @inline(__always) get { _s.p.pointee.isolationIsolate } @inline(__always) set { _w().pointee.isolationIsolate = newValue } @inline(__always) _modify { yield &_w().pointee.isolationIsolate } }
    /// `mix-blend-mode` other than `normal` — forces a stacking context.
    public var mixBlendMode: String? { @inline(__always) get { _s.p.pointee.mixBlendMode } @inline(__always) set { _w().pointee.mixBlendMode = newValue } @inline(__always) _modify { yield &_w().pointee.mixBlendMode } }
    /// `will-change` naming a property that would create a stacking context
    /// (`transform`, `opacity`, `filter`, `perspective`, …).
    public var willChangeStackingContext: Bool { @inline(__always) get { _s.p.pointee.willChangeStackingContext } @inline(__always) set { _w().pointee.willChangeStackingContext = newValue } @inline(__always) _modify { yield &_w().pointee.willChangeStackingContext } }
    // Transforms 1 §3 / Filter Effects 1 §3 / Will Change 1 §2.1 key on "the value is not `none`", not on the matrix:
    // an identity `translate(0)` or `brightness(1)` still establishes a stacking context and a containing block for
    // abspos *and fixed* descendants. The parser sets these when a non-`none` value was given. (Bools here sit in the
    // padding before `transform`, so ResolvedStyle does not grow.)
    public var transformIsSet: Bool { @inline(__always) get { _s.p.pointee.transformIsSet } @inline(__always) set { _w().pointee.transformIsSet = newValue } @inline(__always) _modify { yield &_w().pointee.transformIsSet } }
    public var filterIsSet: Bool { @inline(__always) get { _s.p.pointee.filterIsSet } @inline(__always) set { _w().pointee.filterIsSet = newValue } @inline(__always) _modify { yield &_w().pointee.filterIsSet } }
    /// `will-change` names a property whose non-initial value makes a containing
    /// block for absolutely and fixed positioned descendants (`transform`,
    /// `perspective`, `filter`, `backdrop-filter`, `translate`/`rotate`/`scale`,
    /// `contain`, `offset-path`).
    public var willChangeContainingBlock: Bool { @inline(__always) get { _s.p.pointee.willChangeContainingBlock } @inline(__always) set { _w().pointee.willChangeContainingBlock = newValue } @inline(__always) _modify { yield &_w().pointee.willChangeContainingBlock } }
    /// CSS Containment 2 `contain` (one byte, in the same padding before `transform`).
    public var contain: CSSContain { @inline(__always) get { _s.p.pointee.contain } @inline(__always) set { _w().pointee.contain = newValue } @inline(__always) _modify { yield &_w().pointee.contain } }
    /// CSS Containment 3 §3.1 `container-type`: 0 `normal`, 1 `inline-size`, 2 `size` (`Style/CSSContainerQueries.swift`).
    public var containerType: UInt8 { @inline(__always) get { _s.p.pointee.containerType } @inline(__always) set { _w().pointee.containerType = newValue } @inline(__always) _modify { yield &_w().pointee.containerType } }
    /// CSS Containment 3 §3.2 `container-name` (empty = `none`).
    public var containerNames: [String] { @inline(__always) get { _s.p.pointee.containerNames } @inline(__always) set { _w().pointee.containerNames = newValue } @inline(__always) _modify { yield &_w().pointee.containerNames } }
    public var transform: CSSTransform { @inline(__always) get { _s.p.pointee.transform } @inline(__always) set { _w().pointee.transform = newValue } @inline(__always) _modify { yield &_w().pointee.transform } }
    public var transformOrigin: CSSTransformOrigin { @inline(__always) get { _s.p.pointee.transformOrigin } @inline(__always) set { _w().pointee.transformOrigin = newValue } @inline(__always) _modify { yield &_w().pointee.transformOrigin } }
    /// `translate`/`rotate`/`scale`, `perspective`, `perspective-origin`, `transform-style`, `backface-visibility`,
    /// `transform-box` (Style/CSSTransform.swift).
    public var transformRendering: CSSTransformRendering { @inline(__always) get { _s.p.pointee.transformRendering } @inline(__always) set { _w().pointee.transformRendering = newValue } @inline(__always) _modify { yield &_w().pointee.transformRendering } }

    // Box sizing
    public var boxSizing: CSSBoxSizing { @inline(__always) get { _s.p.pointee.boxSizing } @inline(__always) set { _w().pointee.boxSizing = newValue } @inline(__always) _modify { yield &_w().pointee.boxSizing } }

    // Outline
    public var outline: CSSOutline { @inline(__always) get { _s.p.pointee.outline } @inline(__always) set { _w().pointee.outline = newValue } @inline(__always) _modify { yield &_w().pointee.outline } }

    /// Backgrounds 3 §6 `border-image`. When it has a source that loads it replaces the border styles' painting.
    public var borderImage: CSSBorderImage { @inline(__always) get { _s.p.pointee.borderImage } @inline(__always) set { _w().pointee.borderImage = newValue } @inline(__always) _modify { yield &_w().pointee.borderImage } }

    // Filter
    public var filter: CSSFilter { @inline(__always) get { _s.p.pointee.filter } @inline(__always) set { _w().pointee.filter = newValue } @inline(__always) _modify { yield &_w().pointee.filter } }
    public var backdropFilter: CSSFilter { @inline(__always) get { _s.p.pointee.backdropFilter } @inline(__always) set { _w().pointee.backdropFilter = newValue } @inline(__always) _modify { yield &_w().pointee.backdropFilter } }

    // Shadow
    public var boxShadow: CSSBoxShadow? { @inline(__always) get { _s.p.pointee.boxShadow } @inline(__always) set { _w().pointee.boxShadow = newValue } @inline(__always) _modify { yield &_w().pointee.boxShadow } }
    /// Every `box-shadow` layer in declaration order (first = topmost). `boxShadow`
    /// stays as the first layer so existing call sites keep working.
    public var boxShadows: [CSSBoxShadow] { @inline(__always) get { _s.p.pointee.boxShadows } @inline(__always) set { _w().pointee.boxShadows = newValue } @inline(__always) _modify { yield &_w().pointee.boxShadows } }
    /// `filter: drop-shadow(...)` layers.
    public var dropShadows: [CSSBoxShadow] { @inline(__always) get { _s.p.pointee.dropShadows } @inline(__always) set { _w().pointee.dropShadows = newValue } @inline(__always) _modify { yield &_w().pointee.dropShadows } }
    /// `clip-path: <basic-shape>`
    public var clipPath: CSSBasicShape? { @inline(__always) get { _s.p.pointee.clipPath } @inline(__always) set { _w().pointee.clipPath = newValue } @inline(__always) _modify { yield &_w().pointee.clipPath } }
    /// the legacy `clip: rect(t, r, b, l)` (Masking 1 §6.1 / CSS 2.2 §11.1.2). nil = `auto`.
    public var clipRect: CSSClipRect? { @inline(__always) get { _s.p.pointee.clipRect } @inline(__always) set { _w().pointee.clipRect = newValue } @inline(__always) _modify { yield &_w().pointee.clipRect } }
    /// `mask-image` / `-webkit-mask-image`
    public var maskImage: CSSMaskSource? { @inline(__always) get { _s.p.pointee.maskImage } @inline(__always) set { _w().pointee.maskImage = newValue } @inline(__always) _modify { yield &_w().pointee.maskImage } }

    // Transition — `transition` is the first entry (kept for compatibility);
    // `transitions` holds every comma-separated entry.
    public var transition: CSSTransition? { @inline(__always) get { _s.p.pointee.transition } @inline(__always) set { _w().pointee.transition = newValue } @inline(__always) _modify { yield &_w().pointee.transition } }
    public var transitions: [CSSTransition] { @inline(__always) get { _s.p.pointee.transitions } @inline(__always) set { _w().pointee.transitions = newValue } @inline(__always) _modify { yield &_w().pointee.transitions } }

    /// The transition entry that applies to `property`, if any has a non-zero duration.
    public func activeTransition(for property: String) -> CSSTransition? {
        let list = transitions.isEmpty ? (transition.map { [$0] } ?? []) : transitions
        // Later entries win when several match (CSS: last matching declaration).
        for t in list.reversed() where t.duration > 0 && t.covers(property) {
            return t
        }
        return nil
    }

    // Animation — CSS Animations 1 §3: `animation-*` are comma-separated lists, one entry per `animation-name` (the
    // timeline is `Style/CSSAnimationTimeline.swift`).
    public var animations: [CSSAnimation] { @inline(__always) get { _s.p.pointee.animations } @inline(__always) set { _w().pointee.animations = newValue } @inline(__always) _modify { yield &_w().pointee.animations } }
    /// True once `StyleResolver` ran this element's animations through
    /// `CSSAnimationTimeline` (the animated values are already in this style).
    /// Generated boxes (`::before`/`::after`) are not sampled; the renderer's
    /// layer animation still plays them.
    public var animationsSampled: Bool { @inline(__always) get { _s.p.pointee.animationsSampled } @inline(__always) set { _w().pointee.animationsSampled = newValue } @inline(__always) _modify { yield &_w().pointee.animationsSampled } }
    /// Search results page perf fix: an ancestor is `display: none`, so this element has no box. WebKit resolves no
    /// style in such a subtree, so none of its CSS animations run or fire events (CSS Animations 1 §3: `display: none`
    /// terminates the animations of the element *and its descendants*). Set by the cascade from the parent; a flip
    /// forces the children's restyle. `HYDRADOM_ANIM_HIDDEN_SUBTREE_LEGACY=1` = never set (A/B).
    public var inDisplayNoneSubtree: Bool { @inline(__always) get { _s.p.pointee.inDisplayNoneSubtree } @inline(__always) set { _w().pointee.inDisplayNoneSubtree = newValue } @inline(__always) _modify { yield &_w().pointee.inDisplayNoneSubtree } }
    /// The first entry of `animations` (kept for the renderer's
    /// "has an animation" checks and older callers).
    public var animation: CSSAnimation? {
        get { animations.first }
        set {
            if let newValue {
                if animations.isEmpty { animations = [newValue] } else { animations[0] = newValue }
            } else {
                animations = []
            }
        }
    }
    /// `animation-play-state` of the first entry (`running` / `paused`).
    public var animationPlayState: String {
        get { (animations.first?.paused ?? false) ? "paused" : "running" }
        set {
            let paused = newValue.trimmingCharacters(in: .whitespaces).lowercased() == "paused"
            for i in animations.indices { animations[i].paused = paused }
        }
    }

    // Cursor
    public var cursor: CSSCursor { @inline(__always) get { _s.p.pointee.cursor } @inline(__always) set { _w().pointee.cursor = newValue } @inline(__always) _modify { yield &_w().pointee.cursor } }

    // Scrolling
    public var webkitOverflowScrolling: CSSOverflowScrolling { @inline(__always) get { _s.p.pointee.webkitOverflowScrolling } @inline(__always) set { _w().pointee.webkitOverflowScrolling = newValue } @inline(__always) _modify { yield &_w().pointee.webkitOverflowScrolling } }
    public var scrollSnapType: CSSScrollSnapType { @inline(__always) get { _s.p.pointee.scrollSnapType } @inline(__always) set { _w().pointee.scrollSnapType = newValue } @inline(__always) _modify { yield &_w().pointee.scrollSnapType } }
    public var scrollSnapAlign: CSSScrollSnapAlign { @inline(__always) get { _s.p.pointee.scrollSnapAlign } @inline(__always) set { _w().pointee.scrollSnapAlign = newValue } @inline(__always) _modify { yield &_w().pointee.scrollSnapAlign } }
    /// `scroll-snap-align`'s inline-axis value (the second keyword; = the block one when only one is given).
    public var scrollSnapAlignInline: CSSScrollSnapAlign { @inline(__always) get { _s.p.pointee.scrollSnapAlignInline } @inline(__always) set { _w().pointee.scrollSnapAlignInline = newValue } @inline(__always) _modify { yield &_w().pointee.scrollSnapAlignInline } }
    /// `scroll-snap-stop: always`.
    public var scrollSnapStopAlways: Bool { @inline(__always) get { _s.p.pointee.scrollSnapStopAlways } @inline(__always) set { _w().pointee.scrollSnapStopAlways = newValue } @inline(__always) _modify { yield &_w().pointee.scrollSnapStopAlways } }
    public var scrollMargin: CSSScrollSpacing { @inline(__always) get { _s.p.pointee.scrollMargin } @inline(__always) set { _w().pointee.scrollMargin = newValue } @inline(__always) _modify { yield &_w().pointee.scrollMargin } }
    public var scrollPadding: CSSScrollSpacing { @inline(__always) get { _s.p.pointee.scrollPadding } @inline(__always) set { _w().pointee.scrollPadding = newValue } @inline(__always) _modify { yield &_w().pointee.scrollPadding } }
    public var touchAction: CSSTouchAction { @inline(__always) get { _s.p.pointee.touchAction } @inline(__always) set { _w().pointee.touchAction = newValue } @inline(__always) _modify { yield &_w().pointee.touchAction } }

    // Grid
    public var gridTemplateColumns: [CSSGridTrack] { @inline(__always) get { _s.p.pointee.gridTemplateColumns } @inline(__always) set { _w().pointee.gridTemplateColumns = newValue } @inline(__always) _modify { yield &_w().pointee.gridTemplateColumns } }
    public var gridTemplateRows: [CSSGridTrack] { @inline(__always) get { _s.p.pointee.gridTemplateRows } @inline(__always) set { _w().pointee.gridTemplateRows = newValue } @inline(__always) _modify { yield &_w().pointee.gridTemplateRows } }
    public var gridColumn: CSSGridPlacement? { @inline(__always) get { _s.p.pointee.gridColumn } @inline(__always) set { _w().pointee.gridColumn = newValue } @inline(__always) _modify { yield &_w().pointee.gridColumn } }
    public var gridRow: CSSGridPlacement? { @inline(__always) get { _s.p.pointee.gridRow } @inline(__always) set { _w().pointee.gridRow = newValue } @inline(__always) _modify { yield &_w().pointee.gridRow } }
    /// The full grid values — line names, auto repeats, percentages, subgrid, `<grid-line>` placements
    /// (`Style/CSSGridTemplate.swift`). One boxed reference.
    public var gridExtras: CSSGridExtras? { @inline(__always) get { _s.p.pointee.gridExtras } @inline(__always) set { _w().pointee.gridExtras = newValue } @inline(__always) _modify { yield &_w().pointee.gridExtras } }

    // Vertical align
    public var verticalAlign: CSSVerticalAlign { @inline(__always) get { _s.p.pointee.verticalAlign } @inline(__always) set { _w().pointee.verticalAlign = newValue } @inline(__always) _modify { yield &_w().pointee.verticalAlign } }
    /// CSS 2.2 §10.8.1 `vertical-align: <length>` — raise (positive) or lower the box by this much; `verticalAlign`
    /// stays `.baseline`.
    public var verticalAlignLength: CGFloat? { @inline(__always) get { _s.p.pointee.verticalAlignLength } @inline(__always) set { _w().pointee.verticalAlignLength = newValue } @inline(__always) _modify { yield &_w().pointee.verticalAlignLength } }
    /// `vertical-align: <percentage>` as a fraction of the element's OWN
    /// `line-height` (resolved at layout time).
    public var verticalAlignPercent: CGFloat? { @inline(__always) get { _s.p.pointee.verticalAlignPercent } @inline(__always) set { _w().pointee.verticalAlignPercent = newValue } @inline(__always) _modify { yield &_w().pointee.verticalAlignPercent } }

    // Fill (SVG / icon color)
    public var fill: Color? { @inline(__always) get { _s.p.pointee.fill } @inline(__always) set { _w().pointee.fill = newValue } @inline(__always) _modify { yield &_w().pointee.fill } }
    /// `fill: currentColor` declared on this element (SVG 2 §13.2, Color 4 §6.2):
    /// the keyword computes to itself and is resolved against the `color` of the
    /// SVG element that paints (`fill` stays nil). Not inherited here — the SVG
    /// painter walks the ancestors for the inherited paint.
    public var fillCurrentColor: Bool { @inline(__always) get { _s.p.pointee.fillCurrentColor } @inline(__always) set { _w().pointee.fillCurrentColor = newValue } @inline(__always) _modify { yield &_w().pointee.fillCurrentColor } }
    /// SVG `stroke` from a CSS rule or the style attribute (`.clear` = `none`, nil = not declared here). Like `fill`,
    /// not inherited here: the SVG painters walk the ancestors (`SVGCSSStroke`).
    public var stroke: Color? { @inline(__always) get { _s.p.pointee.stroke } @inline(__always) set { _w().pointee.stroke = newValue } @inline(__always) _modify { yield &_w().pointee.stroke } }
    /// `stroke: currentColor` declared on this element (resolved against the painting element's `color`).
    public var strokeCurrentColor: Bool { @inline(__always) get { _s.p.pointee.strokeCurrentColor } @inline(__always) set { _w().pointee.strokeCurrentColor = newValue } @inline(__always) _modify { yield &_w().pointee.strokeCurrentColor } }
    /// SVG `stroke-width` from CSS, in px (nil = not declared here).
    public var strokeWidthCSS: CGFloat? { @inline(__always) get { _s.p.pointee.strokeWidthCSS } @inline(__always) set { _w().pointee.strokeWidthCSS = newValue } @inline(__always) _modify { yield &_w().pointee.strokeWidthCSS } }

    // User interaction
    public var userSelect: CSSUserSelect { @inline(__always) get { _s.p.pointee.userSelect } @inline(__always) set { _w().pointee.userSelect = newValue } @inline(__always) _modify { yield &_w().pointee.userSelect } }
    /// CSS UI 4 §7.2 `appearance` / `-webkit-appearance`: true for `none` (the control is laid out and painted as an
    /// ordinary box; its UA theme adjustments — `UAStyleSheet.applyAppearanceNone` — are dropped).
    public var appearanceNone: Bool { @inline(__always) get { _s.p.pointee.appearanceNone } @inline(__always) set { _w().pointee.appearanceNone = newValue } @inline(__always) _modify { yield &_w().pointee.appearanceNone } }
    /// Set by `StyleResolver.applyControlTheme` when WebKit iOS's native
    /// control look applies (paint only; `Renderer/FormControlTheme.swift`).
    public var nativeControlLook: Bool { @inline(__always) get { _s.p.pointee.nativeControlLook } @inline(__always) set { _w().pointee.nativeControlLook = newValue } @inline(__always) _modify { yield &_w().pointee.nativeControlLook } }
    public var cssFloat: CSSFloat { @inline(__always) get { _s.p.pointee.cssFloat } @inline(__always) set { _w().pointee.cssFloat = newValue } @inline(__always) _modify { yield &_w().pointee.cssFloat } }
    /// CSS 2.2 §9.5.2 `clear` (layout: `CSSFloatLayout.swift`).
    public var clear: CSSClear { @inline(__always) get { _s.p.pointee.clear } @inline(__always) set { _w().pointee.clear = newValue } @inline(__always) _modify { yield &_w().pointee.clear } }

    // List
    public var listStyleType: String? { @inline(__always) get { _s.p.pointee.listStyleType } @inline(__always) set { _w().pointee.listStyleType = newValue } @inline(__always) _modify { yield &_w().pointee.listStyleType } }
    /// HTML §15.5.4: a child of a closed `details` sits in the content slot, which WebKit hides with
    /// `content-visibility: hidden`: the box is laid out (it keeps its `getBoundingClientRect`) but adds no height to
    /// its parent's flow and is not painted (renderer). Fonts 4 §4.2: generic families are
    /// language-dependent. WebKit iOS resolves the generic `monospace` of an element whose language is written in Latin
    /// script (`lang="en"`, …) to Menlo (advance 0.602 em, a 19 px `normal` line at 16 px), and with no or an unknown
    /// language to Courier. The resolver rewrites the generic in `fontFamily` to this token for such elements, so every
    /// font lookup (they all take the family string) picks the right face; the serialisers map it back to `monospace`.
    public static let latinMonospaceToken = "-rn-monospace-latin"

    /// `fontFamily` as authored (the language token back to `monospace`).
    public static func authoredFontFamily(_ raw: String) -> String {
        raw.contains(latinMonospaceToken) ? raw.replacingOccurrences(of: latinMonospaceToken, with: "monospace") : raw
    }

    public var isSkippedContent: Bool {
        get { skippedContentKind != 0 }
        set { skippedContentKind = newValue ? 1 : 0 }
    }
    /// why the box is skipped. 1 = the closed `details` slot (each child adds no height — the slot is anonymous); 2 = a
    /// child of a `content-visibility: hidden` element, whose own size containment already hides the contents' height,
    /// so the child is laid out in normal flow (WebKit reports stacked rects) and only not painted.
    public var skippedContentKind: UInt8 { @inline(__always) get { _s.p.pointee.skippedContentKind } @inline(__always) set { _w().pointee.skippedContentKind = newValue } @inline(__always) _modify { yield &_w().pointee.skippedContentKind } }
    /// Layout hook: a skipped box that adds no height to its parent's flow.
    public var skippedContentCollapsesHeight: Bool { skippedContentKind == 1 }
    /// CSS Contain 2 §4 `content-visibility`: 0 visible, 1 hidden, 2 auto.
    /// Not inherited. `hidden="until-found"` maps to `hidden` (HTML §15.3.1).
    public var contentVisibility: UInt8 { @inline(__always) get { _s.p.pointee.contentVisibility } @inline(__always) set { _w().pointee.contentVisibility = newValue } @inline(__always) _modify { yield &_w().pointee.contentVisibility } }
    /// Lists 3 §3.4 `list-style-position` (inherited; nil = not specified).
    public var listStylePosition: CSSListStylePosition? { @inline(__always) get { _s.p.pointee.listStylePosition } @inline(__always) set { _w().pointee.listStylePosition = newValue } @inline(__always) _modify { yield &_w().pointee.listStylePosition } }
    /// Lists 3 §3.3 `list-style-image`: the URL, `"none"` when set to `none`,
    /// nil when not specified (inherited).
    public var listStyleImage: String? { @inline(__always) get { _s.p.pointee.listStyleImage } @inline(__always) set { _w().pointee.listStyleImage = newValue } @inline(__always) _modify { yield &_w().pointee.listStyleImage } }
    /// The `::marker` box's style for a list item (Lists 3 §3.2): the item's
    /// inherited values plus the UA and author `::marker` rules. Its content is
    /// filled by `CSSListMarkerPass` once list-item numbers are known.
    public var markerPseudo: PseudoElementStyle? { @inline(__always) get { _s.p.pointee.markerPseudo } @inline(__always) set { _w().pointee.markerPseudo = newValue } @inline(__always) _modify { yield &_w().pointee.markerPseudo } }

    // Pseudo-element content (::before / ::after)
    public var beforeContent: String? { @inline(__always) get { _s.p.pointee.beforeContent } @inline(__always) set { _w().pointee.beforeContent = newValue } @inline(__always) _modify { yield &_w().pointee.beforeContent } }
    public var afterContent: String? { @inline(__always) get { _s.p.pointee.afterContent } @inline(__always) set { _w().pointee.afterContent = newValue } @inline(__always) _modify { yield &_w().pointee.afterContent } }

    /// The *whole* computed style of the `::before` / `::after` box, not just its `content` string. CSS Generated
    /// Content §2: a matching rule with a `content` other than `none` makes the origin element generate a real box with
    /// its own background, border, size and position — a product site paints the entire dark global-header scrim with
    /// `.globalheader-dark.nav:before{content:"";position:fixed; height:var(--nav);background:#1d1d1f}`, and a
    /// `content: ""` box is the overwhelmingly common form on real sites. Boxed in a class because a struct cannot
    /// contain itself.
    public var beforePseudo: PseudoElementStyle? { @inline(__always) get { _s.p.pointee.beforePseudo } @inline(__always) set { _w().pointee.beforePseudo = newValue } @inline(__always) _modify { yield &_w().pointee.beforePseudo } }
    public var afterPseudo: PseudoElementStyle? { @inline(__always) get { _s.p.pointee.afterPseudo } @inline(__always) set { _w().pointee.afterPseudo = newValue } @inline(__always) _modify { yield &_w().pointee.afterPseudo } }

    // Pseudo-element styles (::placeholder)
    public var placeholderColor: Color? { @inline(__always) get { _s.p.pointee.placeholderColor } @inline(__always) set { _w().pointee.placeholderColor = newValue } @inline(__always) _modify { yield &_w().pointee.placeholderColor } }
    public var placeholderOpacity: CGFloat? { @inline(__always) get { _s.p.pointee.placeholderOpacity } @inline(__always) set { _w().pointee.placeholderOpacity = newValue } @inline(__always) _modify { yield &_w().pointee.placeholderOpacity } }

    // Pseudo-element styles (::marker)
    public var markerColor: Color? { @inline(__always) get { _s.p.pointee.markerColor } @inline(__always) set { _w().pointee.markerColor = newValue } @inline(__always) _modify { yield &_w().pointee.markerColor } }
    public var markerFontSize: CGFloat? { @inline(__always) get { _s.p.pointee.markerFontSize } @inline(__always) set { _w().pointee.markerFontSize = newValue } @inline(__always) _modify { yield &_w().pointee.markerFontSize } }
    public var markerContent: String? { @inline(__always) get { _s.p.pointee.markerContent } @inline(__always) set { _w().pointee.markerContent = newValue } @inline(__always) _modify { yield &_w().pointee.markerContent } }

    /// Raw parsed `content` property value. Used internally during style
    /// resolution to route values to `beforeContent` / `afterContent`.
    public var contentValue: String? { @inline(__always) get { _s.p.pointee.contentValue } @inline(__always) set { _w().pointee.contentValue = newValue } @inline(__always) _modify { yield &_w().pointee.contentValue } }

    // ===== counters, quotes, element `content` =====
    /// The element's own computed `content` (Generated Content 3 §1). On an
    /// ordinary element only a single `<image>` has an effect in WebKit: the
    /// element is replaced by it (`contentReplacementURL`).
    public var contentItems: CSSContentValue? { @inline(__always) get { _s.p.pointee.contentItems } @inline(__always) set { _w().pointee.contentItems = newValue } @inline(__always) _modify { yield &_w().pointee.contentItems } }
    /// `counter-reset` / `counter-increment` / `counter-set` (Lists 3 §4);
    /// `nil` = not specified (the HTML list-item hints then apply), `[]` = `none`.
    /// Not inherited.
    public var counterReset: [CSSCounterDirective]? { @inline(__always) get { _s.p.pointee.counterReset } @inline(__always) set { _w().pointee.counterReset = newValue } @inline(__always) _modify { yield &_w().pointee.counterReset } }
    public var counterIncrement: [CSSCounterDirective]? { @inline(__always) get { _s.p.pointee.counterIncrement } @inline(__always) set { _w().pointee.counterIncrement = newValue } @inline(__always) _modify { yield &_w().pointee.counterIncrement } }
    public var counterSet: [CSSCounterDirective]? { @inline(__always) get { _s.p.pointee.counterSet } @inline(__always) set { _w().pointee.counterSet = newValue } @inline(__always) _modify { yield &_w().pointee.counterSet } }
    /// `quotes` (Generated Content 3 §3.1), inherited; `nil` = `auto`.
    public var quotes: CSSQuotes? { @inline(__always) get { _s.p.pointee.quotes } @inline(__always) set { _w().pointee.quotes = newValue } @inline(__always) _modify { yield &_w().pointee.quotes } }
    /// `content: url(...)` on an ordinary element: the URL it is replaced by.
    public var contentReplacementURL: String? {
        guard case .items(let items)? = contentItems, items.count == 1,
              case .image(let url) = items[0] else { return nil }
        return url
    }

    // CSS custom properties (variables), inherited by default.
    /// Kept beside the copy-on-write block, not in it (watch pipeline fix): custom properties differ between elements
    /// that are otherwise styled alike (Tailwind's per-utility `--tw-*` values made nearly every one of a retail site's
    /// blocks distinct), so equal styles still share their block.
    public var customProperties: [String: String] = [:]

    // ===== BEGIN layout additions (grid / table / inline; owned by Layout) =====
    /// `justify-items` — inline-axis alignment of grid items in their cell.
    public var justifyItems: CSSJustifyItems { @inline(__always) get { _s.p.pointee.justifyItems } @inline(__always) set { _w().pointee.justifyItems = newValue } @inline(__always) _modify { yield &_w().pointee.justifyItems } }
    /// `justify-self` — per-item override of `justify-items`.
    public var justifySelf: CSSJustifyItems { @inline(__always) get { _s.p.pointee.justifySelf } @inline(__always) set { _w().pointee.justifySelf = newValue } @inline(__always) _modify { yield &_w().pointee.justifySelf } }
    /// Box Align 3 §5.4: which of justify-self/-items, align-self/-items were declared `safe`.
    public var alignSafety: CSSAlignSafety { @inline(__always) get { _s.p.pointee.alignSafety } @inline(__always) set { _w().pointee.alignSafety = newValue } @inline(__always) _modify { yield &_w().pointee.alignSafety } }
    /// `grid-auto-rows` — implicit row track sizes.
    public var gridAutoRows: [CSSGridTrack] { @inline(__always) get { _s.p.pointee.gridAutoRows } @inline(__always) set { _w().pointee.gridAutoRows = newValue } @inline(__always) _modify { yield &_w().pointee.gridAutoRows } }
    /// `grid-auto-columns` — implicit column track sizes.
    public var gridAutoColumns: [CSSGridTrack] { @inline(__always) get { _s.p.pointee.gridAutoColumns } @inline(__always) set { _w().pointee.gridAutoColumns = newValue } @inline(__always) _modify { yield &_w().pointee.gridAutoColumns } }
    /// `grid-auto-flow`.
    public var gridAutoFlow: CSSGridAutoFlow { @inline(__always) get { _s.p.pointee.gridAutoFlow } @inline(__always) set { _w().pointee.gridAutoFlow = newValue } @inline(__always) _modify { yield &_w().pointee.gridAutoFlow } }
    /// `grid-template-areas` parsed into a row-major name matrix.
    public var gridTemplateAreas: [[String]] { @inline(__always) get { _s.p.pointee.gridTemplateAreas } @inline(__always) set { _w().pointee.gridTemplateAreas = newValue } @inline(__always) _modify { yield &_w().pointee.gridTemplateAreas } }
    /// `grid-area: name` (the single-custom-ident form).
    public var gridAreaName: String? { @inline(__always) get { _s.p.pointee.gridAreaName } @inline(__always) set { _w().pointee.gridAreaName = newValue } @inline(__always) _modify { yield &_w().pointee.gridAreaName } }
    /// `repeat(auto-fill|auto-fit, ...)` in `grid-template-columns`: the repeated
    /// track list, expanded by the layout engine once the container width is known.
    public var gridColumnsAutoRepeat: CSSGridAutoRepeat { @inline(__always) get { _s.p.pointee.gridColumnsAutoRepeat } @inline(__always) set { _w().pointee.gridColumnsAutoRepeat = newValue } @inline(__always) _modify { yield &_w().pointee.gridColumnsAutoRepeat } }
    public var gridColumnsAutoRepeatTracks: [CSSGridTrack] { @inline(__always) get { _s.p.pointee.gridColumnsAutoRepeatTracks } @inline(__always) set { _w().pointee.gridColumnsAutoRepeatTracks = newValue } @inline(__always) _modify { yield &_w().pointee.gridColumnsAutoRepeatTracks } }
    /// `text-indent` (px and % forms).
    public var textIndent: CGFloat { @inline(__always) get { _s.p.pointee.textIndent } @inline(__always) set { _w().pointee.textIndent = newValue } @inline(__always) _modify { yield &_w().pointee.textIndent } }
    public var textIndentPercent: CGFloat? { @inline(__always) get { _s.p.pointee.textIndentPercent } @inline(__always) set { _w().pointee.textIndentPercent = newValue } @inline(__always) _modify { yield &_w().pointee.textIndentPercent } }
    // inherited text properties (Text 3 §4.2, §5, §6, §7).
    /// True when the element's own cascade set `text-indent`; otherwise it
    /// inherits (Text 3 §7.1: inherited: yes).
    public var textIndentSpecified: Bool { @inline(__always) get { _s.p.pointee.textIndentSpecified } @inline(__always) set { _w().pointee.textIndentSpecified = newValue } @inline(__always) _modify { yield &_w().pointee.textIndentSpecified } }
    public var textIndentHanging: Bool { @inline(__always) get { _s.p.pointee.textIndentHanging } @inline(__always) set { _w().pointee.textIndentHanging = newValue } @inline(__always) _modify { yield &_w().pointee.textIndentHanging } }
    public var textIndentEachLine: Bool { @inline(__always) get { _s.p.pointee.textIndentEachLine } @inline(__always) set { _w().pointee.textIndentEachLine = newValue } @inline(__always) _modify { yield &_w().pointee.textIndentEachLine } }
    /// `tab-size`: a `<number>` of spaces (nil = 8) or, with
    /// `tabSizeIsLength`, a length in px.
    public var tabSize: CGFloat? { @inline(__always) get { _s.p.pointee.tabSize } @inline(__always) set { _w().pointee.tabSize = newValue } @inline(__always) _modify { yield &_w().pointee.tabSize } }
    public var tabSizeIsLength: Bool { @inline(__always) get { _s.p.pointee.tabSizeIsLength } @inline(__always) set { _w().pointee.tabSizeIsLength = newValue } @inline(__always) _modify { yield &_w().pointee.tabSizeIsLength } }
    public var textAlignLogical: CSSTextAlignLogical? { @inline(__always) get { _s.p.pointee.textAlignLogical } @inline(__always) set { _w().pointee.textAlignLogical = newValue } @inline(__always) _modify { yield &_w().pointee.textAlignLogical } }
    /// `text-align: -webkit-center` (HTML UA `center`, `caption`). Laid out as `center`; kept so the computed value
    /// serialises as WebKit's. Inherited together with `textAlign`. Also set with `.left` / `.right` for WebKit's
    /// `-webkit-left` / `-webkit-right` (the table-part `align` hints): the flag means "the legacy `-webkit-` keyword
    /// of `textAlign`"; only `center` moves blocks.
    public var textAlignWebkitCenter: Bool { @inline(__always) get { _s.p.pointee.textAlignWebkitCenter } @inline(__always) set { _w().pointee.textAlignWebkitCenter = newValue } @inline(__always) _modify { yield &_w().pointee.textAlignWebkitCenter } }
    public var textAlignLast: CSSTextAlignLast? { @inline(__always) get { _s.p.pointee.textAlignLast } @inline(__always) set { _w().pointee.textAlignLast = newValue } @inline(__always) _modify { yield &_w().pointee.textAlignLast } }
    public var textAlignLastSpecified: Bool { @inline(__always) get { _s.p.pointee.textAlignLastSpecified } @inline(__always) set { _w().pointee.textAlignLastSpecified = newValue } @inline(__always) _modify { yield &_w().pointee.textAlignLastSpecified } }
    public var direction: CSSDirection? {
        @inline(__always) get { _s.p.pointee.direction }
        set {
            let oldValue = _s.p.pointee.direction
            _w().pointee.direction = newValue
            if logicalInlineInsets != 0, (oldValue == .rtl) != (newValue == .rtl) {
                remapLogicalInlineInsets()
            }
        }
    }
    /// Not inherited.
    public var unicodeBidi: CSSUnicodeBidi { @inline(__always) get { _s.p.pointee.unicodeBidi } @inline(__always) set { _w().pointee.unicodeBidi = newValue } @inline(__always) _modify { yield &_w().pointee.unicodeBidi } }
    public var lineBreak: CSSLineBreak? { @inline(__always) get { _s.p.pointee.lineBreak } @inline(__always) set { _w().pointee.lineBreak = newValue } @inline(__always) _modify { yield &_w().pointee.lineBreak } }
    public var hyphens: CSSHyphens? { @inline(__always) get { _s.p.pointee.hyphens } @inline(__always) set { _w().pointee.hyphens = newValue } @inline(__always) _modify { yield &_w().pointee.hyphens } }
    /// Ruby 1 §3.1 `ruby-position` (inherited; nil = not set here): true for `under` (WebKit `-webkit-ruby-position:
    /// after`), false for `over` / `alternate` / `inter-character` (laid out as `over`).
    public var rubyPositionUnder: Bool? { @inline(__always) get { _s.p.pointee.rubyPositionUnder } @inline(__always) set { _w().pointee.rubyPositionUnder = newValue } @inline(__always) _modify { yield &_w().pointee.rubyPositionUnder } }
    // Fonts 4 §2.6, §6, §7.2 and `text-rendering` (Style/CSSFontFeatures.swift). All inherited; nil = not set here.
    public var fontKerning: CSSFontKerning? { @inline(__always) get { _s.p.pointee.fontKerning } @inline(__always) set { _w().pointee.fontKerning = newValue } @inline(__always) _modify { yield &_w().pointee.fontKerning } }
    public var textRendering: CSSTextRendering? { @inline(__always) get { _s.p.pointee.textRendering } @inline(__always) set { _w().pointee.textRendering = newValue } @inline(__always) _modify { yield &_w().pointee.textRendering } }
    public var fontVariantCaps: CSSFontVariantCaps? { @inline(__always) get { _s.p.pointee.fontVariantCaps } @inline(__always) set { _w().pointee.fontVariantCaps = newValue } @inline(__always) _modify { yield &_w().pointee.fontVariantCaps } }
    public var fontVariantLigatures: CSSFontVariantLigatures? { @inline(__always) get { _s.p.pointee.fontVariantLigatures } @inline(__always) set { _w().pointee.fontVariantLigatures = newValue } @inline(__always) _modify { yield &_w().pointee.fontVariantLigatures } }
    public var fontVariantNumeric: [String]? { @inline(__always) get { _s.p.pointee.fontVariantNumeric } @inline(__always) set { _w().pointee.fontVariantNumeric = newValue } @inline(__always) _modify { yield &_w().pointee.fontVariantNumeric } }
    public var fontFeatureSettings: [CSSFontFeatureSetting]? { @inline(__always) get { _s.p.pointee.fontFeatureSettings } @inline(__always) set { _w().pointee.fontFeatureSettings = newValue } @inline(__always) _modify { yield &_w().pointee.fontFeatureSettings } }
    public var fontSizeAdjust: CSSFontSizeAdjust? { @inline(__always) get { _s.p.pointee.fontSizeAdjust } @inline(__always) set { _w().pointee.fontSizeAdjust = newValue } @inline(__always) _modify { yield &_w().pointee.fontSizeAdjust } }
    /// `border-collapse: collapse`.
    public var borderCollapse: Bool { @inline(__always) get { _s.p.pointee.borderCollapse } @inline(__always) set { _w().pointee.borderCollapse = newValue } @inline(__always) _modify { yield &_w().pointee.borderCollapse } }
    /// `border-spacing` (horizontal, vertical) for `border-collapse: separate`.
    /// The CSS *initial* value is 0; the familiar 2 px comes from the UA rule
    /// `table { border-spacing: 2px }`, which only matches a real `<table>`.
    /// Defaulting to 2 here gave every `display: table` `<div>` 2 px gutters
    /// WebKit does not draw (CSSLayoutTest 232/233/234/238).
    public var borderSpacingX: CGFloat { @inline(__always) get { _s.p.pointee.borderSpacingX } @inline(__always) set { _w().pointee.borderSpacingX = newValue } @inline(__always) _modify { yield &_w().pointee.borderSpacingX } }
    public var borderSpacingY: CGFloat { @inline(__always) get { _s.p.pointee.borderSpacingY } @inline(__always) set { _w().pointee.borderSpacingY = newValue } @inline(__always) _modify { yield &_w().pointee.borderSpacingY } }
    /// `border-collapse` / `border-spacing` are inherited (CSS 2.2 §17.6): true when this element's own cascade (author
    /// or UA) set them, so `StyleResolver.inheritProperties` leaves them alone.
    public var borderCollapseSpecified: Bool { @inline(__always) get { _s.p.pointee.borderCollapseSpecified } @inline(__always) set { _w().pointee.borderCollapseSpecified = newValue } @inline(__always) _modify { yield &_w().pointee.borderCollapseSpecified } }
    public var borderSpacingSpecified: Bool { @inline(__always) get { _s.p.pointee.borderSpacingSpecified } @inline(__always) set { _w().pointee.borderSpacingSpecified = newValue } @inline(__always) _modify { yield &_w().pointee.borderSpacingSpecified } }
    /// `table-layout: fixed`.
    public var tableLayoutFixed: Bool { @inline(__always) get { _s.p.pointee.tableLayoutFixed } @inline(__always) set { _w().pointee.tableLayoutFixed = newValue } @inline(__always) _modify { yield &_w().pointee.tableLayoutFixed } }
    /// CSS 2.2 §17.4.1 `caption-side` (inherited; nil = not specified here, initial `top`)
    public var captionSideBottom: Bool? { @inline(__always) get { _s.p.pointee.captionSideBottom } @inline(__always) set { _w().pointee.captionSideBottom = newValue } @inline(__always) _modify { yield &_w().pointee.captionSideBottom } }
    /// CSS 2.2 §17.6.1.1 `empty-cells` (inherited; nil = initial `show`).
    public var emptyCellsHide: Bool? { @inline(__always) get { _s.p.pointee.emptyCellsHide } @inline(__always) set { _w().pointee.emptyCellsHide = newValue } @inline(__always) _modify { yield &_w().pointee.emptyCellsHide } }
    // ===== END layout additions =====

    public init() { _s = ResolvedStyleStorage.initial }

    // MARK: Copy-on-write storage (watch pipeline fix, `Style/ResolvedStyleStorage.swift`)
    /// Every stored property lives in one shared, copy-on-write `ResolvedStyleFields` block: a
    /// `ResolvedStyle` is one reference (8 bytes) and a copy is a retain. The first write to a
    /// style whose block is shared (another style, a map, the intern table) copies the block.
    @usableFromInline var _s: ResolvedStyleStorage
    /// The block, made unique for writing.
    @inline(__always) @usableFromInline mutating func _w() -> UnsafeMutablePointer<ResolvedStyleFields> {
        if !isKnownUniquelyReferenced(&_s) { _s = ResolvedStyleStorage(copying: _s) }
        return _s.p
    }

    /// Return the CSS string value for a given camelCase or kebab-case property name.
    /// Used by getComputedStyle() to expose resolved values to JavaScript.
    public func cssValue(for property: String) -> String? {
        switch property {
        case "display": return computedDisplayCSS
        case "content-visibility", "contentVisibility":
            return contentVisibility == 1 ? "hidden" : contentVisibility == 2 ? "auto" : "visible"
        case "flex-direction", "flexDirection": return Self.flexDirToCSS(flexDirection)
        case "flex-wrap", "flexWrap": return Self.flexWrapToCSS(flexWrap)
        case "justify-content", "justifyContent": return Self.justifyToCSS(justifyContent)
        case "align-items", "alignItems": return Self.alignItemsToCSS(alignItems)
        case "align-self", "alignSelf": return Self.alignSelfToCSS(alignSelf)
        case "align-content", "alignContent": return Self.alignContentToCSS(alignContent)
        case "flex-grow", "flexGrow": return "\(flexGrow)"
        case "flex-shrink", "flexShrink": return "\(flexShrink)"
        case "order": return "\(order)"
        case "gap": return Self.px(gap)
        case "row-gap", "rowGap":
            if let p = rowGapPercent { return "\(p * 100)%" }
            return rowGap.map { Self.px($0) }
        case "column-gap", "columnGap":
            if let p = columnGapPercent { return "\(p * 100)%" }
            return columnGap.map { Self.px($0) }
        case "width": return width.map { Self.px($0) }
        case "height": return height.map { Self.px($0) }
        case "min-width", "minWidth": return minWidth.map { Self.px($0) }
        case "max-width", "maxWidth": return maxWidth.map { Self.px($0) }
        case "min-height", "minHeight": return minHeight.map { Self.px($0) }
        case "max-height", "maxHeight": return maxHeight.map { Self.px($0) }
        case "aspect-ratio", "aspectRatio": return aspectRatio.map { "\($0)" }
        case "padding-top", "paddingTop": return Self.px(padding.top)
        case "padding-right", "paddingRight": return Self.px(padding.right)
        case "padding-bottom", "paddingBottom": return Self.px(padding.bottom)
        case "padding-left", "paddingLeft": return Self.px(padding.left)
        case "margin-top", "marginTop": return Self.px(margin.top)
        case "margin-right", "marginRight": return Self.px(margin.right)
        case "margin-bottom", "marginBottom": return Self.px(margin.bottom)
        case "margin-left", "marginLeft": return Self.px(margin.left)
        case "color": return color.map { Self.colorToCSS($0) }
        case "background-color", "backgroundColor": return backgroundColor.map { Self.colorToCSS($0) }
        // WebKit resolves `currentcolor` in the computed value.
        case "-webkit-text-fill-color", "webkitTextFillColor": return usedTextFillColor.map { Self.colorToCSS($0) }
        case "-webkit-text-stroke-color", "webkitTextStrokeColor": return usedTextStrokeColor.map { Self.colorToCSS($0) }
        case "-webkit-text-stroke-width", "webkitTextStrokeWidth": return Self.px(usedTextStrokeWidth)
        case "font-size", "fontSize": return fontSize.map { Self.px($0) }
        case "font-weight", "fontWeight": return fontWeight.map { _ in String(cssFontWeight) }
        case "font-family", "fontFamily": return fontFamily.map(Self.authoredFontFamily)
        case "font-style", "fontStyle": return fontStyle
        case "text-align", "textAlign":
            if let logical = textAlignLogical { return logical == .start ? "start" : "end" }
            if textAlignWebkitCenter { return "-webkit-" + Self.textAlignToCSS(textAlign ?? .center) }
            return textAlign.map { Self.textAlignToCSS($0) }
        case "line-height", "lineHeight": return lineHeight.map { Self.px($0) } ?? (lineHeightIsNormal ? "normal" : nil)
        // WebKit reports a zero letter-spacing as `normal` and word-spacing as a length (`0px`).
        case "letter-spacing", "letterSpacing": return letterSpacing.map { $0 == 0 ? "normal" : Self.px($0) } ?? "normal"
        case "word-spacing", "wordSpacing": return Self.px(wordSpacing ?? 0)
        case "white-space", "whiteSpace": return whiteSpace.map { Self.whiteSpaceToCSS($0) }
        case "text-transform", "textTransform": return textTransform.map { Self.textTransformToCSS($0) }
        case "word-break", "wordBreak": return wordBreak.map { Self.wordBreakToCSS($0) }
        case "overflow-wrap", "overflowWrap", "word-wrap", "wordWrap":
            switch overflowWrap {
            case .breakWord: return "break-word"
            case .anywhere: return "anywhere"
            default: return "normal"
            }
        case "text-overflow", "textOverflow": return textOverflowEllipsis ? "ellipsis" : nil
        case "opacity": return String(opacity)
        case "overflow":
            let o = computedOverflow
            return o.x == o.y ? Self.overflowToCSS(o.x) : Self.overflowToCSS(o.x) + " " + Self.overflowToCSS(o.y)
        case "overflow-x", "overflowX": return Self.overflowToCSS(computedOverflowX)
        case "overflow-y", "overflowY": return Self.overflowToCSS(computedOverflowY)
        case "visibility": return Self.visibilityToCSS(visibility)
        case "object-fit", "objectFit": return Self.objectFitToCSS(objectFit)
        case "pointer-events", "pointerEvents": return pointerEvents == .auto ? "auto" : "none"
        case "position": return Self.positionToCSS(position)
        case "top": return top.map { Self.px($0) }
        case "right": return right.map { Self.px($0) }
        case "bottom": return bottom.map { Self.px($0) }
        case "left": return left.map { Self.px($0) }
        case "z-index", "zIndex": return zIndex.map { String($0) }
        case "box-sizing", "boxSizing": return boxSizing == .contentBox ? "content-box" : "border-box"
        case "clear": return clear.cssKeyword
        case "vertical-align", "verticalAlign":
            if let l = verticalAlignLength { return Self.px(l) }
            if let p = verticalAlignPercent { return "\(p * 100)%" }
            switch verticalAlign {
            case .baseline: return "baseline"; case .top: return "top"; case .middle: return "middle"
            case .bottom: return "bottom"; case .textTop: return "text-top"
            case .textBottom: return "text-bottom"; case .sub: return "sub"; case .super: return "super"
            }
        case "float", "cssFloat": return cssFloat == .none ? "none" : (cssFloat == .left ? "left" : "right")
        case "user-select", "userSelect": return userSelect == .auto ? "auto" : (userSelect == .none ? "none" : "text")
        case "list-style-type", "listStyleType": return listStyleType
        case "list-style-position", "listStylePosition":
            return listStylePosition == .inside ? "inside" : "outside"
        case "list-style-image", "listStyleImage":
            guard let url = listStyleImage, url != "none" else { return "none" }
            return "url(\"\(url)\")"
        default:
            if property.hasPrefix("--") { return customProperties[property] }
            return nil
        }
    }

    // CSSOM number formatting — `10px`, not the Swift `10.0px`, and channels rounded, not truncated (an animated
    // `rgb(166, 64, 89)` read back as 88: 89/255*255 = 88.99999).
    private static func px(_ v: CGFloat) -> String { v == 0 ? "0px" : CSSAnimationInterpolation.format(Double(v)) + "px" }

    private static func colorToCSS(_ c: Color) -> String {
        let u = UIColor(c)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        u.getRed(&r, green: &g, blue: &b, alpha: &a)
        func ch(_ x: CGFloat) -> Int { Int((max(0, min(1, x)) * 255).rounded()) }
        if a >= 1.0 { return String(format: "rgb(%d, %d, %d)", ch(r), ch(g), ch(b)) }
        return String(format: "rgba(%d, %d, %d, %.2g)", ch(r), ch(g), ch(b), a)
    }

    private static func fontWeightToCSS(_ w: Font.Weight) -> String {
        switch w {
        // Same mapping as `CSSValueParser.parseFontWeight`, `WebFontRegistry.cssWeight`
        // and `ComputedStyleSerializer.fontWeightCSS`: CSS 100 is stored as `.thin`,
        // 200 as `.ultraLight`.
        case .thin: "100"; case .ultraLight: "200"; case .light: "300"; case .regular: "400"
        case .medium: "500"; case .semibold: "600"; case .bold: "700"; case .heavy: "800"; case .black: "900"
        default: "400"
        }
    }
    static func displayToCSS(_ d: CSSDisplay) -> String {
        switch d { case .block: "block"; case .inline: "inline"; case .flex: "flex"; case .inlineFlex: "inline-flex"; case .inlineBlock: "inline-block"; case .none: "none"; case .listItem: "list-item"; case .contents: "contents"; case .grid: "grid"; case .inlineGrid: "inline-grid"; case .table: "table"; case .inlineTable: "inline-table"; case .tableRow: "table-row"; case .tableRowGroup: "table-row-group"; case .tableCell: "table-cell"; case .tableCaption: "table-caption"; case .tableColumn: "table-column"; case .tableColumnGroup: "table-column-group" }
    }
    private static func flexDirToCSS(_ d: CSSFlexDirection) -> String {
        switch d { case .row: "row"; case .column: "column"; case .rowReverse: "row-reverse"; case .columnReverse: "column-reverse" }
    }
    private static func flexWrapToCSS(_ w: CSSFlexWrap) -> String {
        switch w { case .nowrap: "nowrap"; case .wrap: "wrap"; case .wrapReverse: "wrap-reverse" }
    }
    private static func justifyToCSS(_ j: CSSJustifyContent) -> String { j.cssKeyword }
    private static func alignItemsToCSS(_ a: CSSAlignItems) -> String { a.cssKeyword }
    private static func alignSelfToCSS(_ a: CSSAlignSelf) -> String { a.cssKeyword }
    private static func alignContentToCSS(_ a: CSSAlignContent) -> String { a.cssKeyword }
    private static func overflowToCSS(_ o: CSSOverflow) -> String {
        switch o { case .visible: "visible"; case .hidden: "hidden"; case .scroll: "scroll"; case .auto: "auto"; case .clip: "clip" }
    }
    private static func visibilityToCSS(_ v: CSSVisibility) -> String {
        switch v { case .visible: "visible"; case .hidden: "hidden"; case .collapse: "collapse" }
    }
    private static func positionToCSS(_ p: CSSPosition) -> String {
        switch p { case .static: "static"; case .relative: "relative"; case .absolute: "absolute"; case .fixed: "fixed"; case .sticky: "sticky" }
    }
    private static func objectFitToCSS(_ o: CSSObjectFit) -> String {
        switch o { case .fill: "fill"; case .contain: "contain"; case .cover: "cover"; case .none: "none"; case .scaleDown: "scale-down" }
    }
    private static func textAlignToCSS(_ t: CSSTextAlign) -> String {
        switch t { case .left: "left"; case .center: "center"; case .right: "right"; case .justify: "justify" }
    }
    private static func whiteSpaceToCSS(_ w: CSSWhiteSpace) -> String {
        switch w { case .normal: "normal"; case .nowrap: "nowrap"; case .pre: "pre"; case .preWrap: "pre-wrap"; case .preLine: "pre-line"; case .breakSpaces: "break-spaces" }
    }
    private static func textTransformToCSS(_ t: CSSTextTransform) -> String {
        switch t { case .none: "none"; case .uppercase: "uppercase"; case .lowercase: "lowercase"; case .capitalize: "capitalize"; case .fullWidth: "full-width" }
    }
    private static func wordBreakToCSS(_ w: CSSWordBreak) -> String {
        switch w { case .normal: "normal"; case .breakAll: "break-all"; case .keepAll: "keep-all"; case .breakWord: "break-word" }
    }
}

/// The computed style of one generated-content box, boxed so `ResolvedStyle`
/// (a struct) can hold it. See `CSSPseudoElements.swift`.
nonisolated public final class PseudoElementStyle {
    public let style: ResolvedStyle
    /// The resolved `content` string. Empty is meaningful: it still generates a box.
    public let content: String
    /// The computed `content` list: strings, `attr()`, counters, quotes, images. `content` is its text once counters
    /// and quote depth are known (`CSSGeneratedContentPass`).
    public let items: [CSSContentItem]
    /// The style of an anonymous replaced box for each `url()` item: the
    /// generated box's inherited properties, `display: inline`.
    public let imageStyle: ResolvedStyle?
    /// `content` split into text runs and images, in order — what
    /// `PseudoElementStore` turns into the generated box's children.
    let parts: [PseudoContentPart]

    public init(style: ResolvedStyle, content: String, items: [CSSContentItem] = [],
                imageStyle: ResolvedStyle? = nil) {
        self.style = style
        self.content = content
        self.items = items
        self.imageStyle = imageStyle
        self.parts = content.isEmpty ? [] : [.text(content)]
    }

    init(style: ResolvedStyle, content: String, items: [CSSContentItem],
         imageStyle: ResolvedStyle?, parts: [PseudoContentPart]) {
        self.style = style
        self.content = content
        self.items = items
        self.imageStyle = imageStyle
        self.parts = parts
    }

    /// True when the text depends on document order (counters / quotes).
    public var needsDocumentOrder: Bool { items.contains { $0.needsDocumentOrder } }

    /// The same box with its (counter / quote) text re-rendered. Images keep
    /// their place after the text.
    func withContent(_ text: String) -> PseudoElementStyle {
        var parts: [PseudoContentPart] = text.isEmpty ? [] : [.text(text)]
        for case .image(let url) in items { parts.append(.image(url)) }
        return PseudoElementStyle(style: style, content: text, items: items,
                                  imageStyle: imageStyle, parts: parts)
    }
}

/// One child of a generated box: a text run or an anonymous replaced image.
nonisolated enum PseudoContentPart: Equatable {
    case text(String)
    case image(String)
}

// the "not `none`" tests.
nonisolated extension ResolvedStyle {
    /// `transform` is not `none` (an identity matrix counts), Transforms 1 §3 —
    /// nor are `translate`/`rotate`/`scale`, `perspective`, or
    /// `transform-style: preserve-3d` (Transforms 2 §5.1, §6.1, §6.2: each
    /// establishes a stacking context and a containing block).
    @inline(__always) public var hasTransform: Bool {
        transformIsSet || !transform.isIdentity || transformRendering.hasIndividualTransform
            || transformRendering.perspective != nil || transformRendering.preserve3D
    }
    /// `filter` is not `none` (an identity function list counts), Filter Effects 1 §3.
    @inline(__always) public var hasFilter: Bool { filterIsSet || !filter.isIdentity }
    /// Establishes the containing block for `position: fixed` descendants (and so
    /// for absolute ones too): a transform, filter, backdrop-filter, or a
    /// `will-change` naming one of them (Transforms 1 §3, Filter Effects 1 §3,
    /// Will Change 1 §2.1). Being positioned does *not* capture a fixed box.
    public var establishesFixedContainingBlock: Bool {
        hasTransform || hasFilter || !backdropFilter.isIdentity || willChangeContainingBlock
            || containsLayoutOrPaint   // Containment 2 §3.2/§3.4
    }
}

// CSS Containment 2.
nonisolated extension ResolvedStyle {
    /// Containment 2 §3.1-§3.4: layout, paint and size containment have no
    /// effect on an element that generates no principal box, an internal
    /// table box other than a cell, or a non-atomic inline-level box.
    @inline(__always) var containmentApplies: Bool {
        switch display {
        case .none, .contents, .inline, .tableRow, .tableRowGroup, .tableColumn, .tableColumnGroup:
            return false
        default:
            return true
        }
    }
    /// Layout containment (§3.2): an independent formatting context, a
    /// containing block for absolutely and fixed positioned descendants, and
    /// a stacking context.
    @inline(__always) public var containsLayout: Bool { contain.contains(.layout) && containmentApplies }
    /// Paint containment (§3.4): all of layout's box effects, plus the
    /// contents are clipped to the padding box (`overflow-clip-margin` 0).
    @inline(__always) public var containsPaint: Bool { contain.contains(.paint) && containmentApplies }
    @inline(__always) public var containsLayoutOrPaint: Bool {
        !contain.isEmpty && (contain.contains(.layout) || contain.contains(.paint)) && containmentApplies
    }
    /// Size containment (§3.1): sized as if it had no contents (not for a
    /// box whose inner display type is table).
    @inline(__always) public var containsSize: Bool {
        contain.contains(.size) && containmentApplies && display != .table && display != .inlineTable
    }
}

// Overflow 3 §3.1 computed values. The stored `overflowX`/`overflowY` are the specified longhands (nil = from the
// `overflow` shorthand); read these instead.
nonisolated extension ResolvedStyle {
    /// "as specified, except with `visible`/`clip` computing to `auto`/`hidden`
    /// (respectively) if one of `overflow-x` or `overflow-y` is neither
    /// `visible` nor `clip`".
    public var computedOverflow: (x: CSSOverflow, y: CSSOverflow) {
        var x = overflowX ?? overflow
        var y = overflowY ?? overflow
        let xPassive = x == .visible || x == .clip
        let yPassive = y == .visible || y == .clip
        if xPassive && !yPassive { x = x == .visible ? .auto : .hidden }
        if yPassive && !xPassive { y = y == .visible ? .auto : .hidden }
        return (x, y)
    }
    @inline(__always) public var computedOverflowX: CSSOverflow { computedOverflow.x }
    @inline(__always) public var computedOverflowY: CSSOverflow { computedOverflow.y }
    /// A scroll container: `overflow` is `hidden`, `scroll` or `auto` (after the
    /// §3.1 pairing both axes agree). Scroll containers establish a BFC, clip at
    /// the padding box and are a baseline barrier; `clip` does only the clipping.
    public var isScrollContainer: Bool {
        let x = computedOverflowX
        return x != .visible && x != .clip
    }
    /// Paint clips content in that axis (`hidden`/`scroll`/`auto`/`clip`).
    public var clipsOverflowX: Bool { computedOverflowX != .visible }
    public var clipsOverflowY: Bool { computedOverflowY != .visible }
}

// MARK: - Logical inline insets

nonisolated extension ResolvedStyle {
    /// `direction` flipped after `inset-inline-start`/`-end` were mapped to a
    /// physical side: move them to the other side. Both given → swap `left`
    /// and `right`; one given → it moves and the side it leaves is `auto`
    /// (the logical value was the later declaration for its old side).
    mutating func remapLogicalInlineInsets() {
        let l = (left, leftPercent, insetCalc?.left)
        let r = (right, rightPercent, insetCalc?.right)
        let startInLeft = direction != .rtl   // where the logical start lives now
        let hasStart = logicalInlineInsets & 1 != 0
        let hasEnd = logicalInlineInsets & 2 != 0
        var newL: (CGFloat?, CGFloat?, CSSCalcValue?) = l
        var newR: (CGFloat?, CGFloat?, CSSCalcValue?) = r
        if hasStart && hasEnd {
            newL = r; newR = l
        } else if hasStart {
            // start was on the old side: right when it now belongs left.
            if startInLeft { newL = r; newR = (nil, nil, nil) } else { newR = l; newL = (nil, nil, nil) }
        } else if hasEnd {
            if startInLeft { newR = l; newL = (nil, nil, nil) } else { newL = r; newR = (nil, nil, nil) }
        }
        left = newL.0; leftPercent = newL.1; setInsetCalc(side: 3, newL.2)
        right = newR.0; rightPercent = newR.1; setInsetCalc(side: 1, newR.2)
    }
}

