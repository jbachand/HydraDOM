import SwiftUI
import Synchronization

/// Classifies CSS properties into layout-critical vs visual-only phases.
/// Layout properties affect box model / positioning and are resolved first so
/// the page structure can render immediately. Visual properties (colors, fonts,
/// shadows, etc.) are resolved asynchronously in a second pass.
nonisolated public enum CSSPropertyPhase: Sendable {
    case layout
    case visual
}

/// Parses CSS value strings and applies them to a ResolvedStyle.
/// Uses internal caches for frequently parsed values (colors, lengths).
nonisolated public struct CSSValueParser: Sendable {

    /// Determines the resolution phase for a CSS property name.
    /// Layout-phase properties affect geometry / box model / flow.
    /// Everything else is visual.
    public static func phase(for property: String) -> CSSPropertyPhase {
        switch logicalToPhysical[property] ?? property {
        // Display & positioning
        case "display", "position", "top", "right", "bottom", "left", "inset",
             "inset-inline", "inset-block",
             "inset-inline-start", "inset-inline-end",
             "inset-block-start", "inset-block-end":
            return .layout

        // Box model dimensions
        case "width", "height", "min-width", "max-width", "min-height", "max-height", "aspect-ratio",
             "box-sizing", "-webkit-box-sizing", "-moz-box-sizing":
            return .layout

        // Margin
        case "margin", "margin-top", "margin-right", "margin-bottom", "margin-left",
             "margin-inline", "margin-block":
            return .layout

        // Padding
        case "padding", "padding-top", "padding-right", "padding-bottom", "padding-left",
             "padding-inline", "padding-block":
            return .layout

        // Flex layout
        case "flex-direction", "-webkit-flex-direction", "-webkit-box-orient",
             "flex-wrap", "-webkit-flex-wrap",
             "flex-flow", "-webkit-flex-flow",
             "justify-content", "-webkit-justify-content", "-webkit-box-pack",
             "align-items", "-webkit-align-items", "-webkit-box-align",
             "align-self", "-webkit-align-self",
             "align-content", "-webkit-align-content",
             "flex-grow", "-webkit-flex-grow", "-webkit-box-flex",
             "flex-shrink", "-webkit-flex-shrink",
             "flex-basis", "-webkit-flex-basis",
             "flex", "-webkit-flex",
             "order", "-webkit-order", "-webkit-box-ordinal-group",
             "justify-items", "justify-self", "place-content", "place-items", "place-self":
            return .layout

        // Gap
        case "gap", "row-gap", "column-gap":
            return .layout

        // Overflow & visibility (affect layout clipping)
        case "overflow", "overflow-x", "overflow-y", "visibility":
            return .layout

        // White-space and word-break affect text layout / wrapping
        case "white-space", "word-break", "overflow-wrap", "text-wrap", "text-wrap-mode":
            return .layout

        // Border radius affects clipping layout
        case "border-top-left-radius", "border-top-right-radius",
             "border-bottom-left-radius", "border-bottom-right-radius":
            return .layout

        // List style affects list-item marker layout
        case "list-style-type", "list-style", "list-style-position", "list-style-image":
            return .layout

        // Generated content has a size.
        case "content", "counter-reset", "counter-increment", "counter-set", "quotes":
            return .layout

        // Scroll snap affects scroll container layout
        case "scroll-snap-type", "scroll-snap-align", "scroll-snap-stop",
             "scroll-margin", "scroll-margin-top", "scroll-margin-right", "scroll-margin-bottom", "scroll-margin-left",
             "scroll-margin-block", "scroll-margin-inline", "scroll-margin-block-start", "scroll-margin-block-end",
             "scroll-margin-inline-start", "scroll-margin-inline-end",
             "scroll-padding", "scroll-padding-top", "scroll-padding-right", "scroll-padding-bottom", "scroll-padding-left",
             "scroll-padding-block", "scroll-padding-inline", "scroll-padding-block-start", "scroll-padding-block-end",
             "scroll-padding-inline-start", "scroll-padding-inline-end":
            return .layout

        // Float and clear affect layout
        case "float", "clear":
            return .layout

        // Grid layout
        case "grid-template-columns", "grid-template-rows", "grid-column", "grid-row", "grid-area",
             "grid", "grid-template", "grid-template-areas", "grid-auto-rows", "grid-auto-columns",
             "grid-auto-flow", "grid-row-start", "grid-row-end", "grid-column-start", "grid-column-end":
            return .layout

        // Per-side border widths affect box model
        case "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
             "border-block-width", "border-inline-width":
            return .layout

        default:
            return .visual
        }
    }

    /// CSS Logical 1 §4 — with `writing-mode: horizontal-tb` and `direction: ltr`
    /// (the only writing mode we lay out) every logical *longhand* is a plain
    /// alias for a physical one: block-start = top, inline-start = left. Mapping
    /// the name here, once, in front of the property switch means every logical
    /// property inherits the physical one's complete behaviour (`auto` margins,
    /// percentages, `calc()`, min/max clamping, `thin`/`medium`/`thick`, …)
    /// instead of needing a hand-written copy per property.
    ///
    /// The two-value logical shorthands (`margin-block`, `padding-inline`,
    /// `inset-block`, `border-inline-width`, …) are **not** in here: they map one
    /// value pair onto two sides, so they have their own cases below.
    static let logicalToPhysical: [String: String] = [
        // Sizing 3 §5 / Logical 1 §4.1
        "inline-size": "width",
        "block-size": "height",
        "min-inline-size": "min-width",
        "max-inline-size": "max-width",
        "min-block-size": "min-height",
        "max-block-size": "max-height",
        // Logical 1 §4.3 — margins
        "margin-inline-start": "margin-left",
        "margin-inline-end": "margin-right",
        "margin-block-start": "margin-top",
        "margin-block-end": "margin-bottom",
        "-webkit-margin-start": "margin-left",
        "-webkit-margin-end": "margin-right",
        "-webkit-margin-before": "margin-top",
        "-webkit-margin-after": "margin-bottom",
        // Logical 1 §4.5 — padding
        "padding-inline-start": "padding-left",
        "padding-inline-end": "padding-right",
        "padding-block-start": "padding-top",
        "padding-block-end": "padding-bottom",
        "-webkit-padding-start": "padding-left",
        "-webkit-padding-end": "padding-right",
        "-webkit-padding-before": "padding-top",
        "-webkit-padding-after": "padding-bottom",
        // Logical 1 §4.6 — borders
        "border-inline-start": "border-left",
        "border-inline-end": "border-right",
        "border-block-start": "border-top",
        "border-block-end": "border-bottom",
        "border-inline-start-width": "border-left-width",
        "border-inline-end-width": "border-right-width",
        "border-block-start-width": "border-top-width",
        "border-block-end-width": "border-bottom-width",
        "border-inline-start-style": "border-left-style",
        "border-inline-end-style": "border-right-style",
        "border-block-start-style": "border-top-style",
        "border-block-end-style": "border-bottom-style",
        "border-inline-start-color": "border-left-color",
        "border-inline-end-color": "border-right-color",
        "border-block-start-color": "border-top-color",
        "border-block-end-color": "border-bottom-color",
        // Logical 1 §4.7 — corner radii (sites built with atomic CSS write only these: a social site's dialogs, buttons
        // and avatars were square)
        "border-start-start-radius": "border-top-left-radius",
        "border-start-end-radius": "border-top-right-radius",
        "border-end-start-radius": "border-bottom-left-radius",
        "border-end-end-radius": "border-bottom-right-radius",
        // Logical 1 §4.4 — insets. `inset-inline-start`/`-end` are *not* here: they depend on `direction`, see
        // `applyLogicalInlineInset`.
        "inset-block-start": "top",
        "inset-block-end": "bottom",
        // Box Alignment 3 §8.1: the legacy grid gap names are aliases of the unprefixed properties.
        "grid-row-gap": "row-gap",
        "grid-column-gap": "column-gap",
        "grid-gap": "gap"
    ]

    /// Shared color parsing cache to avoid re-parsing identical color strings.
    /// A `Mutex` (perf fix, style off the main thread): the refresh cascade runs
    /// on the cooperative pool while a forced flush cascades on the main thread
    /// and layout parses values on its own thread.
    private static let colorCache = Mutex<[String: Color?]>([:])

    /// Shared length parsing cache for repeated length values (same lock rule).
    private static let lengthCache = Mutex<[String: CGFloat?]>([:])

    /// Clear all value parser caches. Call on page teardown to free memory.
    /// Also resets the `@font-face` / `@keyframes` registry that the parser fills.
    public static func clearCaches() {
        colorCache.withLock { $0.removeAll() }
        lengthCache.withLock { $0.removeAll() }
        CSSAtRuleRegistry.shared.reset()
        CSSPropertyRegistry.shared.reset()
    }

    private let viewport: CSSViewport

    /// When false, `parseLength` / `parseColor` bypass the shared static caches
    /// (which are not thread-safe). The parse-time validator runs that way
    /// because stylesheets are parsed concurrently.
    var usesSharedCaches = true

    /// Font-size used to resolve `em`, `ex` and `ch` (and `%`/`em` on `font-size`
    /// itself, where the resolver sets it to the *parent's* font-size before the
    /// font-size pass). `StyleResolver` updates this per element.
    public var emBase: CGFloat = 16

    /// Root (`<html>`) font-size used to resolve `rem`. Default 16 px.
    public var rootFontSize: CGFloat = 16

    /// The content-box width / height of the element's nearest query container, for the `cq*` units. nil = no eligible
    /// container on that axis: the small viewport answers.
    public var containerWidth: Double?
    public var containerHeight: Double?

    /// Computed `line-height` of the element, used to resolve the `lh` unit
    /// (CSS Values 4 §5.1.2). Zero means "unknown" and falls back to
    /// `normalLineHeightFactor * emBase`.
    public var lineHeightBase: CGFloat = 0

    /// Computed `line-height` of the root element, used to resolve `rlh`.
    public var rootLineHeight: CGFloat = 0

    /// The used advance of `0` and the x-height of the element's first
    /// available font, in px, for `ch` / `ex` (CSS Values 4 §6.1.1). Set by the
    /// style resolver from CoreText; nil falls back to the spec's 0.5em.
    public var chAdvance: CGFloat?
    public var exHeight: CGFloat?
    /// The cap height of that font, for `cap`; nil falls back to 0.72em.
    public var capHeight: CGFloat?

    /// `line-height: normal` approximation used when `lh`/`rlh` have no
    /// computed line-height to resolve against.
    static let normalLineHeightFactor: CGFloat = 1.2

    /// Safe-area insets used by `env(safe-area-inset-*)`; defaults to zero. Set by HydraDOM URL stream pages only
    /// (`HydraStreamSafeArea.swift`: the page area's overlap with the window's unsafe edges, zero without
    /// `viewport-fit=cover`); the browser app's own pages leave it at zero. Locked (perf fix: async style/layout — the
    /// cascade reads it on its thread; a main-thread write must never be seen torn).
    public static var safeAreaInsets: CSSEdgeInsets {
        get { safeAreaInsetsStorage.withLock { $0 } }
        set { safeAreaInsetsStorage.withLock { $0 = newValue } }
    }
    private static let safeAreaInsetsStorage = Mutex(CSSEdgeInsets())

    /// Replaces every `env(name[, fallback])` in `value` with its resolved length.
    /// Supports `safe-area-inset-top|right|bottom|left` (window insets) and
    /// falls back to the author fallback (or `0px`) for unknown names.
    public static func resolveEnvFunctions(in value: String) -> String {
        guard value.range(of: "env(", options: .caseInsensitive) != nil else { return value }
        var result = ""
        var index = value.startIndex
        while index < value.endIndex {
            if let open = value[index...].range(of: "env(", options: .caseInsensitive),
               open.lowerBound == index {
                // Find the matching close paren.
                var depth = 1
                var cursor = open.upperBound
                while cursor < value.endIndex {
                    let ch = value[cursor]
                    if ch == "(" { depth += 1 }
                    if ch == ")" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    cursor = value.index(after: cursor)
                }
                let inner = String(value[open.upperBound..<min(cursor, value.endIndex)])
                result += resolveEnvArguments(inner)
                index = cursor < value.endIndex ? value.index(after: cursor) : value.endIndex
            } else if let next = value[index...].range(of: "env(", options: .caseInsensitive) {
                result += value[index..<next.lowerBound]
                index = next.lowerBound
            } else {
                result += value[index...]
                break
            }
        }
        return result
    }

    private static func resolveEnvArguments(_ inner: String) -> String {
        var depth = 0
        var name = ""
        var fallback: String? = nil
        for ch in inner {
            if fallback == nil {
                if ch == "(" { depth += 1 }
                if ch == ")" { depth = max(0, depth - 1) }
                if ch == "," && depth == 0 { fallback = ""; continue }
                name.append(ch)
            } else {
                fallback!.append(ch)
            }
        }
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let insets = safeAreaInsets
        let px: CGFloat?
        switch key {
        case "safe-area-inset-top": px = insets.top
        case "safe-area-inset-right": px = insets.right
        case "safe-area-inset-bottom": px = insets.bottom
        case "safe-area-inset-left": px = insets.left
        default: px = nil
        }
        if let px { return "\(Double(px))px" }
        if let fallback, !fallback.trimmingCharacters(in: .whitespaces).isEmpty {
            return resolveEnvFunctions(in: fallback.trimmingCharacters(in: .whitespaces))
        }
        return "0px"
    }

    /// True when `value` mentions a font-relative unit (em/rem/ex/ch), in which
    /// case cached results must be keyed by the current em/rem bases.
    private static func usesFontRelativeUnit(_ value: String) -> Bool {
        // Style perf fix (value traits): one byte pass, not six `contains`.
        if !CSSValueTraits.legacy { return containsAnyASCII(value, fontRelativeNeedles) }
        return value.contains("em") || value.contains("ex") || value.contains("ch")
            || value.contains("cap") || value.contains("ic") || value.contains("lh")
    }

    private static let fontRelativeNeedles: [[UInt8]] = ["em", "ex", "ch", "cap", "ic", "lh"].map { Array($0.utf8) }
    private static let viewportNeedles: [[UInt8]] = ["vh", "vw", "vmin", "vmax"].map { Array($0.utf8) }

    /// Whether `value` contains any of the (ASCII, case-sensitive) needles —
    /// `value.contains(a) || value.contains(b) || …` on the bytes.
    static func containsAnyASCII(_ value: String, _ needles: [[UInt8]]) -> Bool {
        var v = value
        return v.withUTF8 { b in
            let n = b.count
            var i = 0
            while i < n {
                let c = b[i]
                for needle in needles where needle[0] == c && i + needle.count <= n {
                    var k = 1
                    while k < needle.count, b[i + k] == needle[k] { k += 1 }
                    if k == needle.count { return true }
                }
                i += 1
            }
            return false
        }
    }

    /// Absolute font-size keywords (CSS Fonts §4.4, medium = 16 px).
    private static let fontSizeKeywords: [String: CGFloat] = [
        "xx-small": 9, "x-small": 10, "small": 13, "medium": 16,
        "large": 18, "x-large": 24, "xx-large": 32, "xxx-large": 48
    ]

    /// Parses a `font-size` value relative to `emBase` (the parent's font-size):
    /// keywords, `smaller`/`larger`, percentages, em/rem and absolute lengths.
    ///
    /// `<absolute-size> | <relative-size> | <length-percentage [0,∞]>` (Fonts 4
    /// §3.5): a negative size or a unitless number is invalid (`nil`), and a
    /// math function's percentage is of the parent's size too.
    public func parseFontSize(_ value: String) -> CGFloat? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let kw = Self.fontSizeKeywords[v] { return kw }
        if v == "-webkit-xxx-large" { return 48 }
        if v == "smaller" { return emBase / 1.2 }
        if v == "larger" { return emBase * 1.2 }
        switch parseLengthPercentage(v, allowNegative: false) {
        case .px(let px)?: return px
        case .percent(let f)?: return emBase * f
        case .calc(let c)?: return c.evaluate(percentBase: Double(emBase)).map { Swift.max(0, CGFloat($0)) }
        case nil: return nil
        }
    }

    public static let supportedProperties: Set<String> = [
        "display",
        "color",
        "background-color",
        "background-image",
        "background",
        "background-size",
        "background-repeat",
        "background-position",
        "background-origin",
        "background-clip",
        "-webkit-background-clip",
        // Style/CSSTextFillStroke.swift
        "-webkit-text-fill-color", "-webkit-text-stroke-color", "-webkit-text-stroke-width", "-webkit-text-stroke",
        "background-attachment",
        "background-blend-mode",
        "font-size",
        "font-weight",
        "font-family",
        "font-style",
        "font-stretch",
        "font-synthesis",
        "font",
        "text-align",
        "text-transform",
        "text-decoration",
        "text-decoration-line",
        "text-decoration-style",
        "text-decoration-color",
        "text-decoration-thickness",
        "text-decoration-skip-ink",
        "text-underline-offset",
        "text-underline-position",
        "text-shadow",
        "text-overflow",
        "line-height",
        "letter-spacing",
        "word-spacing",
        "line-clamp",
        "-webkit-line-clamp",
        "white-space",
        "opacity",
        "overflow",
        "overflow-x",
        "overflow-y",
        "visibility",
        "pointer-events",
        "padding",
        "padding-top",
        "padding-right",
        "padding-bottom",
        "padding-left",
        "margin",
        "margin-top",
        "margin-right",
        "margin-bottom",
        "margin-left",
        "width",
        "height",
        "aspect-ratio",
        "min-width",
        "max-width",
        "min-height",
        "max-height",
        "border",
        "border-width",
        "border-color",
        "border-style",
        "border-radius",
        "border-top",
        "border-bottom",
        "border-left",
        "border-right",
        "flex-direction",
        "-webkit-flex-direction",
        "-webkit-box-orient",
        "flex-wrap",
        "-webkit-flex-wrap",
        "flex-flow",
        "-webkit-flex-flow",
        "justify-content",
        "-webkit-justify-content",
        "-webkit-box-pack",
        "align-items",
        "-webkit-align-items",
        "-webkit-box-align",
        "align-self",
        "-webkit-align-self",
        "align-content",
        "-webkit-align-content",
        "flex-grow",
        "-webkit-flex-grow",
        "-webkit-box-flex",
        "flex-shrink",
        "-webkit-flex-shrink",
        "flex-basis",
        "-webkit-flex-basis",
        "order",
        "-webkit-order",
        "-webkit-box-ordinal-group",
        "gap",
        "row-gap",
        "column-gap",
        "flex",
        "-webkit-flex",
        "position",
        "top",
        "right",
        "bottom",
        "left",
        "z-index",
        "transform",
        "list-style-type",
        "list-style",
        "list-style-position",
        "list-style-image",
        "object-fit",
        "object-position",
        "image-rendering",
        "box-shadow",
        "-webkit-box-shadow",
        "-moz-box-shadow",
        "transition",
        "transition-property",
        "transition-duration",
        "transition-timing-function",
        "transition-delay",
        "-webkit-transition",
        "-moz-transition",
        "-o-transition",
        "animation",
        "animation-name",
        "animation-duration",
        "animation-timing-function",
        "animation-delay",
        "animation-iteration-count",
        "animation-direction",
        "animation-fill-mode",
        "-webkit-animation",
        "-moz-animation",
        "cursor",
        "-webkit-overflow-scrolling",
        "color-scheme",
        "padding-block", "padding-block-start", "padding-block-end", "padding-inline",
        "margin-block", "margin-block-start", "margin-block-end", "margin-inline",
        "inset-block-start", "inset-block-end", "inset-inline-start", "inset-inline-end",
        // CSS Logical 1 §4 — the rest of the logical box model
        "inline-size", "block-size",
        "min-inline-size", "max-inline-size", "min-block-size", "max-block-size",
        "-webkit-margin-before", "-webkit-margin-after",
        "-webkit-padding-before", "-webkit-padding-after",
        "border-block", "border-inline",
        "border-block-start", "border-block-end", "border-inline-start", "border-inline-end",
        "border-block-width", "border-block-style", "border-block-color",
        "border-inline-width", "border-inline-style", "border-inline-color",
        "border-block-start-width", "border-block-start-style", "border-block-start-color",
        "border-block-end-width", "border-block-end-style", "border-block-end-color",
        "border-inline-start-width", "border-inline-start-style", "border-inline-start-color",
        "border-inline-end-width", "border-inline-end-style", "border-inline-end-color",
        "content",
        "counter-reset", "counter-increment", "counter-set", "quotes",
        "border-image", "-webkit-border-image", "border-image-source", "border-image-slice",
        "border-image-width", "border-image-outset", "border-image-repeat",
        "outline",
        "outline-width",
        "outline-color",
        "outline-style",
        "outline-offset",
        "vertical-align",
        "box-sizing",
        "-webkit-box-sizing",
        "-moz-box-sizing",
        "fill", "stroke", "stroke-width",
        "word-break",
        "overflow-wrap",
        "border-top-left-radius",
        "border-top-right-radius",
        "border-bottom-left-radius",
        "border-bottom-right-radius",
        "-webkit-tap-highlight-color",
        "filter",
        "-webkit-filter",
        "user-select",
        "-webkit-user-select",
        "-moz-user-select",
        "-ms-user-select",
        "-webkit-transform",
        "transform-origin",
        "-webkit-transform-origin",
        "translate", "rotate", "scale", "perspective", "-webkit-perspective",
        "perspective-origin", "-webkit-perspective-origin", "transform-style",
        "-webkit-transform-style", "backface-visibility", "-webkit-backface-visibility",
        "transform-box",
        "border-top-color",
        "border-right-color",
        "border-bottom-color",
        "border-left-color",
        "border-top-width",
        "border-right-width",
        "border-bottom-width",
        "border-left-width",
        "border-top-style",
        "border-right-style",
        "border-bottom-style",
        "border-left-style",
        "float",
        "clear",
        "backdrop-filter",
        "animation-play-state",
        "-webkit-animation-play-state",
        "clip-path",
        "-webkit-clip-path",
        "mask-image",
        "-webkit-mask-image",
        "-webkit-backdrop-filter",
        "-webkit-font-smoothing",
        "-moz-osx-font-smoothing",
        "text-rendering",
        "contain",
        "container", "container-type", "container-name",
        "content-visibility",
        "forced-color-adjust",
        "inset",
        "inset-inline",
        "inset-block",
        "inset-inline-start",
        "inset-inline-end",
        "inset-block-start",
        "inset-block-end",
        "overscroll-behavior",
        "overscroll-behavior-x",
        "overscroll-behavior-y",
        "resize",
        "word-wrap",
        "clip",
        "grid-area",
        "grid-template-columns",
        "grid-template-rows",
        "grid-column",
        "grid-row",
        "margin-inline-start",
        "margin-inline-end",
        "-webkit-margin-start",
        "-webkit-margin-end",
        "padding-inline-start",
        "padding-inline-end",
        "-webkit-padding-start",
        "-webkit-padding-end",
        "font-display",
        "scroll-snap-type",
        "scroll-snap-align",
        "scroll-snap-stop",
        "scroll-margin", "scroll-margin-top", "scroll-margin-right", "scroll-margin-bottom", "scroll-margin-left",
        "scroll-margin-block", "scroll-margin-inline", "scroll-margin-block-start", "scroll-margin-block-end",
        "scroll-margin-inline-start", "scroll-margin-inline-end",
        "scroll-padding", "scroll-padding-top", "scroll-padding-right", "scroll-padding-bottom", "scroll-padding-left",
        "scroll-padding-block", "scroll-padding-inline", "scroll-padding-block-start", "scroll-padding-block-end",
        "scroll-padding-inline-start", "scroll-padding-inline-end",
        "touch-action",
        // layout additions 
        "justify-items",
        "justify-self",
        "place-content",
        "place-items",
        "place-self",
        "grid-auto-rows",
        "grid-auto-columns",
        "grid-auto-flow",
        "grid-template-areas",
        "grid-template",
        "grid",
        "grid-gap",
        "grid-row-gap",
        "grid-column-gap",
        "grid-row-start",
        "grid-row-end",
        "grid-column-start",
        "grid-column-end",
        "text-indent",
        "text-align-last",
        "direction",
        "unicode-bidi",
        "tab-size",
        "-moz-tab-size",
        "line-break",
        "-webkit-line-break",
        "hyphens",
        "-webkit-hyphens",
        "ruby-position",
        "-webkit-ruby-position",
        "font-kerning", "-webkit-font-kerning", "font-variant-caps", "font-variant-ligatures",
        "-webkit-font-variant-ligatures", "font-variant-numeric", "font-feature-settings",
        "-webkit-font-feature-settings", "font-size-adjust", "font-variant",
        "border-collapse",
        "border-spacing",
        "table-layout",
        "caption-side",
        "empty-cells"
    ]

    public init(viewport: CSSViewport = CSSViewport(width: 1024, height: 768)) {
        self.viewport = viewport
    }

    /// `container-type: normal | size | inline-size` → 0 / 2 / 1 (Containment 3 §3.1; `scroll-state` alone is
    /// `normal` for size queries).
    static func parseContainerType(_ value: String) -> UInt8? {
        let words = value.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
        guard !words.isEmpty else { return nil }
        var t: UInt8 = 0
        for w in words {
            switch w {
            case "normal": if words.count != 1 { return nil }
            case "size": t = 2
            case "inline-size": t = 1
            case "scroll-state": break
            default: return nil
            }
        }
        return t
    }

    /// `container-name: none | <custom-ident>+` (Containment 3 §3.2).
    static func parseContainerNames(_ value: String) -> [String]? {
        let words = value.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
        guard !words.isEmpty else { return nil }
        if words.count == 1, words[0].lowercased() == "none" { return [] }
        let reserved: Set<String> = ["none", "and", "not", "or", "initial", "inherit", "unset", "default"]
        for w in words where reserved.contains(w.lowercased()) { return nil }
        return words
    }

    public static func supports(property: String) -> Bool {
        supportedProperties.contains(property.lowercased())
    }

    /// Applies one declaration. Returns `false` — and writes **nothing** — when
    /// the value does not match the property's grammar.
    ///
    /// Syntax 3 §5.4.4 / CSS 2.2 §4.2: an invalid declaration is *ignored*, so
    /// the declaration that was winning before it still wins. Literal values
    /// are already filtered at parse time (`CSSParser.parseDeclarations` asks
    /// `declarationIsValid`, which is this function run on a scratch style), so
    /// a value that fails *here* came out of a `var()` substitution; the style
    /// resolver puts such a property in its `unset` state (Variables 1 §3.1)
    /// before calling this. Properties without a grammar here are applied as
    /// leniently as they always were and report `true`.
    @discardableResult
    public func apply(declaration: CSSDeclaration, to style: inout ResolvedStyle, phaseFilter: CSSPropertyPhase? = nil) -> Bool {
        // CSS Logical 1 §4: in `horizontal-tb` / `ltr` a logical longhand *is*
        // its physical counterpart, so resolve the alias once and let the
        // physical case do the work (`phase(for:)` maps the same way).
        let property = Self.logicalToPhysical[declaration.property] ?? declaration.property
        // Style perf fix (value traits, 2026-09-29): trim only a value whose ends
        // may be white space (the parser hands over trimmed values).
        var value = CSSValueTraits.legacy || declaration.traits.contains(.mayNeedTrim)
            ? declaration.value.trimmingCharacters(in: .whitespacesAndNewlines) : declaration.value
        // Values 4 App. C / Color 4 App. B in a quirks-mode document.
        if Self.documentQuirksMode,
           let quirky = Self.applyingValueQuirks(property: declaration.property, value: value) {
            value = quirky
        }

        // When a phase filter is active, skip properties that don't belong to the requested phase.
        if let filter = phaseFilter, Self.phase(for: property) != filter {
            return true
        }

        return applyProperty(property, value, to: &style)
    }

    /// The property switch behind `apply`. Every case with a grammar parses
    /// its whole value first and returns `false` before touching `style` when
    /// it does not match; the rest fall through to `return true`.
    private func applyProperty(_ property: String, _ value: String, to style: inout ResolvedStyle) -> Bool {
        switch property {
        case "display":
            // Display 3 §2: the one- and two-keyword grammar, mapped to the legacy value; an unknown value is invalid
            // and dropped (it used to become `block`).
            guard let (display, keyword) = Self.parseDisplayValue(value) else { return false }
            style.display = display
            // `-webkit-box` is a *different* display type in WebKit, not an alias: `getComputedStyle` keeps reporting
            // it. Normalising it to `.flex` for layout is right; reporting `flex` is not (a product site's nine
            // `p.media-gallery-longnote`).
            style.computedDisplay = keyword
        case "color":
            // Color 4 §6.3: `color: currentColor` is `color: inherit`.
            if Self.isCurrentColorKeyword(value) { style.color = nil; return true }
            guard let c = parseColor(value) else { return false }
            style.color = c
        case "background-color":
            if Self.isCurrentColorKeyword(value) {
                style.setBackgroundCurrentColor()
                return true
            }
            guard let c = parseColor(value) else { return false }
            style.backgroundColor = c
        case "background-image":
            style.backgroundImageLayers = parseBackgroundImageList(value)
        case "background":
            // Shorthand: it resets **every** longhand it owns, then each
            // comma-separated layer is parsed on its own. Only the final layer
            // may carry the `background-color` (CSS Backgrounds §2.11).
            guard backgroundShorthandIsValid(value) else { return false }
            style.backgroundColor = nil
            style.resetBackgroundLayers()
            applyBackgroundShorthand(value, to: &style)
        case "background-size":
            style.backgroundSizes = CSSValueParser.splitTopLevelCommaList(value).map { parseBackgroundSize($0) }
        case "background-repeat":
            style.backgroundRepeats = CSSValueParser.splitTopLevelCommaList(value).map { parseBackgroundRepeat($0) }
        case "background-position":
            style.backgroundPositions = CSSValueParser.splitTopLevelCommaList(value).map { parseBackgroundPosition($0) }
        case "background-origin":
            style.backgroundOrigins = CSSValueParser.splitTopLevelCommaList(value)
                .map { Self.parseBackgroundBox($0) ?? .paddingBox }
        case "background-clip", "-webkit-background-clip":
            style.backgroundClips = CSSValueParser.splitTopLevelCommaList(value)
                .map { Self.parseBackgroundBox($0) ?? .borderBox }
        case "-webkit-text-fill-color", "-webkit-text-stroke-color", "-webkit-text-stroke-width", "-webkit-text-stroke":
            return applyTextFillStroke(property, value, to: &style)
        case "background-attachment":
            // Backgrounds 3 §2.6.
            var list: [CSSBackgroundAttachment] = []
            for part in CSSValueParser.splitTopLevelCommaList(value) {
                switch part.lowercased() {
                case "scroll": list.append(.scroll)
                case "fixed": list.append(.fixed)
                case "local": list.append(.local)
                default: return false
                }
            }
            style.backgroundAttachments = list
        case "background-blend-mode":
            // Compositing 1 §7: the separable and non-separable `<blend-mode>` keywords, one per layer.
            let list = CSSValueParser.splitTopLevelCommaList(value).map { $0.lowercased() }
            guard !list.isEmpty, list.allSatisfy({ $0 == "normal" || CSSBlendMode.backgroundBlendMode($0) != nil })
            else { return false }
            style.backgroundBlendModes = list
        case "font-size":
            guard let s = parseFontSize(value) else { return false }
            style.fontSize = s
            style.fontSizeKeyword = Self.fontSizeKind(value)
        case "font-weight":
            // `normal | bold | <number [1,1000]>` keep their exact value (350 used to compute to 400); `bolder`/
            // `lighter` are resolved by the cascade before they get here.
            guard let n = Self.parseFontWeightNumber(value) else { return false }
            style.fontWeight = ResolvedStyle.fontWeight(fromCSSNumber: n)
            style.fontWeightNumber = Int16(n)
        case "font-stretch":
            guard let pct = ResolvedStyle.parseFontStretch(value) else { return false }
            style.fontStretch = pct
        case "font-synthesis":
            guard let bits = ResolvedStyle.parseFontSynthesis(value) else { return false }
            style.fontSynthesis = bits
        case "font-family":
            style.fontFamily = value
        case "font-style":
            style.fontStyle = value.lowercased()
        case "font":
            parseFontShorthand(value, style: &style)
        case "text-align":
            style.textAlign = parseTextAlign(value)
            // `start`/`end` resolve against `direction` at layout time and stay flow-relative in the computed value.
            switch value.lowercased() {
            case "start": style.textAlignLogical = .start
            case "end": style.textAlignLogical = .end
            default: style.textAlignLogical = nil
            }
            // sheet: `-webkit-center` lays out as `center` and keeps its own computed value.
            style.textAlignWebkitCenter = value.lowercased() == "-webkit-center"
        case "text-align-last":
            // Text 3 §6.3.
            switch value.lowercased() {
            case "auto": style.textAlignLast = nil
            case "start": style.textAlignLast = .start
            case "end": style.textAlignLast = .end
            case "left": style.textAlignLast = .left
            case "right": style.textAlignLast = .right
            case "center": style.textAlignLast = .center
            case "justify": style.textAlignLast = .justify
            default: return false
            }
            style.textAlignLastSpecified = true
        case "direction":
            // Writing Modes 3 §2.1.
            switch value.lowercased() {
            case "ltr": style.direction = .ltr
            case "rtl": style.direction = .rtl
            default: return false
            }
        case "unicode-bidi":
            switch value.lowercased() {
            case "normal": style.unicodeBidi = .normal
            case "embed": style.unicodeBidi = .embed
            case "isolate", "-webkit-isolate": style.unicodeBidi = .isolate
            case "bidi-override": style.unicodeBidi = .bidiOverride
            case "isolate-override", "-webkit-isolate-override": style.unicodeBidi = .isolateOverride
            case "plaintext", "-webkit-plaintext": style.unicodeBidi = .plaintext
            default: return false
            }
        case "tab-size", "-moz-tab-size":
            // Text 3 §4.2: `<number> | <length>`, non-negative.
            let v = value.lowercased()
            if let n = Double(v), n >= 0 {
                style.tabSize = CGFloat(n)
                style.tabSizeIsLength = false
            } else if let len = parseStrictLength(v, allowNegative: false), len >= 0 {
                style.tabSize = len
                style.tabSizeIsLength = true
            } else {
                return false
            }
        case "line-break", "-webkit-line-break":
            switch value.lowercased() {
            case "auto": style.lineBreak = .auto
            case "loose": style.lineBreak = .loose
            case "normal": style.lineBreak = .normal
            case "strict": style.lineBreak = .strict
            case "anywhere": style.lineBreak = .anywhere
            default: return false
            }
        // Fonts 4 §2.6, §6.4-§6.11, §7.2 (Style/CSSFontFeatures.swift).
        case "font-kerning", "-webkit-font-kerning", "font-variant-caps", "font-variant-ligatures",
             "-webkit-font-variant-ligatures", "font-variant-numeric", "font-feature-settings",
             "-webkit-font-feature-settings", "font-size-adjust", "font-variant":
            return Self.applyFontFeatureProperty(property, value, to: &style)
        case "ruby-position", "-webkit-ruby-position":   // Ruby 1 §3.1
            switch value.lowercased().trimmingCharacters(in: .whitespaces) {
            case "under", "after": style.rubyPositionUnder = true
            case "over", "before", "alternate", "alternate over", "over alternate",
                 "inter-character": style.rubyPositionUnder = false
            case "alternate under", "under alternate": style.rubyPositionUnder = true
            default: return false
            }
        case "hyphens", "-webkit-hyphens":
            switch value.lowercased() {
            case "none": style.hyphens = CSSHyphens.none
            case "manual": style.hyphens = .manual
            case "auto": style.hyphens = .auto
            default: return false
            }
        case "text-transform":
            style.textTransform = parseTextTransform(value)
        // Text Decoration 3/4. The shorthand resets every longhand it owns (line, style, colour, thickness); the
        // longhands touch only their own part. An invalid value writes nothing.
        case "text-decoration", "-webkit-text-decoration":
            guard let d = parseTextDecorationShorthand(value) else { return false }
            style.textDecoration = d
        case "text-decoration-line", "-webkit-text-decoration-line":
            guard let d = Self.parseTextDecorationLine(value) else { return false }
            style.textDecoration.underline = d.underline
            style.textDecoration.overline = d.overline
            style.textDecoration.lineThrough = d.lineThrough
            style.textDecoration.blink = d.blink
        case "text-decoration-style", "-webkit-text-decoration-style":
            guard let s = Self.parseTextDecorationStyle(value) else { return false }
            style.textDecoration.style = s
        case "text-decoration-color", "-webkit-text-decoration-color":
            if Self.isCurrentColorKeyword(value) { style.textDecoration.color = nil; return true }
            guard let c = parseColor(value) else { return false }
            style.textDecoration.color = c
        case "text-decoration-thickness":
            guard let t = parseTextDecorationLength(value, allowFromFont: true) else { return false }
            style.textDecoration.thickness = t
        case "text-underline-offset":
            guard let o = parseTextDecorationLength(value, allowFromFont: false) else { return false }
            style.textUnderlineOffset = o
        case "text-underline-position", "-webkit-text-underline-position":
            switch value.lowercased() {
            case "auto": style.textUnderlinePosition = .auto
            case "from-font": style.textUnderlinePosition = .fromFont
            case "under", "under left", "under right", "left under", "right under": style.textUnderlinePosition = .under
            case "left", "right": style.textUnderlinePosition = .auto
            default: return false
            }
        case "text-decoration-skip-ink":
            switch value.lowercased() {
            case "auto", "all": style.textDecorationSkipInk = true
            case "none": style.textDecorationSkipInk = false
            default: return false
            }
        case "text-shadow":
            guard let shadows = parseTextShadowList(value) else { return false }
            style.textShadows = shadows
        case "text-overflow":
            style.textOverflowEllipsis = value.lowercased().contains("ellipsis")
        case "line-height":
            return parseLineHeightValue(value, style: &style)
        case "letter-spacing", "word-spacing":
            // `normal | <length>` (Text 3 §8); `normal` is 0 extra `normal` is a value of its own, not "inherit" — it
            // computes to 0 (`letter-spacing` serialises it back as `normal`, `word-spacing` as `0px`); `nil` stays
            // "not declared here", which the inheritance pass fills from the parent.
            let spacing: CGFloat?
            if value.lowercased() == "normal" {
                spacing = 0
            } else {
                guard let v = parseStrictLength(value, allowNegative: true) else { return false }
                spacing = v
            }
            if property == "letter-spacing" { style.letterSpacing = spacing } else { style.wordSpacing = spacing }
        case "line-clamp", "-webkit-line-clamp":
            if let lines = Int(value), lines > 0 {
                style.lineClamp = lines
            } else {
                style.lineClamp = nil
            }
        case "white-space":
            style.whiteSpace = parseWhiteSpace(value)
            style.textWrapMode = nil   // the shorthand sets text-wrap-mode too (CSS Text 4 §3)
        case "text-wrap-mode", "text-wrap":
            // `text-wrap: [wrap | nowrap] || [auto | balance | stable | pretty]`: an omitted mode
            // is `wrap` (shorthand reset); only the mode affects layout (style is not modelled).
            let v = value.lowercased()
            if v == "inherit" || v == "unset" { style.textWrapMode = nil; break }
            let words = v.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
            style.textWrapMode = words.contains("nowrap") ? .nowrap : .wrap
        case "opacity":
            // CSS Color 4 §4.1 — `<alpha-value>` is a number *or* a percentage.
            // `Double("50%")` is nil, so `opacity: 50%` used to stay fully opaque.
            guard let alpha = parseAlphaValue(value) else { return false }
            style.opacity = alpha
        case "overflow":
            let parts = value.lowercased()
                .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
                .map(String.init)
            style.overflow = parseOverflow(value)
            if parts.count >= 2 {
                style.overflowX = parseOverflow(parts[0])
                style.overflowY = parseOverflow(parts[1])
            } else {
                style.overflowX = nil
                style.overflowY = nil
            }
        case "overflow-x":
            style.overflowX = parseOverflow(value)
        case "overflow-y":
            style.overflowY = parseOverflow(value)
        case "visibility":
            style.visibility = parseVisibility(value)
            style.visibilitySpecified = true
        case "pointer-events":
            style.pointerEvents = parsePointerEvents(value)

        // Padding / margin. Each 1-4 value shorthand is parsed **whole** before
        // anything is written (Syntax 3 §5.4.4: an invalid declaration changes
        // nothing). Percentages — and `calc()`s that still contain one — are
        // kept as percentages: §8.3/§8.4 resolve all four sides against the
        // containing block's *width*, which only layout knows. Padding may not
        // be negative (Box 3 §5.2); margins may.
        case "padding":
            guard let sides = Self.expandBoxSides(Self.splitTopLevelComponents(value)),
                  let t = parseBoxEdge(sides.top, allowNegative: false),
                  let r = parseBoxEdge(sides.right, allowNegative: false),
                  let b = parseBoxEdge(sides.bottom, allowNegative: false),
                  let l = parseBoxEdge(sides.left, allowNegative: false) else { return false }
            setPadding(t, edge: .top, style: &style)
            setPadding(r, edge: .right, style: &style)
            setPadding(b, edge: .bottom, style: &style)
            setPadding(l, edge: .left, style: &style)
        case "padding-top", "padding-right", "padding-bottom", "padding-left":
            guard let e = parseBoxEdge(value, allowNegative: false) else { return false }
            setPadding(e, edge: Self.edge(ofLonghand: property), style: &style)

        case "margin":
            // The `auto` flags are read off the *slots*, not off the surviving
            // lengths: `margin: 0 auto 6px auto` is four components, so the two
            // `auto`s are the inline sides and 6px is `margin-bottom`.
            guard let sides = Self.expandBoxSides(Self.splitTopLevelComponents(value)),
                  let t = parseMarginEdge(sides.top), let r = parseMarginEdge(sides.right),
                  let b = parseMarginEdge(sides.bottom), let l = parseMarginEdge(sides.left) else { return false }
            setMargin(t, edge: .top, style: &style)
            setMargin(r, edge: .right, style: &style)
            setMargin(b, edge: .bottom, style: &style)
            setMargin(l, edge: .left, style: &style)
            // Per side: `margin: 0 auto 0 10px` has one auto margin, which absorbs all the free space (§10.3.3).
            style.marginAutoTop = Self.isAutoKeyword(sides.top)
            style.marginAutoRight = Self.isAutoKeyword(sides.right)
            style.marginAutoBottom = Self.isAutoKeyword(sides.bottom)
            style.marginAutoLeft = Self.isAutoKeyword(sides.left)
        case "margin-top", "margin-right", "margin-bottom", "margin-left":
            // `auto` has no length of its own (0 here; the used value is
            // layout's); a length on the same side cancels an earlier `auto`.
            guard let e = parseMarginEdge(value) else { return false }
            let edge = Self.edge(ofLonghand: property)
            setMargin(e, edge: edge, style: &style)
            let isAuto = Self.isAutoKeyword(value)
            switch edge {
            case .top: style.marginAutoTop = isAuto
            case .right: style.marginAutoRight = isAuto
            case .bottom: style.marginAutoBottom = isAuto
            case .left: style.marginAutoLeft = isAuto
            }

        // Dimensions (CSS 2.2 §10.2, Sizing 3 §5.1): `<length-percentage [0,∞]>`
        // or a sizing keyword; `auto` for width/height/min-*, `none` for max-*.
        case "width":
            return applySize(value, Self.widthSlots, style: &style)
        case "height":
            return applySize(value, Self.heightSlots, style: &style)
        case "min-width":
            return applySize(value, Self.minWidthSlots, style: &style)
        case "max-width":
            return applySize(value, Self.maxWidthSlots, style: &style)
        case "min-height":
            return applySize(value, Self.minHeightSlots, style: &style)
        case "max-height":
            return applySize(value, Self.maxHeightSlots, style: &style)
        case "aspect-ratio":
            // Sizing 4 §5.1: `auto || <ratio>`. `auto 2/1` keeps the ratio *and* the auto flag: a box with a natural
            // ratio uses that one, anything else the given one.
            guard let parsed = parseAspectRatioValue(value) else { return false }
            style.aspectRatio = parsed.ratio
            style.aspectRatioAuto = parsed.auto

        // Border
        case "border":
            guard let b = parseBorderShorthand(value) else { return false }
            style.border = b
        case "border-width":
            return parseBorderWidthShorthand(value, style: &style)
        case "border-color":
            return parseBorderColorShorthand(value, style: &style)
        case "border-style":
            return parseBorderStyleShorthand(value, style: &style)
        case "border-radius":
            parseBorderRadiusShorthand(value, style: &style)
        case "border-top-left-radius":
            guard let (h, v) = parseCornerRadius(value) else { return false }
            style.borderRadius.setCorner(0, horizontal: h, vertical: v)
        case "border-top-right-radius":
            guard let (h, v) = parseCornerRadius(value) else { return false }
            style.borderRadius.setCorner(1, horizontal: h, vertical: v)
        case "border-bottom-left-radius":
            guard let (h, v) = parseCornerRadius(value) else { return false }
            style.borderRadius.setCorner(3, horizontal: h, vertical: v)
        case "border-bottom-right-radius":
            guard let (h, v) = parseCornerRadius(value) else { return false }
            style.borderRadius.setCorner(2, horizontal: h, vertical: v)
        case "border-top", "border-bottom", "border-left", "border-right":
            guard let b = parseBorderShorthand(value) else { return false }
            let side = String(property.dropFirst(7))   // "top" / "right" / …
            switch side {
            case "top":
                style.border.specifiedTopWidth = b.specifiedWidth; style.border.topColor = b.color; style.border.topStyle = b.style
            case "bottom":
                style.border.specifiedBottomWidth = b.specifiedWidth; style.border.bottomColor = b.color; style.border.bottomStyle = b.style
            case "left":
                style.border.specifiedLeftWidth = b.specifiedWidth; style.border.leftColor = b.color; style.border.leftStyle = b.style
            default:
                style.border.specifiedRightWidth = b.specifiedWidth; style.border.rightColor = b.color; style.border.rightStyle = b.style
            }
            // An omitted colour (or `currentColor`) is `currentColor`.
            if b.colorIsCurrentColor {
                style.border.setCurrentColor(side: side, provisional: style.color ?? .black)
            }
        case "border-top-width":
            guard let v = parseLineWidth(value) else { return false }
            style.border.specifiedTopWidth = v
        case "border-right-width":
            guard let v = parseLineWidth(value) else { return false }
            style.border.specifiedRightWidth = v
        case "border-bottom-width":
            guard let v = parseLineWidth(value) else { return false }
            style.border.specifiedBottomWidth = v
        case "border-left-width":
            guard let v = parseLineWidth(value) else { return false }
            style.border.specifiedLeftWidth = v
        case "border-top-style", "border-right-style", "border-bottom-style", "border-left-style":
            let lower = value.lowercased()
            guard Self.borderStyleKeywords.contains(lower) else { return false }
            switch Self.edge(ofLonghand: String(property.dropLast(6))) {
            case .top: style.border.topStyle = lower
            case .right: style.border.rightStyle = lower
            case .bottom: style.border.bottomStyle = lower
            case .left: style.border.leftStyle = lower
            }

        // Flex
        case "flex-direction", "-webkit-flex-direction", "-webkit-box-orient":
            style.flexDirection = parseFlexDirection(value)
        case "flex-wrap", "-webkit-flex-wrap":
            style.flexWrap = parseFlexWrap(value)
        case "justify-content", "-webkit-justify-content", "-webkit-box-pack":
            style.justifyContent = parseJustifyContent(value)
        case "align-items", "-webkit-align-items", "-webkit-box-align":
            style.alignItems = parseAlignItems(value)
            Self.noteAlignSafety(value, .alignItems, &style)
        case "align-self", "-webkit-align-self":
            style.alignSelf = parseAlignSelf(value)
            Self.noteAlignSafety(value, .alignSelf, &style)
        case "align-content", "-webkit-align-content":
            style.alignContent = parseAlignContent(value)
        case "flex-grow", "-webkit-flex-grow", "-webkit-box-flex":
            if let v = Double(value) { style.flexGrow = CGFloat(v) }
        case "flex-shrink", "-webkit-flex-shrink":
            if let v = Double(value) { style.flexShrink = CGFloat(v) }
        case "flex-basis", "-webkit-flex-basis":
            style.flexBasis = parseFlexBasis(value)
        case "order", "-webkit-order", "-webkit-box-ordinal-group":
            guard let n = Self.parseIntegerValue(value) else { return false }
            style.order = n
        case "gap":
            return parseGap(value, style: &style)
        case "row-gap", "column-gap":
            // Each longhand sets its own axis only.
            guard let v = parseGapValue(value) else { return false }
            if property == "row-gap" {
                style.rowGap = v.px; style.rowGapPercent = v.percent
            } else {
                style.columnGap = v.px; style.columnGapPercent = v.percent
            }
        case "flex", "-webkit-flex":
            parseFlexShorthand(value, style: &style)
        case "flex-flow", "-webkit-flex-flow":
            parseFlexFlow(value, style: &style)

        // Position
        case "position":
            style.position = parsePosition(value)
        case "top", "right", "bottom", "left":
            return applyInsetEdge(value, edge: Self.edge(ofLonghand: property), style: &style)
        case "z-index":
            let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if v.lowercased() == "auto" { style.zIndex = nil; break }
            guard let n = Self.parseIntegerValue(v) else { return false }
            style.zIndex = n
        case "isolation":
            style.isolationIsolate = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "isolate"
        case "mix-blend-mode":
            let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            style.mixBlendMode = (v == "normal" || v.isEmpty) ? nil : v
        case "will-change":
            // Only the properties that would themselves establish a stacking
            // context do so when named in `will-change` (CSS Will Change §3).
            let names = value.lowercased().split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let triggers: Set<String> = [
                "transform", "opacity", "filter", "perspective", "backdrop-filter",
                "mix-blend-mode", "isolation", "mask", "mask-image", "clip-path",
                "position", "z-index", "contain", "translate", "rotate", "scale"
            ]
            style.willChangeStackingContext = names.contains { triggers.contains($0) }
            // the subset whose non-initial value makes a containing block for abspos and fixed descendants.
            let cbTriggers: Set<String> = [
                "transform", "perspective", "filter", "backdrop-filter", "translate",
                "rotate", "scale", "contain", "offset-path"
            ]
            style.willChangeContainingBlock = names.contains { cbTriggers.contains($0) }
        case "transform":
            // the ordered function list (Style/CSSTransform.swift).
            return applyTransformProperty(property, value, to: &style)
        case "translate", "rotate", "scale", "perspective", "-webkit-perspective",
             "perspective-origin", "-webkit-perspective-origin", "transform-style",
             "-webkit-transform-style", "backface-visibility", "-webkit-backface-visibility",
             "transform-box":
            return applyTransformProperty(property, value, to: &style)

        // List Lists 3 §3: the three longhands and the shorthand, which resets whatever it omits (`list-style: inside`
        // is `disc`, not the earlier `decimal`).
        case "list-style-type":
            guard let type = Self.parseListStyleType(value) else { return false }
            style.listStyleType = type
        case "list-style-position":
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "inside": style.listStylePosition = .inside
            case "outside": style.listStylePosition = .outside
            default: return false
            }
        case "list-style-image":
            guard let image = Self.parseListStyleImage(value) else { return false }
            style.listStyleImage = image
        case "list-style":
            guard let parsed = Self.parseListStyleShorthand(value) else { return false }
            style.listStyleType = parsed.type
            style.listStylePosition = parsed.position
            style.listStyleImage = parsed.image
        case "object-fit":
            style.objectFit = parseObjectFit(value)
        case "image-rendering":
            // Images 3 §6.1 (+ WebKit's `-webkit-optimize-contrast` = crisp-edges).
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "auto": style.imageRenderingValue = .auto
            case "smooth": style.imageRenderingValue = .smooth
            case "high-quality": style.imageRenderingValue = .highQuality
            case "pixelated": style.imageRenderingValue = .pixelated
            case "crisp-edges", "-webkit-crisp-edges", "-webkit-optimize-contrast", "optimizespeed":
                style.imageRenderingValue = .crispEdges
            case "optimizequality": style.imageRenderingValue = .smooth
            default: return false
            }
        case "object-position":
            style.objectPosition = parseBackgroundPosition(value)

        // Scroll Snap
        case "scroll-snap-type":
            style.scrollSnapType = parseScrollSnapType(value)
        case "scroll-snap-align":
            style.scrollSnapAlign = parseScrollSnapAlign(value)
            let words = value.lowercased().split(whereSeparator: \.isWhitespace)
            style.scrollSnapAlignInline = words.count > 1 ? parseScrollSnapAlign(String(words[1])) : style.scrollSnapAlign
        case "scroll-snap-stop":
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "always": style.scrollSnapStopAlways = true
            case "normal": style.scrollSnapStopAlways = false
            default: return false
            }
        // Scroll Snap 1 §5–6: `scroll-margin` (lengths) / `scroll-padding` (`auto | <length-percentage>`).
        // Logical sides map to physical ones for horizontal-tb, ltr.
        case "scroll-margin", "scroll-padding", "scroll-margin-block", "scroll-margin-inline",
             "scroll-padding-block", "scroll-padding-inline":
            let padding = property.hasPrefix("scroll-padding")
            let parts = value.split(whereSeparator: \.isWhitespace).map(String.init)
            var sides: [(CGFloat, Bool)] = []
            for part in parts {
                guard let v = parseScrollSpacingValue(part, padding: padding) else { return false }
                sides.append(v)
            }
            var spacing = padding ? style.scrollPadding : style.scrollMargin
            if property.hasSuffix("-block") {
                guard (1...2).contains(sides.count) else { return false }
                spacing.set(0, sides[0]); spacing.set(2, sides.count > 1 ? sides[1] : sides[0])
            } else if property.hasSuffix("-inline") {
                guard (1...2).contains(sides.count) else { return false }
                spacing.set(3, sides[0]); spacing.set(1, sides.count > 1 ? sides[1] : sides[0])
            } else {
                guard (1...4).contains(sides.count) else { return false }
                let t = sides[0], r = sides.count > 1 ? sides[1] : t, b = sides.count > 2 ? sides[2] : t, l = sides.count > 3 ? sides[3] : r
                spacing.set(0, t); spacing.set(1, r); spacing.set(2, b); spacing.set(3, l)
            }
            if padding { style.scrollPadding = spacing } else { style.scrollMargin = spacing }
        case "scroll-margin-top", "scroll-margin-right", "scroll-margin-bottom", "scroll-margin-left",
             "scroll-margin-block-start", "scroll-margin-block-end", "scroll-margin-inline-start", "scroll-margin-inline-end",
             "scroll-padding-top", "scroll-padding-right", "scroll-padding-bottom", "scroll-padding-left",
             "scroll-padding-block-start", "scroll-padding-block-end", "scroll-padding-inline-start", "scroll-padding-inline-end":
            let padding = property.hasPrefix("scroll-padding")
            guard let v = parseScrollSpacingValue(value.trimmingCharacters(in: .whitespacesAndNewlines), padding: padding) else { return false }
            let side: Int
            if property.hasSuffix("-top") || property.hasSuffix("-block-start") { side = 0 }
            else if property.hasSuffix("-right") || property.hasSuffix("-inline-end") { side = 1 }
            else if property.hasSuffix("-bottom") || property.hasSuffix("-block-end") { side = 2 }
            else { side = 3 }
            if padding { style.scrollPadding.set(side, v) } else { style.scrollMargin.set(side, v) }
        case "touch-action":
            var t: CSSTouchAction = []
            for word in value.lowercased().split(whereSeparator: \.isWhitespace) {
                switch word {
                case "auto": t = .auto
                case "none": t = .none
                case "manipulation": t = .manipulation
                case "pan-x", "pan-left", "pan-right": t.insert(.panX)
                case "pan-y", "pan-up", "pan-down": t.insert(.panY)
                case "pinch-zoom": t.insert(.pinchZoom)
                default: return false
                }
            }
            style.touchAction = t

        // Box Shadow
        case "box-shadow", "-webkit-box-shadow", "-moz-box-shadow":
            style.boxShadows = parseBoxShadowList(value)
            style.boxShadow = style.boxShadows.first

        // Transition
        case "transition", "-webkit-transition", "-moz-transition", "-o-transition":
            let list = parseTransitionList(value)
            style.transitions = list
            style.transition = list.first
        case "transition-property":
            let props = value.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let template = style.transitions.first ?? style.transition ?? CSSTransition()
            style.transitions = props.enumerated().map { idx, prop in
                var t = idx < style.transitions.count ? style.transitions[idx] : template
                t.property = prop
                return t
            }
            style.transition = style.transitions.first
        case "transition-duration":
            let durations = value.lowercased().split(separator: ",").map { parseTimeDuration(String($0)) }
            if style.transitions.isEmpty { style.transitions = [style.transition ?? CSSTransition()] }
            for i in style.transitions.indices where !durations.isEmpty {
                style.transitions[i].duration = durations[i % durations.count]
            }
            style.transition = style.transitions.first
        case "transition-timing-function":
            let fns = splitFunctionArguments(value.lowercased()).map { parseTimingFunction($0) }
            if style.transitions.isEmpty { style.transitions = [style.transition ?? CSSTransition()] }
            for i in style.transitions.indices where !fns.isEmpty {
                style.transitions[i].timingFunction = fns[i % fns.count]
            }
            style.transition = style.transitions.first
        case "transition-delay":
            let delays = value.lowercased().split(separator: ",").map { parseTimeDuration(String($0)) }
            if style.transitions.isEmpty { style.transitions = [style.transition ?? CSSTransition()] }
            for i in style.transitions.indices where !delays.isEmpty {
                style.transitions[i].delay = delays[i % delays.count]
            }
            style.transition = style.transitions.first

        // Animation CSS Animations 1 §3: every `animation-*` longhand is a comma list, matched to `animation-name` by
        // index and repeated when shorter.
        case "animation", "-webkit-animation", "-moz-animation":
            style.animations = parseAnimationList(value)
        case "animation-name", "-webkit-animation-name":
            let names = CSSValueParser.splitTopLevelCommaList(value).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if names.allSatisfy({ $0.lowercased() == "none" }) {
                style.animations = []
            } else {
                let template = style.animations.last ?? CSSAnimation()
                style.animations = names.enumerated().map { idx, name in
                    var a = idx < style.animations.count ? style.animations[idx] : template
                    a.name = name
                    return a
                }
            }
        case "animation-duration", "-webkit-animation-duration":
            let v = CSSValueParser.splitTopLevelCommaList(value).map { parseTimeDuration($0) }
            setAnimationLonghand(&style, v) { $0.duration = max(0, $1) }
        case "animation-timing-function", "-webkit-animation-timing-function":
            let v = CSSValueParser.splitTopLevelCommaList(value).map { parseTimingFunction($0) }
            setAnimationLonghand(&style, v) { $0.timingFunction = $1 }
        case "animation-delay", "-webkit-animation-delay":
            let v = CSSValueParser.splitTopLevelCommaList(value).map { parseTimeDuration($0) }
            setAnimationLonghand(&style, v) { $0.delay = $1 }
        case "animation-iteration-count", "-webkit-animation-iteration-count":
            let v = CSSValueParser.splitTopLevelCommaList(value).map { parseAnimationIterationCount($0) }
            setAnimationLonghand(&style, v) { $0.iterationCount = $1 }
        case "animation-direction", "-webkit-animation-direction":
            let v = CSSValueParser.splitTopLevelCommaList(value).map { parseAnimationDirection($0) }
            setAnimationLonghand(&style, v) { $0.direction = $1 }
        case "animation-fill-mode", "-webkit-animation-fill-mode":
            let v = CSSValueParser.splitTopLevelCommaList(value).map { parseAnimationFillMode($0) }
            setAnimationLonghand(&style, v) { $0.fillMode = $1 }
        case "animation-play-state", "-webkit-animation-play-state":
            let v = CSSValueParser.splitTopLevelCommaList(value).map {
                $0.trimmingCharacters(in: .whitespaces).lowercased() == "paused"
            }
            setAnimationLonghand(&style, v) { $0.paused = $1 }

        // Clip path / mask
        case "clip-path", "-webkit-clip-path":
            style.clipPath = parseBasicShape(value)
        case "mask-image", "-webkit-mask-image", "mask", "-webkit-mask":
            style.maskImage = parseMaskSource(value)

        // Cursor
        case "cursor":
            style.cursor = parseCursor(value)

        // Overflow scrolling
        case "-webkit-overflow-scrolling":
            style.webkitOverflowScrolling = value.lowercased() == "touch" ? .touch : .auto

        // CSS Color Adjust §2.1: `color-scheme: normal | [light | dark | <custom>]+`
        // Declares which schemes the element is *willing* to render in. The canvas
        // background (UIKitRenderView.applyCanvasBackground) and the UA colours read
        // it: a page that never opts into `dark` is painted on white even when the
        // system is dark, exactly as WebKit does.
        case "color-scheme":
            let tokens = value.lowercased()
                .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
                .map(String.init)
            if tokens.contains("normal") {
                style.colorSchemeSupportsLight = false
                style.colorSchemeSupportsDark = false
            } else {
                // `only` is a modifier, not a scheme; ignore it (we never pick a
                // scheme the page did not list anyway).
                if tokens.contains("light") { style.colorSchemeSupportsLight = true }
                if tokens.contains("dark") { style.colorSchemeSupportsDark = true }
            }

        // CSS content property (used with ::before / ::after pseudo-elements)
        case "content":
            // the whole list, not only its strings.
            guard let parsed = CSSContentParser.parseContent(value) else { return false }
            style.contentItems = parsed
            style.contentValue = parseContentValue(value)
        // Lists 3 §4.1-4.3.
        case "counter-reset":
            guard let d = CSSContentParser.parseCounterDirectives(value, allowReversed: true) else { return false }
            style.counterReset = d
        case "counter-increment":
            guard let d = CSSContentParser.parseCounterDirectives(value, allowReversed: false) else { return false }
            style.counterIncrement = d
        case "counter-set":
            guard let d = CSSContentParser.parseCounterDirectives(value, allowReversed: false) else { return false }
            style.counterSet = d
        // Generated Content 3 §3.1.
        case "quotes":
            guard let q = CSSContentParser.parseQuotes(value) else { return false }
            style.quotes = q

        // Border image
        case "border-image", "-webkit-border-image":
            guard let img = parseBorderImageShorthand(value) else { return false }
            style.borderImage = img
        case "border-image-source":
            let t = value.trimmingCharacters(in: .whitespaces)
            if t.lowercased() == "none" { style.borderImage.source = nil; return true }
            guard let src = parseBorderImageSource(t) else { return false }
            style.borderImage.source = src
        case "border-image-slice":
            guard let (v, fill) = parseBorderImageValues(value, number: true, percent: true, length: false,
                                                         auto: false, fill: true) else { return false }
            style.borderImage.slice = v
            style.borderImage.fill = fill
        case "border-image-width":
            guard let (v, _) = parseBorderImageValues(value, number: true, percent: true, length: true,
                                                      auto: true, fill: false) else { return false }
            style.borderImage.width = v
        case "border-image-outset":
            guard let (v, _) = parseBorderImageValues(value, number: true, percent: false, length: true,
                                                      auto: false, fill: false) else { return false }
            style.borderImage.outset = v
        case "border-image-repeat":
            guard let (x, y) = parseBorderImageRepeat(Self.splitTopLevelComponents(value.lowercased())) else { return false }
            style.borderImage.repeatX = x
            style.borderImage.repeatY = y

        // Outline
        case "outline":
            parseOutlineShorthand(value, style: &style)
        case "outline-width":
            if let w = parseLineWidth(value) { style.outline.width = w }
        case "outline-color":
            if let c = parseColor(value) { style.outline.color = c }
        case "outline-style":
            style.outline.style = value.lowercased()
        case "outline-offset":
            if let o = parseLength(value) { style.outline.offset = o }

        // Vertical align
        case "vertical-align":
            // CSS 2.2 §10.8.1: a keyword, or a <length> / <percentage> that raises the box from the baseline.
            let va = value.trimmingCharacters(in: .whitespaces).lowercased()
            style.verticalAlignLength = nil
            style.verticalAlignPercent = nil
            style.verticalAlign = parseVerticalAlign(va)
            if !Self.verticalAlignKeywords.contains(va) {
                if let pct = parsePercentage(va) {
                    style.verticalAlignPercent = pct
                } else if let len = parseLength(va) {
                    style.verticalAlignLength = len
                }
            }

        // Box sizing
        case "box-sizing", "-webkit-box-sizing", "-moz-box-sizing":
            switch value.lowercased() {
            case "border-box":
                style.boxSizing = .borderBox
            case "content-box":
                style.boxSizing = .contentBox
            default:
                break
            }

        // SVG fill color
        case "fill":
            if value.lowercased() == "none" {
                style.fill = .clear
                style.fillCurrentColor = false
            } else if Self.isCurrentColorKeyword(value) {
                style.fill = nil
                style.fillCurrentColor = true
            } else if let c = parseColor(value) {
                style.fill = c
                style.fillCurrentColor = false
            }

        // SVG stroke paint / width from CSS (was ignored: `.icon { stroke: purple }` drew nothing).
        // `HYDRADOM_SVG_CSS_STROKE_LEGACY=1` = ignored again.
        case "stroke" where !SVGCSSStroke.legacy:
            if value.lowercased() == "none" {
                style.stroke = .clear
                style.strokeCurrentColor = false
            } else if Self.isCurrentColorKeyword(value) {
                style.stroke = nil
                style.strokeCurrentColor = true
            } else if let c = parseColor(value) {
                style.stroke = c
                style.strokeCurrentColor = false
            } else {
                return false
            }
        case "stroke-width" where !SVGCSSStroke.legacy:
            guard let w = parseLength(value), w >= 0 else { return false }
            style.strokeWidthCSS = w

        // Word break
        case "word-break":
            style.wordBreak = parseWordBreak(value)
        case "overflow-wrap":
            style.overflowWrap = Self.parseOverflowWrap(value)

        // Tap highlight (parse and acknowledge — no visual effect in native renderer)
        case "-webkit-tap-highlight-color":
            break

        // CSS filter
        case "filter", "-webkit-filter":
            style.filter = parseFilter(value)
            style.dropShadows = parseDropShadows(value)
            style.filterIsSet = Self.isNonNoneFunctionList(value)

        // User-select
        case "user-select", "-webkit-user-select", "-moz-user-select", "-ms-user-select":
            switch value.lowercased().trimmingCharacters(in: .whitespaces) {
            case "none": style.userSelect = .none
            case "text": style.userSelect = .text
            case "all": style.userSelect = .all
            case "auto": style.userSelect = .auto
            default: break
            }

        // CSS UI 4 §7.2: `none` turns the control's native look off; every other keyword is `auto`-like.
        case "appearance", "-webkit-appearance":
            let v = value.lowercased().trimmingCharacters(in: .whitespaces)
            guard !v.isEmpty else { return false }
            style.appearanceNone = v == "none"

        // -webkit-transform (alias to transform)
        case "-webkit-transform":
            return applyTransformProperty(property, value, to: &style)

        // Transform origin
        case "transform-origin", "-webkit-transform-origin":
            return applyTransformProperty(property, value, to: &style)

        // Per-side border-color
        case "border-top-color", "border-right-color", "border-bottom-color", "border-left-color":
            let side = String(property.dropFirst(7).dropLast(6))   // "top" / "right" / …
            if Self.isCurrentColorKeyword(value) {
                style.border.setCurrentColor(side: side, provisional: style.color ?? .black)
                return true
            }
            guard let c = parseColor(value) else { return false }
            switch side {
            case "top": style.border.topColor = c
            case "right": style.border.rightColor = c
            case "bottom": style.border.bottomColor = c
            default: style.border.leftColor = c
            }

        // Float
        case "float":
            switch value.lowercased().trimmingCharacters(in: .whitespaces) {
            case "left": style.cssFloat = .left
            case "right": style.cssFloat = .right
            case "none": style.cssFloat = .none
            default: break
            }

        // CSS 2.2 §9.5.2 `clear` (+ the Logical 1 `inline-start`/`inline-end`
        // spellings). An unknown keyword is invalid and leaves the cascade alone.
        case "clear":
            guard let c = CSSClear.parse(value) else { return false }
            style.clear = c

        // Backdrop filter
        case "backdrop-filter", "-webkit-backdrop-filter":
            style.backdropFilter = parseFilter(value)

        // Font smoothing (acknowledged — native rendering handles this automatically)
        case "-webkit-font-smoothing", "-moz-osx-font-smoothing":
            break

        // Text rendering hint (acknowledged — native rendering handles this)
        case "text-rendering":
            return Self.applyFontFeatureProperty(property, value, to: &style)

        // CSS Containment 2 §2 — `none | strict | content | [size | inline-size] || layout || style || paint`.
        case "contain":
            guard let c = Self.parseContain(value) else { return false }
            style.contain = c
        // CSS Containment 3 §3: the query container of `@container` rules (`Style/CSSContainerQueries.swift`).
        case "container-type":
            guard let t = Self.parseContainerType(value) else { return false }
            style.containerType = t
        case "container-name":
            guard let n = Self.parseContainerNames(value) else { return false }
            style.containerNames = n
        case "container":
            // `<'container-name'> [ / <'container-type'> ]?`
            let parts = value.split(separator: "/", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let n = Self.parseContainerNames(parts[0]) else { return false }
            let t = parts.count > 1 ? Self.parseContainerType(parts[1]) : 0
            guard let t else { return false }
            style.containerNames = n
            style.containerType = t
        case "content-visibility":
            switch value.lowercased() {
            case "visible": style.contentVisibility = 0
            case "hidden": style.contentVisibility = 1
            case "auto": style.contentVisibility = 2
            default: return false
            }

        // Forced color adjust (acknowledged — no visual effect in native renderer)
        case "forced-color-adjust":
            break

        // Logical inset longhands (Logical 1 §4.3). Writing mode is horizontal-tb; the inline ones map by `direction`
        // through `applyLogicalInlineInset`. Apple uses `inset-inline-start/end: 0` for the footer accordion lists and
        // the nav flyout; without these the boxes fell back to their static position.
        case "inset-block-start":
            return applyInsetEdge(value, edge: .top, style: &style)
        case "inset-block-end":
            return applyInsetEdge(value, edge: .bottom, style: &style)
        case "inset-inline-start", "-webkit-inset-start":
            guard let inset = parseInset(value) else { return false }
            applyLogicalInlineInset(inset, end: false, style: &style)
        case "inset-inline-end", "-webkit-inset-end":
            guard let inset = parseInset(value) else { return false }
            applyLogicalInlineInset(inset, end: true, style: &style)
        case "inset-block", "inset-inline":
            // One value sets both sides of the axis, two set start then end.
            let parts = Self.splitTopLevelComponents(value)
            guard (1...2).contains(parts.count),
                  let start = parseInset(parts[0]),
                  let end = parseInset(parts.count == 2 ? parts[1] : parts[0]) else { return false }
            if property == "inset-block" {
                setInset(start, edge: .top, style: &style)
                setInset(end, edge: .bottom, style: &style)
            } else {
                applyLogicalInlineInset(start, end: false, style: &style)
                applyLogicalInlineInset(end, end: true, style: &style)
            }

        // Inset shorthand (top, right, bottom, left)
        case "inset":
            // Slot-preserving: `inset: 0 auto 10px auto` must still put 10px on
            // `bottom`, and each side is parsed exactly as the longhands are.
            guard let sides = Self.expandBoxSides(Self.splitTopLevelComponents(value)),
                  let t = parseInset(sides.top), let r = parseInset(sides.right),
                  let b = parseInset(sides.bottom), let l = parseInset(sides.left) else { return false }
            setInset(t, edge: .top, style: &style)
            setInset(r, edge: .right, style: &style)
            setInset(b, edge: .bottom, style: &style)
            setInset(l, edge: .left, style: &style)

        // Overscroll behavior (acknowledged — SwiftUI handles this natively)
        case "overscroll-behavior", "overscroll-behavior-x", "overscroll-behavior-y":
            break

        // Resize (acknowledged — not applicable in native mobile)
        case "resize":
            break

        // word-wrap is a legacy alias for overflow-wrap
        case "word-wrap":
            style.overflowWrap = Self.parseOverflowWrap(value)

        // the legacy `clip` (Masking 1 §6.1): `rect(<top>, <right>, <bottom>, <left>) | auto`; commas optional.
        case "clip":
            let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if v == "auto" { style.clipRect = nil; return true }
            guard let r = parseClipRect(v) else { return false }
            style.clipRect = r

        // Grid the full Grid 2 grammar (§7.2 track lists with line names / repeat / subgrid, §8.3 <grid-line>) lives in
        // `Style/CSSGridTemplate.swift`; an invalid value writes nothing.
        case "grid-template-columns", "grid-template-rows":
            return applyGridTemplateAxis(value, columns: property == "grid-template-columns", to: &style)
        case "grid-column", "grid-row", "grid-area",
             "grid-row-start", "grid-row-end", "grid-column-start", "grid-column-end":
            return applyGridPlacement(property, value, to: &style)
        case "grid":
            return applyGridShorthand(value, to: &style)

        // CSS Logical 1 §4.3/§4.5 — the two-value `margin-block` /
        // `margin-inline` / `padding-block` / `padding-inline` shorthands. One
        // value sets both sides of the axis, two set start then end. (The
        // logical *longhands* are aliased to their physical names at the top of
        // `apply`, so they don't appear here.)
        case "padding-block", "padding-inline":
            let (startProp, endProp) = property == "padding-block"
                ? ("padding-top", "padding-bottom") : ("padding-left", "padding-right")
            return applyAxisPair(value, startProperty: startProp, endProperty: endProp, style: &style)
        case "margin-block", "margin-inline":
            let (startProp, endProp) = property == "margin-block"
                ? ("margin-top", "margin-bottom") : ("margin-left", "margin-right")
            return applyAxisPair(value, startProperty: startProp, endProperty: endProp, style: &style)

        // CSS Logical 1 §4.6 — the block/inline border shorthands.
        case "border-block", "border-inline":
            let (startProp, endProp) = property == "border-block"
                ? ("border-top", "border-bottom") : ("border-left", "border-right")
            // `border-block: 1px solid red` is one value applied to both sides.
            var scratch = style
            guard applySub(startProp, value, to: &scratch),
                  applySub(endProp, value, to: &scratch) else { return false }
            style = scratch
        case "border-block-width", "border-inline-width",
             "border-block-style", "border-inline-style",
             "border-block-color", "border-inline-color":
            let axisIsBlock = property.hasPrefix("border-block")
            let suffix = String(property.dropFirst(axisIsBlock ? 13 : 14))  // "width"/"style"/"color"
            let (startProp, endProp) = axisIsBlock
                ? ("border-top-" + suffix, "border-bottom-" + suffix)
                : ("border-left-" + suffix, "border-right-" + suffix)
            return applyAxisPair(value, startProperty: startProp, endProperty: endProp, style: &style)

        // font-display (part of @font-face — no effect as a regular property)
        case "font-display":
            break

        // ===== BEGIN layout additions (grid / table / inline) =====
        case "justify-items":
            style.justifyItems = Self.parseJustifyItems(value) ?? .stretch
            Self.noteAlignSafety(value, .justifyItems, &style)
        case "justify-self":
            style.justifySelf = Self.parseJustifyItems(value) ?? .auto
            Self.noteAlignSafety(value, .justifySelf, &style)
        // Box Align 3 §5.5, §6.3: `<align> <justify>?`, the second defaulting to the first.
        case "place-content":
            guard let (a, j) = Self.splitAlignmentPair(value) else { return false }
            style.alignContent = parseAlignContent(a)
            style.justifyContent = parseJustifyContent(j ?? a)
        case "place-items":
            guard let (a, j) = Self.splitAlignmentPair(value) else { return false }
            style.alignItems = parseAlignItems(a)
            Self.noteAlignSafety(a, .alignItems, &style)
            style.justifyItems = Self.parseJustifyItems(j ?? a) ?? .stretch
            Self.noteAlignSafety(j ?? a, .justifyItems, &style)
        case "place-self":
            guard let (a, j) = Self.splitAlignmentPair(value) else { return false }
            style.alignSelf = parseAlignSelf(a)
            Self.noteAlignSafety(a, .alignSelf, &style)
            style.justifySelf = Self.parseJustifyItems(j ?? a) ?? .auto
            Self.noteAlignSafety(j ?? a, .justifySelf, &style)
        case "grid-auto-rows", "grid-auto-columns":
            return applyGridAutoTracks(value, columns: property == "grid-auto-columns", to: &style)
        case "grid-auto-flow":
            guard let flow = Self.parseGridAutoFlow(value) else { return false }
            style.gridAutoFlow = flow
        case "grid-template-areas":
            return applyGridTemplateAreas(value, to: &style)
        case "grid-template":
            return applyGridTemplateShorthand(value, to: &style)
        case "text-indent":
            // Text 3 §7.1: `<length-percentage> && hanging? && each-line?`.
            var amount: String?
            var hanging = false
            var eachLine = false
            for token in value.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }) {
                switch token {
                case "hanging":
                    guard !hanging else { return false }
                    hanging = true
                case "each-line":
                    guard !eachLine else { return false }
                    eachLine = true
                default:
                    guard amount == nil else { return false }
                    amount = String(token)
                }
            }
            guard let amount else { return false }
            if let pct = parsePercentage(amount) {
                style.textIndentPercent = pct
                style.textIndent = 0
            } else if let v = parseLength(amount) {
                style.textIndent = v
                style.textIndentPercent = nil
            } else {
                return false
            }
            style.textIndentHanging = hanging
            style.textIndentEachLine = eachLine
            style.textIndentSpecified = true
        case "border-collapse":
            style.borderCollapse = value.trimmingCharacters(in: .whitespaces).lowercased() == "collapse"
            style.borderCollapseSpecified = true   // inherited property
        case "border-spacing":
            let parts = value.split(separator: " ").map { String($0) }.filter { !$0.isEmpty }
            if parts.count >= 1, let x = parseLength(parts[0]) {
                style.borderSpacingX = x
                style.borderSpacingY = parts.count >= 2 ? (parseLength(parts[1]) ?? x) : x
                style.borderSpacingSpecified = true   // inherited property
            }
        case "table-layout":
            style.tableLayoutFixed = value.trimmingCharacters(in: .whitespaces).lowercased() == "fixed"
        // CSS 2.2 §17.4.1 / §17.6.1.1.
        case "caption-side":
            switch value.trimmingCharacters(in: .whitespaces).lowercased() {
            case "top": style.captionSideBottom = false
            case "bottom": style.captionSideBottom = true
            default: return false
            }
        case "empty-cells":
            switch value.trimmingCharacters(in: .whitespaces).lowercased() {
            case "show": style.emptyCellsHide = false
            case "hide": style.emptyCellsHide = true
            default: return false
            }
        // ===== END layout additions =====

        default:
            break
        }
        return true
    }

    // MARK: - Declaration validity (Syntax 3 §5.4.4, CSS 2.2 §4.2)

    /// The properties whose grammar `applyProperty` enforces. A declaration of
    /// any other property is applied as leniently as before and is never
    /// dropped at parse time. Logical aliases are covered through
    /// `logicalToPhysical`.
    static let validatedProperties: Set<String> = [
        "width", "height", "min-width", "max-width", "min-height", "max-height",
        "padding", "padding-top", "padding-right", "padding-bottom", "padding-left",
        "padding-block", "padding-inline",
        "margin", "margin-top", "margin-right", "margin-bottom", "margin-left",
        "margin-block", "margin-inline",
        "top", "right", "bottom", "left", "inset", "inset-block", "inset-inline",
        "inset-block-start", "inset-block-end", "inset-inline-start", "inset-inline-end",
        "-webkit-inset-start", "-webkit-inset-end",
        "font-size", "line-height", "letter-spacing", "word-spacing",
        // Style/CSSFontFeatures.swift grammars.
        "font-kerning", "-webkit-font-kerning", "text-rendering", "font-variant-caps",
        "font-variant-ligatures", "-webkit-font-variant-ligatures", "font-variant-numeric",
        "font-feature-settings", "-webkit-font-feature-settings", "font-size-adjust", "font-variant",
        "color", "background-color", "background", "opacity",
        "border", "border-width", "border-style", "border-color",
        "border-top", "border-right", "border-bottom", "border-left",
        "border-block", "border-inline",
        "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
        "border-top-style", "border-right-style", "border-bottom-style", "border-left-style",
        "border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
        "border-block-width", "border-inline-width", "border-block-style", "border-inline-style",
        "border-block-color", "border-inline-color",
        "gap", "row-gap", "column-gap",
        // The Grid 2 grammar in CSSGridTemplate.swift.
        "grid-template-columns", "grid-template-rows", "grid-template-areas", "grid-template",
        "grid", "grid-auto-rows", "grid-auto-columns", "grid-auto-flow",
        "grid-row", "grid-column", "grid-area",
        "grid-row-start", "grid-row-end", "grid-column-start", "grid-column-end",
        // Text Decoration 3/4 grammars.
        "text-decoration", "text-decoration-line", "text-decoration-style", "text-decoration-color",
        "text-decoration-thickness", "text-underline-offset", "text-underline-position",
        "text-decoration-skip-ink", "text-shadow",
        // Style/CSSTextFillStroke.swift.
        "-webkit-text-fill-color", "-webkit-text-stroke-color", "-webkit-text-stroke-width", "-webkit-text-stroke",
        // Transforms 1/2 grammars (Style/CSSTransform.swift).
        "transform", "-webkit-transform", "transform-origin", "-webkit-transform-origin",
        "translate", "rotate", "scale", "perspective", "-webkit-perspective",
        "perspective-origin", "-webkit-perspective-origin", "transform-style",
        "-webkit-transform-style", "backface-visibility", "-webkit-backface-visibility", "transform-box",
    ]

    nonisolated(unsafe) private static var validityCache: [String: Bool] = [:]
    private static let validityLock = NSLock()

    /// True unless `value` is known to be invalid for `property`, in which case
    /// the declaration must be dropped at parse time and the one it would have
    /// overridden keeps winning (s12 `width: 40px; width: bogus` is 40 px).
    ///
    /// Values that are only resolvable at computed-value time — anything with
    /// `var()`, `env()` or `attr()` — and the CSS-wide keywords are valid here
    /// by definition. Thread-safe: stylesheets are parsed on a task group, so
    /// this runs a cache-free parser and guards its own memo with a lock.
    public static func declarationIsValid(property rawProperty: String, value rawValue: String) -> Bool {
        let property = logicalToPhysical[rawProperty] ?? rawProperty
        guard validatedProperties.contains(property) else { return true }
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // a quirky length / hashless colour is valid in a quirks-mode document (the memo key is the rewritten value, so
        // the two modes never share an answer).
        if documentQuirksMode, let quirky = applyingValueQuirks(property: rawProperty, value: value) {
            value = quirky
        }
        let lower = value.lowercased()
        if ["inherit", "initial", "unset", "revert", "revert-layer"].contains(lower) { return true }
        if lower.contains("var(") || lower.contains("env(") || lower.contains("attr(") { return true }
        let key = property + "\u{1}" + value
        validityLock.lock()
        let cached = validityCache[key]
        validityLock.unlock()
        if let cached { return cached }

        var parser = CSSValueParser()
        parser.usesSharedCaches = false
        var scratch = ResolvedStyle()
        let valid = parser.applyProperty(property, value, to: &scratch)

        validityLock.lock()
        if validityCache.count > 20_000 { validityCache.removeAll(keepingCapacity: true) }
        validityCache[key] = valid
        validityLock.unlock()
        return valid
    }

    // MARK: - Quirks mode values

    /// The document being styled is in **quirks mode** (HTML §13.2.6.4.1). Set by
    /// `renderengine.swift` whenever it adopts a parsed document, before any of
    /// its stylesheets are parsed; limited-quirks and no-quirks documents leave it
    /// false (neither value quirk applies there). Read by `apply(declaration:)`
    /// and `declarationIsValid`, so stylesheets, `style` attributes, `var()`
    /// substitutions and the CSSOM `element.style` setters all see it. Atomic
    /// (perf fix, style off the main thread): sheets parse and cascades run off
    /// the main thread while the next document is adopted on it.
    public static var documentQuirksMode: Bool {
        get { documentQuirksModeFlag.load(ordering: .relaxed) }
        set { documentQuirksModeFlag.store(newValue, ordering: .relaxed) }
    }
    private static let documentQuirksModeFlag = Atomic<Bool>(false)

    /// CSS Values 4 Appendix C: the properties where a `<quirky-length>` (a
    /// unitless `<number-token>`, taken as `px`) is valid in quirks mode — only
    /// these, not the shorthands that include them (`background`, `border`, `font`,
    /// `inset`), and not inside functions (except `rect()` in `clip`).
    static let quirkyLengthProperties: Set<String> = [
        "background-position", "border-spacing",
        "border-top-width", "border-right-width", "border-bottom-width", "border-left-width", "border-width",
        "bottom", "clip", "font-size", "height", "left", "letter-spacing",
        "margin-right", "margin-left", "margin-top", "margin-bottom", "margin",
        "max-height", "max-width", "min-height", "min-width",
        "padding-top", "padding-right", "padding-bottom", "padding-left", "padding",
        "right", "text-indent", "top", "vertical-align", "width", "word-spacing",
    ]

    /// CSS Color 4 Appendix B: the properties where a `<quirky-color>` (a hex
    /// colour written without `#`) is valid in quirks mode.
    static let quirkyColorProperties: Set<String> = [
        "background-color", "border-color", "border-top-color", "border-right-color",
        "border-bottom-color", "border-left-color", "color",
    ]

    /// The value with every quirky component rewritten to its standard spelling
    /// (`50` → `50px`, `336699` → `#336699`), or nil when the property takes no
    /// quirk or nothing in the value is quirky. Callers apply it only in a
    /// quirks-mode document. `property` is the declared (not logical-mapped)
    /// name: the logical longhands are not in either list.
    static func applyingValueQuirks(property: String, value: String) -> String? {
        let lengths = quirkyLengthProperties.contains(property)
        let colors = quirkyColorProperties.contains(property)
        guard lengths || colors else { return nil }
        let bytes = Array(value.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + 8)
        var changed = false
        var depth = 0
        var inRect = false      // `clip: rect(…)` takes quirky lengths too
        var i = 0
        func isDelimiter(_ b: UInt8) -> Bool {
            b == 32 || b == 9 || b == 10 || b == 13 || b == 12 || b == 44 || b == 47 || b == 40 || b == 41
        }
        while i < bytes.count {
            let b = bytes[i]
            if b == 40 {            // (
                // The function name is the token just before the paren.
                var k = out.count
                while k > 0, !isDelimiter(out[k - 1]) { k -= 1 }
                let name = String(decoding: out[k..<out.count], as: UTF8.self).lowercased()
                if depth == 0 { inRect = property == "clip" && name == "rect" }
                depth += 1
                out.append(b); i += 1; continue
            }
            if b == 41 { depth = max(0, depth - 1); if depth == 0 { inRect = false }; out.append(b); i += 1; continue }
            if isDelimiter(b) { out.append(b); i += 1; continue }
            if b == 34 || b == 39 { out.append(contentsOf: bytes[i...]); break }   // a string: keep the rest verbatim
            var j = i
            while j < bytes.count, !isDelimiter(bytes[j]) { j += 1 }
            let token = String(decoding: bytes[i..<j], as: UTF8.self)
            if depth == 0 || inRect {
                if lengths, depth == 0 || inRect, isNumberToken(token) {
                    out.append(contentsOf: Array(token.utf8)); out.append(contentsOf: Array("px".utf8))
                    changed = true; i = j; continue
                }
                if colors, depth == 0, let hex = quirkyHexColor(token) {
                    out.append(contentsOf: Array(hex.utf8))
                    changed = true; i = j; continue
                }
            }
            out.append(contentsOf: bytes[i..<j]); i = j
        }
        return changed ? String(decoding: out, as: UTF8.self) : nil
    }

    /// A CSS `<number-token>` (Syntax 3 §4.3.12): sign, digits, optional
    /// fraction, optional exponent — and nothing after it.
    static func isNumberToken(_ token: String) -> Bool {
        let u = Array(token.utf8)
        var k = 0
        if k < u.count, u[k] == 43 || u[k] == 45 { k += 1 }
        var digits = 0
        while k < u.count, u[k] >= 48, u[k] <= 57 { k += 1; digits += 1 }
        if k < u.count, u[k] == 46 {
            k += 1
            var frac = 0
            while k < u.count, u[k] >= 48, u[k] <= 57 { k += 1; frac += 1 }
            if frac == 0 { return false }
            digits += frac
        }
        guard digits > 0 else { return false }
        if k < u.count, u[k] == 101 || u[k] == 69 {
            var e = k + 1
            if e < u.count, u[e] == 43 || u[e] == 45 { e += 1 }
            var ed = 0
            while e < u.count, u[e] >= 48, u[e] <= 57 { e += 1; ed += 1 }
            if ed > 0 { k = e }
        }
        return k == u.count
    }

    /// Color 4 Appendix B `<quirky-color>` → `#rrggbb`/`#rgb`, or nil:
    /// an `<ident-token>` of exactly 3 or 6 hex digits; an integer
    /// `<number-token>` serialised and left-padded with `0` to 6 characters; an
    /// integer `<dimension-token>` (`3366cc` = 3366 + `cc`) serialised with its
    /// unit, padded the same way. The result must be 6 hex digits.
    static func quirkyHexColor(_ token: String) -> String? {
        let u = Array(token.utf8)
        guard !u.isEmpty else { return nil }
        func isHex(_ b: UInt8) -> Bool { (b >= 48 && b <= 57) || (b >= 97 && b <= 102) || (b >= 65 && b <= 70) }
        let isDigit: (UInt8) -> Bool = { $0 >= 48 && $0 <= 57 }
        if !isDigit(u[0]) {
            // ident-token: must not start with a digit; exactly 3 or 6 hex digits.
            guard u.count == 3 || u.count == 6, u.allSatisfy(isHex) else { return nil }
            return "#" + token
        }
        var k = 0
        while k < u.count, isDigit(u[k]) { k += 1 }
        var integer = String(decoding: u[0..<k], as: UTF8.self)
        while integer.count > 1, integer.hasPrefix("0") { integer.removeFirst() }
        let unit = u[k..<u.count]
        if !unit.isEmpty {
            // A dimension's unit is an ident: `e`/`E` followed by digits would
            // have made a (non-integer) number token instead.
            if unit.first == 101 || unit.first == 69,
               unit.count > 1, isDigit(unit[unit.startIndex + 1]) { return nil }
        }
        var text = integer + String(decoding: unit, as: UTF8.self)
        guard text.count <= 6, text.utf8.allSatisfy(isHex) else { return nil }
        while text.count < 6 { text = "0" + text }
        return "#" + text
    }

    /// `currentColor`, matched ASCII case-insensitively.
    static func isCurrentColorKeyword(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "currentcolor"
    }

    /// `<integer>` (Values 4 §5.1), math functions included: a `calc()` of type number is rounded to the nearest
    /// integer, ties toward +∞ (§10.9). Tailwind writes `-z-[1]` as `z-index: calc(-1)` — read as `auto`, a web app
    /// button's z-index -1 paint layer covered its label.
    static func parseIntegerValue(_ value: String) -> Int? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let n = Int(v) { return n }
        guard CSSCalc.isMathFunction(v.lowercased()),
              let r = CSSCalc.evaluate(v.lowercased(), accepts: [.number], percentAs: nil,
                                       resolve: { _, _ in nil }),
              let raw = r.value.evaluate(percentBase: nil), !raw.isNaN else { return nil }
        let rounded = (raw + 0.5).rounded(.down)
        return Int(Swift.max(Double(Int32.min), Swift.min(Double(Int32.max), rounded)))
    }

    /// `<alpha-value>` (Color 4 §4.1): a number or a percentage, clamped to
    /// 0…1; a math function of either type too. `nil` when it is neither.
    func parseAlphaValue(_ value: String) -> Double? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if CSSCalc.isMathFunction(v) {
            guard let r = CSSCalc.evaluate(v, accepts: [.number, .percent], percentAs: .number,
                                           resolve: { _, _ in nil }),
                  let raw = r.value.evaluate(percentBase: 1) else { return nil }
            // A percentage folds to `percent` units; `percentBase: 1` makes 50% = 0.5.
            return Swift.max(0, Swift.min(1, raw))
        }
        guard let (n, unit) = Self.scanNumeric(v) else { return nil }
        switch unit {
        case "": return Swift.max(0, Swift.min(1, n))
        case "%": return Swift.max(0, Swift.min(1, n / 100))
        default: return nil
        }
    }

    /// Image functions a `background` layer may hold (Images 3 §2 plus the
    /// prefixed forms WebKit still parses).
    static let imageFunctionNames: Set<String> = [
        "url", "image-set", "-webkit-image-set", "cross-fade", "-webkit-cross-fade",
        "image", "-webkit-canvas", "-webkit-named-image", "element", "paint", "src",
    ]

    static func isImageToken(_ lower: String) -> Bool {
        guard let paren = lower.firstIndex(of: "("), lower.hasSuffix(")") else { return false }
        let name = String(lower[..<paren])
        return imageFunctionNames.contains(name) || name.hasSuffix("gradient")
    }

    /// Keywords of the `background` shorthand's non-image, non-colour parts:
    /// `<bg-position>`, `<bg-size>`, `<repeat-style>`, `<attachment>`, `<box>`.
    static let backgroundKeywords: Set<String> = [
        "left", "right", "top", "bottom", "center",
        "auto", "cover", "contain",
        "repeat", "repeat-x", "repeat-y", "no-repeat", "space", "round",
        "scroll", "fixed", "local",
        "border-box", "padding-box", "content-box", "text", "border-area",
    ]

    /// Backgrounds 3 §3.10: `<bg-layer>#, <final-bg-layer>`. Checked token by
    /// token — every component must be one of the shorthand's parts, a layer
    /// holds at most one image, and only the final layer may carry a colour
    /// (at most one). `background: #12345` (a five-digit hex) is not a colour,
    /// so the declaration is invalid and the earlier `background` stands.
    func backgroundShorthandIsValid(_ value: String) -> Bool {
        let layers = Self.splitTopLevelCommaList(value)
        guard !layers.isEmpty else { return false }
        for (index, layer) in layers.enumerated() {
            let tokens = tokenizeBackgroundShorthand(layer)
            guard !tokens.isEmpty else { return false }
            var sawImage = false
            var sawColor = false
            for token in tokens {
                let lower = token.lowercased()
                if lower == "/" || Self.backgroundKeywords.contains(lower) { continue }
                if lower == "none" || Self.isImageToken(lower) {
                    guard !sawImage else { return false }
                    sawImage = true
                    continue
                }
                if parseLengthPercentage(lower, allowNegative: true) != nil { continue }
                if Self.isCurrentColorKeyword(lower) || parseColor(token) != nil {
                    guard index == layers.count - 1, !sawColor else { return false }
                    sawColor = true
                    continue
                }
                return false
            }
        }
        return true
    }

    // ===== BEGIN layout additions (helpers) =====

    static func parseJustifyItems(_ value: String) -> CSSJustifyItems? {
        // `safe`/`unsafe` are dropped here (kept in `alignSafety`); the baselines have no shared inline-axis baseline
        // in a horizontal writing mode, so they fall back to `start` / `end`; `legacy` forms are the keyword they
        // carry.
        var words = value.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
        if words.count == 2, words[0] == "safe" || words[0] == "unsafe" || words[0] == "legacy" { words.removeFirst() }
        if words.count == 2, words[1] == "legacy" { words.removeLast() }
        if words.count == 2, words[1] == "baseline" { words = [words[0] == "last" ? "end" : "start"] }
        guard words.count == 1 else { return nil }
        switch words[0] {
        case "start", "flex-start", "left", "self-start", "baseline": return .start
        case "end", "flex-end", "right", "self-end": return .end
        case "center": return .center
        case "stretch", "normal", "legacy": return .stretch
        case "auto": return .auto
        default: return nil
        }
    }

    /// Records whether a self-alignment value carries `safe` (Box Align 3 §5.4).
    static func noteAlignSafety(_ value: String, _ flag: CSSAlignSafety, _ style: inout ResolvedStyle) {
        if value.lowercased().split(separator: " ").first == "safe" {
            style.alignSafety.insert(flag)
        } else {
            style.alignSafety.remove(flag)
        }
    }

    /// Splits a `place-*` value into its align and (optional) justify halves:
    /// each half is one keyword, `first|last baseline`, `safe|unsafe <kw>` or
    /// `legacy <kw>`.
    static func splitAlignmentPair(_ value: String) -> (String, String?)? {
        let words = value.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
        var parts: [String] = []
        var i = 0
        while i < words.count {
            let w = words[i]
            if ["safe", "unsafe", "first", "last", "legacy"].contains(w), i + 1 < words.count {
                parts.append(w + " " + words[i + 1])
                i += 2
            } else {
                parts.append(w)
                i += 1
            }
        }
        guard (1...2).contains(parts.count) else { return nil }
        return (parts[0], parts.count == 2 ? parts[1] : nil)
    }

    // ===== END layout additions =====

    // MARK: - Value Parsers

    /// `parseColor` plus `currentColor` (CSS Color 4 §6.2), which resolves to the
    /// element's own computed `color`. `parseColor` cannot do this itself — it has
    /// no style — so every `background-color: currentColor` used to be dropped.
    /// The cascade applies declarations in source order, so this sees the inherited
    /// `color` (or an earlier `color` declaration in the same block), which is the
    /// right value in every case except `color` being declared *after* the
    /// referencing property inside one rule.
    func resolveColorValue(_ value: String, in style: ResolvedStyle) -> Color? {
        if value.trimmingCharacters(in: .whitespaces).lowercased() == "currentcolor" {
            return style.color ?? .black
        }
        return parseColor(value)
    }

    public func parseColor(_ value: String) -> Color? {
        let v = value.lowercased().trimmingCharacters(in: .whitespaces)

        // Check cache first
        if usesSharedCaches, let cachedResult = Self.colorCache.withLock({ $0[v] }) {
            return cachedResult
        }

        let result: Color?
        if let named = Self.namedColors[v] {
            result = named
        } else if v == "transparent" {
            // NOT `Color.clear`: that is a *gray* colour space, so it poisons any
            // `CAGradientLayer.colors` array it lands in. CSS `transparent` is
            // `rgba(0,0,0,0)` in sRGB (CSS Color 4 §6.1).
            result = Color(.sRGB, red: 0, green: 0, blue: 0, opacity: 0)
        } else if v == "currentcolor" || v == "inherit" {
            // `currentColor` needs the element's `color`: `resolveColorValue`.
            result = nil
        } else {
            // Strict (Color 4): an invalid hex digit, a malformed function or a
            // channel of the wrong type is *no colour*, never black.
            result = Self.parseColorRGBA(v).map { Self.swiftUIColor($0) }
        }

        if usesSharedCaches { Self.colorCache.withLock { $0[v] = result } }
        return result
    }

    /// CSS Sizing 3 §5.1 — `min-content | max-content | fit-content |
    /// fit-content(<length-percentage>)`, including the `-webkit-`/`-moz-`
    /// spellings WebKit still accepts. Returns nil for `auto`, a length or a
    /// percentage, i.e. for everything that already has a length parser.
    public func parseIntrinsicSize(_ value: String) -> CSSIntrinsicSize? {
        var v = value.trimmingCharacters(in: .whitespaces).lowercased()
        for prefix in ["-webkit-", "-moz-", "-ms-"] where v.hasPrefix(prefix) {
            v = String(v.dropFirst(prefix.count))
        }
        switch v {
        case "min-content": return .minContent
        case "max-content": return .maxContent
        case "fit-content": return .fitContent
        default: break
        }
        // The functional `fit-content(<length-percentage>)` is deliberately not
        // accepted here: WebKit (our reference) implements it only as a *grid
        // track* size — `width: fit-content(40px)` is an invalid declaration and
        // the box stays `auto`, which is what `parseGridTracks` leaves us free
        // to keep doing for the track list.
        return nil
    }

    /// Returns a 0…1 fraction when `value` is a CSS percentage (e.g. "100%" → 1.0, "50%" → 0.5).
    /// Returns nil for non-percentage values.
    public func parsePercentage(_ value: String) -> CGFloat? {
        let v = value.trimmingCharacters(in: .whitespaces).lowercased()
        guard v.hasSuffix("%"), let num = Double(v.dropLast(1)) else { return nil }
        return CGFloat(num / 100.0)
    }

    public func parseLength(_ value: String) -> CGFloat? {
        var v = value.trimmingCharacters(in: .whitespaces).lowercased()
        if v.contains("env(") { v = Self.resolveEnvFunctions(in: v) }
        let usesViewportUnit = Self.usesViewportUnit(v)
        let usesFontUnit = Self.usesFontRelativeUnit(v)
        var cacheKey = v
        if usesViewportUnit {
            cacheKey += "|vw:\(Int(viewport.layoutWidth.rounded()))|vh:\(Int(viewport.layoutHeight.rounded()))"
        }
        let usesContainerUnit = v.contains("cq")
        if usesContainerUnit {
            cacheKey += "|cq:\(containerWidth ?? -1),\(containerHeight ?? -1)|vw:\(viewport.layoutWidth)|vh:\(viewport.layoutHeight)"
        }
        if usesFontUnit {
            cacheKey += "|em:\(emBase)|rem:\(rootFontSize)|lh:\(lineHeightBase)|rlh:\(rootLineHeight)"
            // `ch` / `ex` come from the element's font, not only its size.
            cacheKey += "|ch:\(chAdvance ?? -1)|ex:\(exHeight ?? -1)|cap:\(capHeight ?? -1)"
        }

        // Check cache first
        if usesSharedCaches, let cachedResult = Self.lengthCache.withLock({ $0[cacheKey] }) {
            return cachedResult
        }

        let result: CGFloat?
        if v == "0" {
            result = 0
        } else if v == "auto" || v == "none" || v == "inherit" {
            result = nil
        } else if CSSCalc.isMathFunction(v) {
            result = evaluateMathLength(v, percentageBase: nil)
        } else if let fontRelative = resolveFontRelativeLength(v) {
            result = fontRelative
        } else if let absolute = Self.resolveAbsoluteLength(v) {
            result = absolute
        } else if let resolved = resolveViewportUnitLength(v) {
            result = resolved
        } else if usesContainerUnit, let cq = containerUnitLength(v) {
            result = cq
        } else if v.hasSuffix("%") {
            let num = Double(v.dropLast(1)) ?? 0
            result = CGFloat(num / 100.0 * 100)
        } else if let num = Double(v) {
            result = CGFloat(num)
        } else {
            result = nil
        }

        if usesSharedCaches { Self.lengthCache.withLock { $0[cacheKey] = result } }
        return result
    }

    /// The *absolute* CSS length units and their size in px, anchored on the CSS
    /// reference pixel: `1in == 96px` (CSS Values 4 §5.2). Longest suffixes are not
    /// an issue here because none of these is a suffix of another.
    ///
    /// `Q` is a quarter-millimetre. `pc` (pica) is 12 `pt`, i.e. 16 px.
    private static let absoluteUnits: [(unit: String, scale: CGFloat)] = [
        ("px", 1),
        ("pt", 96.0 / 72.0),
        ("pc", 96.0 / 6.0),
        ("cm", 96.0 / 2.54),
        ("mm", 96.0 / 25.4),
        ("q",  96.0 / 25.4 / 4.0),
        ("in", 96.0)
    ]

    /// Resolves every absolute length unit (`px`, `pt`, `pc`, `in`, `cm`, `mm`, `Q`).
    /// Returns nil when the value does not end in one of them *or* when the numeric
    /// part does not parse (so `thin` does not become an `in` length).
    static func resolveAbsoluteLength(_ v: String) -> CGFloat? {
        for (unit, scale) in absoluteUnits where v.hasSuffix(unit) {
            guard let n = Double(v.dropLast(unit.count)) else { continue }
            return CGFloat(n) * scale
        }
        return nil
    }

    /// Resolves the font-relative units against the current bases:
    /// `em`, `rem`, `ex`, `ch`, `cap`, `ic`, `lh`, `rlh` (CSS Values 4 §5.1).
    /// Longer suffixes must be tested first (`rem` before `em`, `rlh` before `lh`).
    /// Returns nil for other units.
    private func resolveFontRelativeLength(_ v: String) -> CGFloat? {
        func number(_ dropping: Int) -> CGFloat? {
            guard let n = Double(v.dropLast(dropping)) else { return nil }
            return CGFloat(n)
        }
        if v.hasSuffix("rem") {
            guard let n = number(3) else { return nil }
            return n * rootFontSize
        }
        if v.hasSuffix("em") {
            guard let n = number(2) else { return nil }
            return n * emBase
        }
        if v.hasSuffix("ex") {
            guard let n = number(2) else { return nil }
            // x-height; CSS Values 4 §6.1.1 allows 0.5em only when the font
            // metric is unavailable.
            return n * (exHeight ?? emBase * 0.5)
        }
        if v.hasSuffix("cap") {
            guard let n = number(3) else { return nil }
            return n * (capHeight ?? emBase * 0.72)   // the font's cap height
        }
        if v.hasSuffix("ch") {
            guard let n = number(2) else { return nil }
            return n * (chAdvance ?? emBase * 0.5)    // advance of "0"; spec fallback is 0.5em
        }
        if v.hasSuffix("ic") {
            guard let n = number(2) else { return nil }
            return n * emBase          // advance of 水; spec fallback is 1em
        }
        if v.hasSuffix("rlh") {
            guard let n = number(3) else { return nil }
            let base = rootLineHeight > 0 ? rootLineHeight : rootFontSize * Self.normalLineHeightFactor
            return n * base
        }
        if v.hasSuffix("lh") {
            guard let n = number(2) else { return nil }
            let base = lineHeightBase > 0 ? lineHeightBase : emBase * Self.normalLineHeightFactor
            return n * base
        }
        return nil
    }

    // MARK: - CSS Math Functions (Values 4 §10) — the engine is CSS/CSSCalc.swift

    /// Resolves one `<length>` dimension of a math function to px against this
    /// element. Font-relative units go through `resolveFontRelativeLength` so a
    /// unit resolves identically inside and outside `calc()` (§10.1); the
    /// logical/container viewport units map onto their physical twins for
    /// `horizontal-tb` (a container query unit with no query container resolves
    /// against the small viewport, Contain 3 §6.1).
    func pxForCalcDimension(_ n: Double, _ unit: String) -> Double? {
        guard CSSCalc.lengthUnits.contains(unit) else { return nil }
        switch unit {
        case "rex", "rch": return n * Double(rootFontSize) * 0.5
        case "rcap": return n * Double(rootFontSize) * 0.72
        case "ric": return n * Double(rootFontSize)
        default: break
        }
        let text = "\(n)\(unit)"
        if let v = resolveFontRelativeLength(text) { return Double(v) }
        if let v = Self.resolveAbsoluteLength(text) { return Double(v) }
        let w = Double(viewport.layoutWidth), h = Double(viewport.layoutHeight)
        let cw = containerWidth ?? w, ch = containerHeight ?? h
        switch unit {
        case "vi", "svi", "lvi", "dvi": return n / 100 * w
        case "vb", "svb", "lvb", "dvb": return n / 100 * h
        case "svmin", "lvmin", "dvmin": return n / 100 * Swift.min(w, h)
        case "svmax", "lvmax", "dvmax": return n / 100 * Swift.max(w, h)
        case "cqw", "cqi": return n / 100 * cw
        case "cqh", "cqb": return n / 100 * ch
        case "cqmin": return n / 100 * Swift.min(cw, ch)
        case "cqmax": return n / 100 * Swift.max(cw, ch)
        default: break
        }
        if let v = resolveViewportUnitLength(text) { return Double(v) }
        return nil
    }

    /// A `<length-percentage>` math function reduced to `px + %` (plus any
    /// `min()`/`max()`/… that still has a percentage inside), every other unit
    /// resolved against this element — so `calc(2em + 50%)` carries 20 px for a
    /// 10 px font, not whatever `em` means wherever layout evaluates it.
    func calcLengthPercentage(_ text: String) -> CSSCalcValue? {
        CSSCalc.evaluate(text.lowercased(), accepts: [.length, .percent], percentAs: .length,
                         resolve: pxForCalcDimension)?.value
    }

    /// A math function evaluated to px. A percentage inside it resolves against
    /// `percentageBase`; with none, against 100 — the fallback every
    /// length-only caller of `parseLength` has always had. `<number>`-typed
    /// expressions are accepted here too (the property validators decide
    /// whether the property takes one).
    func evaluateMathLength(_ text: String, percentageBase: CGFloat?) -> CGFloat? {
        guard let r = CSSCalc.evaluate(text.lowercased(), accepts: [.length, .percent, .number],
                                       percentAs: .length, resolve: pxForCalcDimension) else { return nil }
        return r.value.evaluate(percentBase: Double(percentageBase ?? 100)).map { CGFloat($0) }
    }

    /// The text between `name(` and the final `)` (grid's `repeat()`/`minmax()`).
    private func extractFunctionArgs(_ expr: String, name: String) -> String? {
        let prefix = name + "("
        guard expr.hasPrefix(prefix), expr.hasSuffix(")") else { return nil }
        let start = expr.index(expr.startIndex, offsetBy: prefix.count)
        let end = expr.index(before: expr.endIndex)
        guard start < end else { return nil }
        return String(expr[start..<end])
    }

    /// True if the value is a math function that still contains a percentage
    /// after reduction (so layout has to finish it).
    public func isCalcWithPercent(_ value: String) -> Bool {
        let v = value.trimmingCharacters(in: .whitespaces)
        guard CSSCalc.isMathFunction(v), let c = calcLengthPercentage(v) else { return false }
        return !c.isConstant
    }

    /// Evaluate a stored math expression (see `serializedCalc`) with `%`
    /// resolved against `percentageBase`.
    public func evaluateCalcWithPercentage(_ expr: String, percentageBase: CGFloat) -> CGFloat? {
        let resolved = expr.contains("env(") ? Self.resolveEnvFunctions(in: expr) : expr
        return evaluateMathLength(resolved, percentageBase: percentageBase)
    }

    private static func usesViewportUnit(_ value: String) -> Bool {
        if !CSSValueTraits.legacy { return containsAnyASCII(value, viewportNeedles) }   // style perf fix
        return value.contains("vh") || value.contains("vw") || value.contains("vmin") || value.contains("vmax")
    }

    /// A plain `<number>cq*` length (a bare `50cqw` was dropped).
    private func containerUnitLength(_ v: String) -> CGFloat? {
        for unit in ["cqmin", "cqmax", "cqw", "cqh", "cqi", "cqb"] where v.hasSuffix(unit) {
            guard let n = Double(v.dropLast(unit.count)) else { return nil }
            return pxForCalcDimension(n, unit).map { CGFloat($0) }
        }
        return nil
    }

    private func resolveViewportUnitLength(_ value: String) -> CGFloat? {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let unitsByPriority = ["dvh", "dvw", "svh", "svw", "lvh", "lvw", "vmin", "vmax", "vh", "vw"]

        for unit in unitsByPriority where normalized.hasSuffix(unit) {
            let numericPart = String(normalized.dropLast(unit.count))
            guard let amount = Double(numericPart) else { return nil }
            let axisLength: Double
            // CSS Values 4 §6.1: viewport units resolve against the *layout*
            // viewport. Ours is 402 pt wide while `@media` is evaluated against
            // the simulated profile width (393), so reading `viewport.width`
            // here made every `vw` 2.2 % short (CSSLayoutTest 290).
            let vpWidth = viewport.layoutWidth
            let vpHeight = viewport.layoutHeight
            switch unit {
            case "vh", "dvh", "svh", "lvh":
                axisLength = vpHeight
            case "vw", "dvw", "svw", "lvw":
                axisLength = vpWidth
            case "vmin":
                axisLength = min(vpWidth, vpHeight)
            case "vmax":
                axisLength = max(vpWidth, vpHeight)
            default:
                axisLength = 0
            }
            return CGFloat((amount / 100.0) * axisLength)
        }

        return nil
    }

    /// Splits a CSS value into its top-level, whitespace-separated components
    /// **without** cutting inside a function: `calc(22px - 1px) 4px` is two
    /// components, not four. `split(separator: " ")` was shredding every
    /// `calc()`-valued shorthand.
    static func splitTopLevelComponents(_ value: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        for ch in value {
            switch ch {
            case "(":
                depth += 1; current.append(ch)
            case ")":
                depth = max(0, depth - 1); current.append(ch)
            case " ", "\t", "\n", "\r":
                if depth > 0 {
                    current.append(" ")
                } else if !current.isEmpty {
                    parts.append(current); current = ""
                }
            default:
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// Expands a 1-4 component box shorthand (`margin`, `padding`, `inset`,
    /// `border-width`, `border-style`, `border-color`, …) onto the four sides
    /// **by slot**. The count that decides the top/right/bottom/left mapping is
    /// the number of *components written*, so a component the caller cannot turn
    /// into a value (`auto`, a keyword, an unresolved `var()`) still occupies its
    /// position: `margin: 0 auto 6px auto` is a four-value shorthand whose
    /// `margin-bottom` is 6px, not a two-value one (CSS 2.2 §8.3).
    static func expandBoxSides<T>(_ parts: [T]) -> (top: T, right: T, bottom: T, left: T)? {
        switch parts.count {
        case 1: return (parts[0], parts[0], parts[0], parts[0])
        case 2: return (parts[0], parts[1], parts[0], parts[1])
        case 3: return (parts[0], parts[1], parts[2], parts[1])
        case 4...: return (parts[0], parts[1], parts[2], parts[3])
        default: return nil
        }
    }

    /// True when a shorthand component is the `auto` keyword.
    static func isAutoKeyword(_ token: String) -> Bool {
        token.trimmingCharacters(in: .whitespaces).lowercased() == "auto"
    }

    /// Every `<line-style>` of CSS Backgrounds 3 §4.2.
    static let borderStyleKeywords: Set<String> = [
        "none", "hidden", "dotted", "dashed", "solid",
        "double", "groove", "ridge", "inset", "outset"
    ]

    /// CSS 2.2 §8.5.1 / Backgrounds 3 §4.1 — the three `border-width` keywords.
    /// WebKit computes them to 1 / 3 / 5 px.
    static func borderWidthKeyword(_ token: String) -> CGFloat? {
        switch token.trimmingCharacters(in: .whitespaces).lowercased() {
        case "thin": return 1
        case "medium": return 3
        case "thick": return 5
        default: return nil
        }
    }

    /// A `<line-width>`: `thin | medium | thick | <length>`, clamped to >= 0.
    /// Used by `border-*-width`, the `border` shorthands and `outline-width`.
    func parseLineWidth(_ token: String) -> CGFloat? {
        if let keyword = Self.borderWidthKeyword(token) { return keyword }
        return parseStrictLength(token, allowNegative: false)
    }

    public func parseEdgeInsets(_ value: String) -> CSSEdgeInsets {
        // `auto` and any other non-length component keeps its slot but has no
        // length of its own; the used value is resolved by layout (auto margins)
        // or is simply 0.
        let parts = Self.splitTopLevelComponents(value).map { part -> CGFloat in
            Self.isAutoKeyword(part) ? 0 : (parseLength(part) ?? 0)
        }
        guard let sides = Self.expandBoxSides(parts) else { return CSSEdgeInsets() }
        return CSSEdgeInsets(top: sides.top, right: sides.right, bottom: sides.bottom, left: sides.left)
    }

    /// The legacy `display` keywords whose *computed* value survives our
    /// normalisation to a modern display type. `-webkit-flex`/`-webkit-inline-flex`
    /// are true aliases (WebKit computes them to `flex`/`inline-flex`), so they are
    /// deliberately absent.
    static func preservedDisplayKeyword(_ value: String) -> String? {
        parseDisplayValue(value)?.keyword
    }

    /// Display 3 §2: `display` → the layout display type plus the computed keyword when it is not the one
    /// `displayToCSS` would give back. Accepts the legacy keywords and the multi-keyword syntax `<display-outside> ||
    /// <display-inside>` and `list-item` with `block`/`flow`/`flow-root`; a multi-keyword value computes to its legacy
    /// equivalent (§2.6: `inline flow-root` → `inline-block`, `block flex` → `flex`). WebKit does not accept
    /// `list-item` combined with `inline` (nor `list-item flow-root`), so those are invalid here too. Returns nil for
    /// an invalid value.
    static func parseDisplayValue(_ value: String) -> (display: CSSDisplay, keyword: String?)? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch v {
        case "block": return (.block, nil)
        case "inline": return (.inline, nil)
        case "flex", "-webkit-flex": return (.flex, nil)
        case "-webkit-box": return (.flex, "-webkit-box")
        case "-moz-box": return (.flex, nil)
        case "inline-block": return (.inlineBlock, nil)
        case "none": return (.none, nil)
        case "list-item": return (.listItem, nil)
        case "contents": return (.contents, nil)
        case "inline-flex", "-webkit-inline-flex": return (.inlineFlex, nil)
        case "-webkit-inline-box": return (.inlineFlex, "-webkit-inline-box")
        case "grid": return (.grid, nil)
        case "inline-grid": return (.inlineGrid, nil)
        case "table": return (.table, nil)
        case "inline-table": return (.inlineTable, nil)
        case "table-row": return (.tableRow, nil)
        case "table-row-group": return (.tableRowGroup, nil)
        case "table-header-group": return (.tableRowGroup, "table-header-group")
        case "table-footer-group": return (.tableRowGroup, "table-footer-group")
        case "table-cell": return (.tableCell, nil)
        case "table-column": return (.tableColumn, nil)
        case "table-column-group": return (.tableColumnGroup, nil)
        case "table-caption": return (.tableCaption, nil)
        // Display 3 §2.3: `flow-root` lays out as a block container (`.block`)
        // that always establishes a BFC; the keyword itself is the computed
        // value (`ResolvedStyle.isFlowRoot` reads it back).
        case "flow-root": return (.block, "flow-root")
        // §2.1: an omitted outer type is `block`.
        case "flow": return (.block, nil)
        // HTML §15.3.4 / Ruby 1: laid out as inline boxes for now, reported as-is.
        case "ruby": return (.inline, "ruby")
        // An annotation box is laid out as an atomic box over its base
        // (`Layout/CSSRubyLayout.swift`), like the UA `ruby > rt`.
        case "ruby-text": return (.inlineBlock, "ruby-text")
        default: break
        }
        let words = v.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
        guard words.count == 2 || words.count == 3 else { return nil }
        var outside: String?
        var inside: String?
        var listItem = false
        for w in words {
            switch w {
            case "block", "inline", "run-in":
                guard outside == nil else { return nil }
                outside = w
            case "flow", "flow-root", "table", "flex", "grid", "ruby":
                guard inside == nil else { return nil }
                inside = w
            case "list-item":
                guard !listItem else { return nil }
                listItem = true
            default:
                return nil
            }
        }
        if listItem {
            // `list-item` + an optional `block` and `flow`; WebKit rejects the inline and flow-root forms.
            guard outside == nil || outside == "block", inside == nil || inside == "flow" else { return nil }
            return (.listItem, nil)
        }
        let outer = outside ?? "block"
        let inner = inside ?? "flow"
        switch (outer, inner) {
        case ("block", "flow"): return (.block, nil)
        case ("block", "flow-root"): return (.block, "flow-root")
        case ("inline", "flow"): return (.inline, nil)
        case ("inline", "flow-root"): return (.inlineBlock, nil)
        case ("block", "flex"): return (.flex, nil)
        case ("inline", "flex"): return (.inlineFlex, nil)
        case ("block", "grid"): return (.grid, nil)
        case ("inline", "grid"): return (.inlineGrid, nil)
        case ("block", "table"): return (.table, nil)
        case ("inline", "table"): return (.inlineTable, nil)
        default: return nil
        }
    }

    /// `list-style-type`: `none`, a counter-style name or a `<string>` (kept
    /// quoted, so the marker code can tell `"–"` from a style name).
    static func parseListStyleType(_ value: String) -> String? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return nil }
        if let first = v.first, first == "\"" || first == "'" {
            guard v.count >= 2, v.last == first else { return nil }
            return v
        }
        let lower = v.lowercased()
        guard lower.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        return lower
    }

    /// `list-style-image`: `none` → `"none"`, `url(...)` → the URL.
    static func parseListStyleImage(_ value: String) -> String? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.lowercased() == "none" { return "none" }
        guard v.lowercased().hasPrefix("url("), v.hasSuffix(")") else { return nil }
        var inner = String(v.dropFirst(4).dropLast()).trimmingCharacters(in: .whitespaces)
        if let q = inner.first, q == "\"" || q == "'", inner.count >= 2, inner.last == q {
            inner = String(inner.dropFirst().dropLast())
        }
        return inner
    }

    /// Lists 3 §3.5 `list-style: <position> || <image> || <type>`. Omitted
    /// longhands take their initial values; a lone `none` sets whichever of
    /// type/image is not otherwise given (both when neither is).
    static func parseListStyleShorthand(_ value: String)
        -> (type: String, position: CSSListStylePosition, image: String)? {
        var position: CSSListStylePosition?
        var image: String?
        var type: String?
        var noneCount = 0
        for token in splitTopLevelComponents(value) {
            let lower = token.lowercased()
            switch lower {
            case "inside", "outside":
                guard position == nil else { return nil }
                position = lower == "inside" ? .inside : .outside
            case "none":
                noneCount += 1
            default:
                if lower.hasPrefix("url(") {
                    guard image == nil, let url = parseListStyleImage(token) else { return nil }
                    image = url
                } else {
                    guard type == nil, let t = parseListStyleType(token) else { return nil }
                    type = t
                }
            }
        }
        switch noneCount {
        case 0: break
        case 1:
            if type == nil { type = "none" } else if image == nil { image = "none" } else { return nil }
        case 2:
            guard type == nil, image == nil else { return nil }
            type = "none"; image = "none"
        default: return nil
        }
        return (type ?? "disc", position ?? .outside, image ?? "none")
    }

    public func parseDisplay(_ value: String) -> CSSDisplay {
        Self.parseDisplayValue(value)?.display ?? .block
    }

    /// Fonts 4 §2.2 `font-weight`: `normal`, `bold`, `<number [1,1000]>`. `bolder`/`lighter` pass as their no-parent
    /// value (the cascade resolves them against the inherited weight first).
    static func parseFontWeightNumber(_ value: String) -> Int? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch v {
        case "normal": return 400
        case "bold": return 700
        case "bolder": return 700
        case "lighter": return 100
        default:
            guard let d = Double(v), d >= 1, d <= 1000,
                  v.allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
            return Int(d.rounded())
        }
    }

    /// Whether a valid `font-size` value is an absolute-size keyword (1…8), a
    /// relative size (-1: em/ex/ch/rem/%/`larger`/`smaller`, which keep the
    /// parent's "absolute" state in WebKit) or an absolute length (0).
    static func fontSizeKind(_ value: String) -> Int8 {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let k = ResolvedStyle.fontSizeKeywordIndex(v) { return k }
        if v == "larger" || v == "smaller" || v.hasSuffix("%") { return -1 }
        for unit in ["rem", "em", "ex", "ch"] where v.hasSuffix(unit) {
            if Double(v.dropLast(unit.count)) != nil { return -1 }
        }
        return 0
    }

    public func parseFontWeight(_ value: String) -> Font.Weight? {
        switch value.lowercased() {
        case "100", "thin": return .thin
        case "200", "extralight", "ultralight": return .ultraLight
        case "300", "light": return .light
        case "400", "normal", "regular": return .regular
        case "500", "medium": return .medium
        case "600", "semibold", "demibold": return .semibold
        case "700", "bold": return .bold
        case "800", "extrabold", "ultrabold": return .heavy
        case "900", "black", "heavy": return .black
        default: return nil
        }
    }

    public func parseTextAlign(_ value: String) -> CSSTextAlign? {
        switch value.lowercased() {
        case "left", "start": return .left
        case "center", "-webkit-center": return .center
        case "right", "end": return .right
        case "justify": return .justify
        default: return nil
        }
    }

    public func parseTextTransform(_ value: String) -> CSSTextTransform {
        switch value.lowercased() {
        case "uppercase": return .uppercase
        case "lowercase": return .lowercase
        case "capitalize": return .capitalize
        case "full-width": return .fullWidth
        default: return .none
        }
    }

    public func parseTextDecoration(_ value: String) -> CSSTextDecoration {
        parseTextDecorationShorthand(value) ?? CSSTextDecoration()
    }

    // MARK: Text Decoration 3/4

    /// `none | [ underline || overline || line-through || blink ]` (TD3 §2.1).
    static func parseTextDecorationLine(_ value: String) -> CSSTextDecoration? {
        let tokens = value.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
        guard !tokens.isEmpty else { return nil }
        var d = CSSTextDecoration()
        if tokens.count == 1, tokens[0] == "none" { return d }
        for t in tokens {
            switch t {
            case "underline": guard !d.underline else { return nil }; d.underline = true
            case "overline": guard !d.overline else { return nil }; d.overline = true
            case "line-through": guard !d.lineThrough else { return nil }; d.lineThrough = true
            case "blink": guard !d.blink else { return nil }; d.blink = true
            default: return nil
            }
        }
        return d
    }

    /// `solid | double | dotted | dashed | wavy` (TD3 §2.3).
    static func parseTextDecorationStyle(_ value: String) -> CSSTextDecorationStyle? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "solid": return .solid
        case "double": return .double
        case "dotted": return .dotted
        case "dashed": return .dashed
        case "wavy": return .wavy
        default: return nil
        }
    }

    /// `auto | from-font | <length-percentage>` (`text-decoration-thickness`,
    /// TD4 §4.1) or `auto | <length-percentage>` (`text-underline-offset`,
    /// §4.2). Percentages are of 1em and stay percentages; a `calc()` mixing
    /// the two resolves against this element's font size.
    func parseTextDecorationLength(_ value: String, allowFromFont: Bool) -> CSSTextDecorationLength? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if v == "auto" { return .auto }
        if v == "from-font" { return allowFromFont ? .fromFont : nil }
        switch parseLengthPercentage(v, allowNegative: true) {
        case .px(let px)?: return .px(px)
        case .percent(let f)?: return .percent(f)
        case .calc(let c)?: return c.evaluate(percentBase: Double(emBase)).map { .px(CGFloat($0)) }
        case nil: return nil
        }
    }

    /// The `text-decoration` shorthand: `<'text-decoration-line'> ||
    /// <'text-decoration-thickness'> || <'text-decoration-style'> ||
    /// <'text-decoration-color'>` (TD4 §2.5); omitted parts are initial.
    func parseTextDecorationShorthand(_ value: String) -> CSSTextDecoration? {
        let tokens = tokenizeBoxShadowValue(value.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !tokens.isEmpty else { return nil }
        var d = CSSTextDecoration()
        var sawLine = false, sawNone = false, sawStyle = false, sawColor = false, sawThickness = false
        for token in tokens {
            let t = token.lowercased()
            switch t {
            case "none":
                guard !sawLine, !sawNone else { return nil }
                sawNone = true
                continue
            case "underline", "overline", "line-through", "blink":
                guard !sawNone else { return nil }
                sawLine = true
                switch t {
                case "underline": guard !d.underline else { return nil }; d.underline = true
                case "overline": guard !d.overline else { return nil }; d.overline = true
                case "line-through": guard !d.lineThrough else { return nil }; d.lineThrough = true
                default: guard !d.blink else { return nil }; d.blink = true
                }
                continue
            default: break
            }
            if let s = Self.parseTextDecorationStyle(t) {
                guard !sawStyle else { return nil }
                sawStyle = true
                d.style = s
            } else if let th = parseTextDecorationLength(t, allowFromFont: true) {
                guard !sawThickness else { return nil }
                sawThickness = true
                d.thickness = th
            } else if Self.isCurrentColorKeyword(t) {
                guard !sawColor else { return nil }
                sawColor = true
                d.color = nil
            } else if let c = parseColor(token) {
                guard !sawColor else { return nil }
                sawColor = true
                d.color = c
            } else {
                return nil
            }
        }
        return d
    }

    /// `none | [ <color>? && <length>{2,3} ]#` (TD3 §5): offsets, then an
    /// optional non-negative blur; no spread. nil = invalid.
    func parseTextShadowList(_ value: String) -> [CSSTextShadow]? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased() == "none" { return [] }
        var result: [CSSTextShadow] = []
        for layer in splitFunctionArguments(trimmed) {
            let tokens = tokenizeBoxShadowValue(layer.trimmingCharacters(in: .whitespacesAndNewlines))
            var lengths: [CGFloat] = []
            var shadow = CSSTextShadow()
            var sawColor = false
            var lengthsDone = false
            for token in tokens {
                if let px = parseStrictLength(token, allowNegative: true) {
                    // The lengths are one contiguous group (`<color>? && <length>{2,3}`).
                    guard !lengthsDone, lengths.count < 3 else { return nil }
                    lengths.append(px)
                } else {
                    if !lengths.isEmpty { lengthsDone = true }
                    guard !sawColor else { return nil }
                    sawColor = true
                    if Self.isCurrentColorKeyword(token) {
                        shadow.color = nil
                    } else if let c = parseColor(token) {
                        shadow.color = c
                    } else {
                        return nil
                    }
                }
            }
            guard lengths.count >= 2 else { return nil }
            shadow.offsetX = lengths[0]
            shadow.offsetY = lengths[1]
            if lengths.count == 3 {
                guard lengths[2] >= 0 else { return nil }
                shadow.blur = lengths[2]
            }
            result.append(shadow)
        }
        return result.isEmpty ? nil : result
    }

    public func parseOverflow(_ value: String) -> CSSOverflow {
        // `overflow` accepts two values (`overflow: hidden auto`); the longhands get
        // one each. Only the first token is meaningful for a single axis.
        let token = value.lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
            .first.map(String.init) ?? ""
        switch token {
        case "hidden": return .hidden
        // `overflow: clip` clips like `hidden` but never scrolls. a product site's `.tile-wrapper` uses it, and falling
        // through to `visible` let the hero's absolutely positioned image paint over the next section. Its own value
        // since it computes to `clip`, makes no BFC and is not a scroll container (`ResolvedStyle.isScrollContainer`).
        case "clip": return .clip
        case "scroll": return .scroll
        case "auto", "overlay": return .auto
        default: return .visible
        }
    }

    public func parseWhiteSpace(_ value: String) -> CSSWhiteSpace {
        switch value.lowercased() {
        case "nowrap": return .nowrap
        case "pre": return .pre
        case "pre-wrap": return .preWrap
        case "pre-line": return .preLine
        case "break-spaces": return .breakSpaces
        default: return .normal
        }
    }

    public func parseVisibility(_ value: String) -> CSSVisibility {
        switch value.lowercased() {
        case "hidden":
            return .hidden
        case "collapse":
            return .collapse
        default:
            return .visible
        }
    }

    public func parseObjectFit(_ value: String) -> CSSObjectFit {
        switch value.lowercased() {
        case "fill": return .fill
        case "cover": return .cover
        case "none": return .none
        case "scale-down": return .scaleDown
        default: return .contain
        }
    }

    public func parseScrollSnapType(_ value: String) -> CSSScrollSnapType {
        let parts = value.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard let axis = parts.first, axis != "none" else { return .none }
        let strictness: CSSScrollSnapStrictness = parts.contains("mandatory") ? .mandatory : .proximity
        switch axis {
        case "x": return .x(strictness: strictness)
        case "y": return .y(strictness: strictness)
        case "block": return .block(strictness: strictness)
        case "inline": return .inline(strictness: strictness)
        case "both": return .both(strictness: strictness)
        default: return .none
        }
    }

    /// One `scroll-margin` side (`<length>`) or `scroll-padding` side (`auto | <length-percentage [0,∞]>`):
    /// (value, is a percentage fraction), nil when invalid.
    func parseScrollSpacingValue(_ token: String, padding: Bool) -> (CGFloat, Bool)? {
        let t = token.lowercased()
        if padding && t == "auto" { return (0, false) }
        if padding, t.hasSuffix("%"), let f = parsePercentage(t) { return f >= 0 ? (f, true) : nil }
        if t == "0" { return (0, false) }
        guard let v = parseLength(t) else { return nil }
        if padding && v < 0 { return nil }
        return (v, false)
    }

    public func parseScrollSnapAlign(_ value: String) -> CSSScrollSnapAlign {
        let lower = value.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        // Takes the first value (block axis alignment)
        let first = lower.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? lower
        switch first {
        case "start": return .start
        case "end": return .end
        case "center": return .center
        case "none": return .none
        default: return .none
        }
    }

    public func parsePointerEvents(_ value: String) -> CSSPointerEvents {
        switch value.lowercased() {
        case "none": return .none
        default: return .auto
        }
    }

    public func parsePosition(_ value: String) -> CSSPosition {
        switch value.lowercased() {
        case "relative": return .relative
        case "absolute": return .absolute
        case "fixed": return .fixed
        case "sticky": return .sticky
        default: return .static
        }
    }

    /// a `transform`/`filter` value other than `none` — at least one `name(…)` function. The matrix may still be the
    /// identity (`translate(0)`, `brightness(1)`); the property is still set.
    static func isNonNoneFunctionList(_ value: String) -> Bool {
        let t = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty, t != "none" else { return false }
        return t.contains("(") && t.contains(")")
    }

    // `parseTransform` and its helpers moved to Style/CSSTransform.swift (`parseTransformList`).

    public func parseFlexDirection(_ value: String) -> CSSFlexDirection {
        switch value.lowercased() {
        case "row": return .row
        case "column": return .column
        case "row-reverse": return .rowReverse
        case "column-reverse": return .columnReverse
        // -webkit-box-orient values
        case "vertical": return .column
        case "horizontal": return .row
        default: return .row
        }
    }

    public func parseFlexWrap(_ value: String) -> CSSFlexWrap {
        switch value.lowercased() {
        case "wrap": return .wrap
        case "wrap-reverse": return .wrapReverse
        default: return .nowrap
        }
    }

    /// Box Alignment 3 §4: one keyword per value after dropping an `unsafe`/`safe` overflow position (both treated as
    /// the default, unsafe) and folding `first baseline` into `baseline`.
    static func alignmentKeyword(_ value: String) -> String {
        var words = value.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
        if words.count == 2, words[0] == "unsafe" || words[0] == "safe" { words.removeFirst() }
        if words.count == 2, words[1] == "baseline" {
            return words[0] == "first" ? "baseline" : (words[0] == "last" ? "last baseline" : "")
        }
        return words.count == 1 ? String(words[0]) : ""
    }

    public func parseJustifyContent(_ value: String) -> CSSJustifyContent {
        switch Self.alignmentKeyword(value) {
        case "flex-start": return .flexStart
        case "flex-end": return .flexEnd
        // Align 3 §6.1: `start`/`end` follow the writing mode and `left`/`right`
        // are physical — kept as computed (07-12).
        case "start": return .start
        case "end": return .end
        case "left": return .left
        case "right": return .right
        case "center": return .center
        case "space-between", "justify": return .spaceBetween
        case "space-around": return .spaceAround
        case "space-evenly": return .spaceEvenly
        default: return .flexStart
        }
    }

    public func parseAlignItems(_ value: String) -> CSSAlignItems {
        switch Self.alignmentKeyword(value) {
        case "flex-start": return .flexStart
        case "flex-end": return .flexEnd
        // Align 3 §6.1 / §9.1 (07-13, 07-14).
        case "start": return .start
        case "end": return .end
        case "self-start": return .selfStart
        case "self-end": return .selfEnd
        case "last baseline": return .lastBaseline
        case "center": return .center
        case "baseline": return .baseline
        case "stretch": return .stretch
        default: return .stretch
        }
    }

    public func parseBorder(_ value: String) -> CSSBorder {
        parseBorderShorthand(value) ?? CSSBorder()
    }

    /// `<line-width> || <line-style> || <color>` (Backgrounds 3 §4.4): each at
    /// most once, in any order, at least one. Anything else makes the whole
    /// shorthand invalid (`nil`).
    func parseBorderShorthand(_ value: String) -> CSSBorder? {
        let parts = Self.splitTopLevelComponents(value)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        var border = CSSBorder()
        var styleWasExplicit = false
        var widthWasExplicit = false
        var colorWasExplicit = false

        for part in parts {
            let lower = part.lowercased()
            if Self.borderStyleKeywords.contains(lower) {
                guard !styleWasExplicit else { return nil }
                border.style = lower
                styleWasExplicit = true
            } else if let width = parseLineWidth(part) {
                // `<line-width>` = thin | medium | thick | <length>
                guard !widthWasExplicit else { return nil }
                border.specifiedWidth = width
                widthWasExplicit = true
            } else if Self.isCurrentColorKeyword(part) || parseColor(part) != nil {
                guard !colorWasExplicit else { return nil }
                if let color = parseColor(part) { border.color = color }
                colorWasExplicit = true
            } else {
                return nil
            }
        }

        // Backgrounds 3 §3.4: an omitted component is reset to its initial value — `border-style: none` and
        // `border-width: medium` (3px). So `border: 1px #ccc` paints nothing and takes no room, and `border: solid` is
        // a 3px line (s19; it used to be 0). CSS 2.2 §8.5.1 then makes the *used* width 0 for `none`/`hidden`, which
        // `CSSBorder.width` does for us.
        if !widthWasExplicit { border.specifiedWidth = 3 }

        return border
    }

    /// `flex: none | [ <'flex-grow'> <'flex-shrink'>? || <'flex-basis'> ]` (Flexbox 1 §7.1.1). An omitted grow/shrink
    /// is 1 and an omitted basis is `0%` — WebKit's computed value for the spec's `0`; a percentage of an indefinite
    /// main size then behaves as `content` (§9.2.3), which is where the two differ. A unitless zero not preceded by two
    /// factors is a factor. Invalid values change nothing.
    private func parseFlexShorthand(_ value: String, style: inout ResolvedStyle) {
        let trimmed = value.trimmingCharacters(in: .whitespaces).lowercased()
        switch trimmed {
        case "none":
            // flex: none → 0 0 auto
            style.flexGrow = 0; style.flexShrink = 0; style.flexBasis = .auto
            return
        case "auto":
            // flex: auto → 1 1 auto
            style.flexGrow = 1; style.flexShrink = 1; style.flexBasis = .auto
            return
        case "initial":
            // flex: initial → 0 1 auto
            style.flexGrow = 0; style.flexShrink = 1; style.flexBasis = .auto
            return
        default:
            break
        }

        let parts = Self.splitTopLevelComponents(trimmed)
        guard (1...3).contains(parts.count) else { return }
        var grow: CGFloat?
        var shrink: CGFloat?
        var basis: CSSFlexBasis?
        var previousWasGrow = false
        for token in parts {
            if let n = Self.scanNumeric(token), n.unit.isEmpty {
                guard n.value >= 0 else { return }
                if grow == nil {
                    grow = CGFloat(n.value); previousWasGrow = true; continue
                }
                if shrink == nil, previousWasGrow {
                    shrink = CGFloat(n.value); previousWasGrow = false; continue
                }
                // A third number: only a unitless zero, as the basis.
                guard n.value == 0, basis == nil else { return }
                basis = .length(0); previousWasGrow = false; continue
            }
            guard basis == nil, let b = parseFlexBasisToken(token) else { return }
            basis = b
            previousWasGrow = false
        }
        style.flexGrow = grow ?? 1
        style.flexShrink = shrink ?? 1
        style.flexBasis = basis ?? .percent(0)
    }

    /// `flex-basis` longhand; an invalid value falls back to `auto` (as before).
    private func parseFlexBasis(_ value: String) -> CSSFlexBasis {
        parseFlexBasisToken(value) ?? .auto
    }

    /// `content | <'width'>`: `auto`, `content`, a percentage or a length.
    private func parseFlexBasisToken(_ value: String) -> CSSFlexBasis? {
        let trimmed = value.trimmingCharacters(in: .whitespaces).lowercased()
        if trimmed == "auto" { return .auto }
        if trimmed == "content" { return .content }
        if trimmed.hasSuffix("%"), let pct = Double(trimmed.dropLast()), pct >= 0 {
            return .percent(CGFloat(pct / 100.0))
        }
        if let length = parseLength(trimmed), length >= 0 {
            return .length(length)
        }
        return nil
    }

    enum InsetEdge { case top, right, bottom, left }

    static func edge(ofLonghand property: String) -> InsetEdge {
        if property.hasSuffix("top") { return .top }
        if property.hasSuffix("right") { return .right }
        if property.hasSuffix("bottom") { return .bottom }
        return .left
    }

    // MARK: - Strict <length-percentage> (Values 4 §5-6, §10)

    /// A parsed `<length-percentage>`.
    enum LengthPercentage {
        case px(CGFloat)
        /// A plain percentage, as a 0…1 fraction.
        case percent(CGFloat)
        /// A math function that still holds a percentage after every other unit
        /// was resolved against this element.
        case calc(CSSCalcValue)
    }

    /// Scans a single CSS numeric token — `<number>`, `<percentage>` or
    /// `<dimension>` — with Syntax 3 §4.3.12's number grammar (which, unlike
    /// `Double()`, rejects `nan`, `inf` and hex). Returns the number and the
    /// lowercased unit (`""` for a bare number, `"%"` for a percentage).
    static func scanNumeric(_ v: String) -> (value: Double, unit: String)? {
        let u = v.utf8
        var i = u.startIndex
        let end = u.endIndex
        func byte(_ k: String.Index) -> UInt8? { k < end ? u[k] : nil }
        func isDigit(_ b: UInt8?) -> Bool { b.map { $0 >= 48 && $0 <= 57 } ?? false }
        if let c = byte(i), c == 43 || c == 45 { i = u.index(after: i) }
        var digits = false
        while isDigit(byte(i)) { digits = true; i = u.index(after: i) }
        if byte(i) == 46 {
            let j = u.index(after: i)
            if isDigit(byte(j)) {
                i = j
                while isDigit(byte(i)) { i = u.index(after: i) }
                digits = true
            }
        }
        guard digits else { return nil }
        if let c = byte(i), c == 101 || c == 69 {
            var j = u.index(after: i)
            if let sgn = byte(j), sgn == 43 || sgn == 45 { j = u.index(after: j) }
            if isDigit(byte(j)) {
                while isDigit(byte(j)) { j = u.index(after: j) }
                i = j
            }
        }
        guard let n = Double(String(v[..<i])), n.isFinite else { return nil }
        let unit = v[i...]
        if unit.isEmpty { return (n, "") }
        if unit == "%" { return (n, "%") }
        guard unit.utf8.allSatisfy({ ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) }) else { return nil }
        return (n, unit.lowercased())
    }

    /// Parses a `<length-percentage>` strictly: a unitless number other than
    /// `0` is not a `<length>` (Values 4 §6 — the quirks-mode exception is the
    /// HTML parser rung's business), an unknown unit is invalid, and a negative
    /// value is invalid where the property's range is `[0,∞]` (§5-6). A math
    /// function is type-checked (§10.9) and its *result* is clamped to the
    /// range instead (§10.12). `nil` means the declaration is invalid.
    func parseLengthPercentage(_ token: String, allowNegative: Bool,
                               allowPercent: Bool = true) -> LengthPercentage? {
        // Style perf fix: a `0` / `<n>px` / `<n>%` token means the same on every element — memoised (the full parse
        // trims, lowercases, scans, builds a `Double` from a substring and then runs `parseLength` again: ≈ 1–3 µs per
        // margin/padding side per element).
        guard !Self.lengthPercentageMemoLegacy, Self.isContextFreeLengthToken(token) else {
            return parseLengthPercentageUncached(token, allowNegative: allowNegative, allowPercent: allowPercent)
        }
        let key = LengthPercentageKey(token: token, allowNegative: allowNegative, allowPercent: allowPercent)
        if let hit = Self.lengthPercentageMemo.withLock({ $0[key] }) { return hit }
        let result = parseLengthPercentageUncached(token, allowNegative: allowNegative, allowPercent: allowPercent)
        Self.lengthPercentageMemo.withLock { memo in
            if memo.count >= 8192 { memo.removeAll(keepingCapacity: true) }
            memo[key] = result
        }
        return result
    }

    private struct LengthPercentageKey: Hashable, Sendable {
        let token: String
        let allowNegative: Bool
        let allowPercent: Bool
    }
    private static let lengthPercentageMemo = Mutex<[LengthPercentageKey: LengthPercentage?]>([:])
    /// `HYDRADOM_STYLE_LENGTH_MEMO_LEGACY=1`: parse every token every time (A/B).
    nonisolated(unsafe) static var lengthPercentageMemoLegacy =
        ProcessInfo.processInfo.environment["HYDRADOM_STYLE_LENGTH_MEMO_LEGACY"] == "1"

    /// `0`, a number, `<number>px` or `<number>%` (ASCII, any case, around ASCII
    /// white space): a token whose parse reads nothing of the element's context.
    static func isContextFreeLengthToken(_ token: String) -> Bool {
        var t = token
        return t.withUTF8 { b in
            var lo = 0, hi = b.count
            func isSpace(_ c: UInt8) -> Bool { c == 0x20 || (c >= 0x09 && c <= 0x0D) }
            while lo < hi, isSpace(b[lo]) { lo += 1 }
            while hi > lo, isSpace(b[hi - 1]) { hi -= 1 }
            guard lo < hi, hi - lo <= 24 else { return false }
            // Unit: `%`, `px` or none.
            var end = hi
            if b[end - 1] == 0x25 { end -= 1 }
            else if end - lo >= 3, b[end - 1] | 0x20 == 0x78, b[end - 2] | 0x20 == 0x70 { end -= 2 }
            var digits = false
            for k in lo..<end {
                let c = b[k]
                if c >= 0x30 && c <= 0x39 { digits = true; continue }
                if c == 0x2E || c == 0x2B || c == 0x2D || c | 0x20 == 0x65 { continue }   // . + - e
                return false
            }
            return digits
        }
    }

    /// The `<length-percentage>` parse itself (`parseLengthPercentage`).
    private func parseLengthPercentageUncached(_ token: String, allowNegative: Bool,
                                               allowPercent: Bool) -> LengthPercentage? {
        let v = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !v.isEmpty else { return nil }
        if CSSCalc.isMathFunction(v) {
            guard let r = CSSCalc.evaluate(v, accepts: allowPercent ? [.length, .percent] : [.length],
                                           percentAs: allowPercent ? .length : nil,
                                           resolve: pxForCalcDimension) else { return nil }
            if r.value.isConstant {
                let px = CGFloat(r.value.evaluate(percentBase: 0) ?? 0)
                return .px(allowNegative ? px : Swift.max(0, px))
            }
            if let lin = r.value.linearParts, lin.scalar == 0, allowNegative || lin.percent >= 0 {
                return .percent(CGFloat(lin.percent / 100))
            }
            return .calc(allowNegative ? r.value
                         : .function("max", [.linear(scalar: 0, percent: 0), r.value]))
        }
        guard let (n, unit) = Self.scanNumeric(v), allowNegative || n >= 0 else { return nil }
        switch unit {
        case "%":
            return allowPercent ? .percent(CGFloat(n / 100)) : nil
        case "":
            return n == 0 ? .px(0) : nil
        default:
            guard CSSCalc.lengthUnits.contains(unit) else { return nil }
            // The cached resolver for the common units; the table for the rest.
            if let px = parseLength(v) { return .px(px) }
            return pxForCalcDimension(n, unit).map { .px(CGFloat($0)) }
        }
    }

    /// A strict `<length>` (no percentage) in px, `nil` when invalid.
    func parseStrictLength(_ token: String, allowNegative: Bool) -> CGFloat? {
        guard case .px(let px)? = parseLengthPercentage(token, allowNegative: allowNegative,
                                                        allowPercent: false) else { return nil }
        return px
    }

    /// One padding/margin side: its px (0 while a percentage waits for layout),
    /// its percentage fraction and its percentage-bearing `calc()`.
    typealias BoxEdge = (px: CGFloat, percent: CGFloat?, calc: CSSCalcValue?)

    func parseBoxEdge(_ token: String, allowNegative: Bool) -> BoxEdge? {
        switch parseLengthPercentage(token, allowNegative: allowNegative) {
        case .px(let px)?: return (px, nil, nil)
        case .percent(let f)?: return (0, f, nil)
        case .calc(let c)?: return (0, nil, c)
        case nil: return nil
        }
    }

    /// `auto | <length-percentage>`; `auto` has no length of its own.
    func parseMarginEdge(_ token: String) -> BoxEdge? {
        if Self.isAutoKeyword(token) { return (0, nil, nil) }
        return parseBoxEdge(token, allowNegative: true)
    }

    /// Apply one inset value (`auto | <length-percentage>`, CSS Position 3 §3)
    /// to a physical edge. Returns `false` without writing when invalid.
    @discardableResult
    func applyInsetEdge(_ value: String, edge: InsetEdge, style: inout ResolvedStyle) -> Bool {
        guard let inset = parseInset(value) else { return false }
        setInset(inset, edge: edge, style: &style)
        return true
    }

    /// One inset value: `auto` → all nil; a length → px; a percentage → the fraction; a `calc()` that still holds a
    /// percentage → the expression, resolved by layout against the containing block.
    typealias InsetValue = (px: CGFloat?, percent: CGFloat?, calc: CSSCalcValue?)

    func parseInset(_ value: String) -> InsetValue? {
        if Self.isAutoKeyword(value) { return (nil, nil, nil) }
        switch parseLengthPercentage(value, allowNegative: true) {
        case .px(let px)?: return (px, nil, nil)
        case .percent(let f)?: return (nil, f, nil)
        case .calc(let c)?: return (nil, nil, c)
        case nil: return nil
        }
    }

    /// Write one physical inset. A physical `left`/`right` replaces whatever
    /// logical inline inset was mapped onto that side (`logicalBit` is that
    /// logical side's bit when the write *is* the logical one).
    func setInset(_ inset: InsetValue, edge: InsetEdge, style: inout ResolvedStyle,
                  logicalBit: UInt8 = 0) {
        switch edge {
        case .top:
            style.top = inset.px; style.topPercent = inset.percent; style.setInsetCalc(side: 0, inset.calc)
        case .right:
            style.right = inset.px; style.rightPercent = inset.percent; style.setInsetCalc(side: 1, inset.calc)
        case .bottom:
            style.bottom = inset.px; style.bottomPercent = inset.percent; style.setInsetCalc(side: 2, inset.calc)
        case .left:
            style.left = inset.px; style.leftPercent = inset.percent; style.setInsetCalc(side: 3, inset.calc)
        }
        if edge == .left || edge == .right {
            // The logical side that currently lives on this physical side.
            let rtl = style.direction == .rtl
            let occupant: UInt8 = (edge == .left) != rtl ? 1 : 2
            style.logicalInlineInsets &= ~occupant
            style.logicalInlineInsets |= logicalBit
        }
    }

    /// `inset-inline-start` (`end == false`) / `inset-inline-end`: `left` /
    /// `right` in ltr, `right` / `left` in rtl (Logical 1 §4.3), for the
    /// direction known now; `ResolvedStyle.direction` moves it if that changes.
    func applyLogicalInlineInset(_ inset: InsetValue, end: Bool, style: inout ResolvedStyle) {
        let rtl = style.direction == .rtl
        let edge: InsetEdge = end != rtl ? .right : .left
        setInset(inset, edge: edge, style: &style, logicalBit: end ? 2 : 1)
    }

    /// One side of `padding` / `padding-*` (and every logical alias, which
    /// reaches here through `apply`). Returns `false` without writing when the
    /// value is not a non-negative `<length-percentage>`.
    @discardableResult
    func applyPaddingEdge(_ token: String, edge: InsetEdge, style: inout ResolvedStyle) -> Bool {
        guard let e = parseBoxEdge(token, allowNegative: false) else { return false }
        setPadding(e, edge: edge, style: &style)
        return true
    }

    func setPadding(_ e: BoxEdge, edge: InsetEdge, style: inout ResolvedStyle) {
        switch edge {
        case .top:
            style.padding.top = e.px; style.paddingPercent.top = e.percent; style.paddingPercent.topCalc = e.calc
        case .right:
            style.padding.right = e.px; style.paddingPercent.right = e.percent; style.paddingPercent.rightCalc = e.calc
        case .bottom:
            style.padding.bottom = e.px; style.paddingPercent.bottom = e.percent; style.paddingPercent.bottomCalc = e.calc
        case .left:
            style.padding.left = e.px; style.paddingPercent.left = e.percent; style.paddingPercent.leftCalc = e.calc
        }
    }

    func setMargin(_ e: BoxEdge, edge: InsetEdge, style: inout ResolvedStyle) {
        switch edge {
        case .top:
            style.margin.top = e.px; style.marginPercent.top = e.percent; style.marginPercent.topCalc = e.calc
            style.uaQuirkyMargins &= ~1   // an author margin is not quirky
        case .right:
            style.margin.right = e.px; style.marginPercent.right = e.percent; style.marginPercent.rightCalc = e.calc
        case .bottom:
            style.margin.bottom = e.px; style.marginPercent.bottom = e.percent; style.marginPercent.bottomCalc = e.calc
            style.uaQuirkyMargins &= ~2
        case .left:
            style.margin.left = e.px; style.marginPercent.left = e.percent; style.marginPercent.leftCalc = e.calc
        }
    }

    // MARK: - Sizing properties (CSS 2.2 §10.2/§10.4/§10.5/§10.7, Sizing 3 §5.1)

    /// Where one sizing property keeps its length, percentage, percentage-
    /// bearing math expression and intrinsic keyword.
    struct SizeSlots {
        let px: WritableKeyPath<ResolvedStyle, CGFloat?>
        let percent: WritableKeyPath<ResolvedStyle, CGFloat?>
        let calc: WritableKeyPath<ResolvedStyle, String?>
        let sizing: WritableKeyPath<ResolvedStyle, CSSIntrinsicSize?>?
        /// The property's own "no constraint" keyword: `auto` or `none`.
        let emptyKeyword: String
    }

    static let widthSlots = SizeSlots(px: \.width, percent: \.widthPercent, calc: \.widthCalcExpr,
                                      sizing: \.widthSizing, emptyKeyword: "auto")
    static let heightSlots = SizeSlots(px: \.height, percent: \.heightPercent, calc: \.heightCalcExpr,
                                       sizing: \.heightSizing, emptyKeyword: "auto")
    static let minWidthSlots = SizeSlots(px: \.minWidth, percent: \.minWidthPercent, calc: \.minWidthCalcExpr,
                                         sizing: \.minWidthSizing, emptyKeyword: "auto")
    static let maxWidthSlots = SizeSlots(px: \.maxWidth, percent: \.maxWidthPercent, calc: \.maxWidthCalcExpr,
                                         sizing: \.maxWidthSizing, emptyKeyword: "none")
    static let minHeightSlots = SizeSlots(px: \.minHeight, percent: \.minHeightPercent, calc: \.minHeightCalcExpr,
                                          sizing: nil, emptyKeyword: "auto")
    static let maxHeightSlots = SizeSlots(px: \.maxHeight, percent: \.maxHeightPercent, calc: \.maxHeightCalcExpr,
                                          sizing: nil, emptyKeyword: "none")

    /// Sizing keywords WebKit accepts that we lay out as the empty keyword
    /// (`auto`/`none`): the `-webkit-fill-available` stretch and its legacy
    /// `intrinsic` / `min-intrinsic` spellings.
    static let fillAvailableLegacy = ProcessInfo.processInfo.environment["HYDRADOM_FILL_AVAILABLE_LEGACY"] == "1"
    static let passiveSizeKeywords: Set<String> = [
        "-webkit-fill-available", "intrinsic", "min-intrinsic",
    ]

    /// `width`/`height`/`min-*`/`max-*`. Parses the whole value, then writes
    /// all four slots, so an invalid value (`width: bogus`, `width: 50`,
    /// `width: -10px`, `width: calc(100px + 20)`) returns `false` untouched.
    func applySize(_ value: String, _ slots: SizeSlots, style: inout ResolvedStyle) -> Bool {
        var v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // `min-height: -webkit-fill-available` (the iOS "full visible height" idiom; a social site's screens): WebKit
        // resolves it against the available height of its containing block chain, which for the usual auto-height chain
        // under the viewport is the viewport height. We use the viewport height; height and the other properties keep
        // ignoring the keyword. `HYDRADOM_FILL_AVAILABLE_LEGACY=1` = ignored everywhere.
        if v == "-webkit-fill-available", slots.px == \ResolvedStyle.minHeight, !Self.fillAvailableLegacy { v = "100vh" }
        var px: CGFloat? = nil
        var percent: CGFloat? = nil
        var calc: String? = nil
        var sizing: CSSIntrinsicSize? = nil
        if v == slots.emptyKeyword || Self.passiveSizeKeywords.contains(v) {
            // no constraint
        } else if let keyword = Self.intrinsicSizeKeyword(v) {
            sizing = keyword
        } else {
            switch parseLengthPercentage(v, allowNegative: false) {
            case .px(let p)?: px = p
            case .percent(let f)?: percent = f
            case .calc(let c)?: calc = c.serialized(unit: "px")
            case nil: return false
            }
        }
        style[keyPath: slots.px] = px
        style[keyPath: slots.percent] = percent
        style[keyPath: slots.calc] = calc
        if let s = slots.sizing { style[keyPath: s] = sizing }
        return true
    }

    /// The intrinsic sizing keywords WebKit accepts on the sizing properties —
    /// unprefixed and `-webkit-` only (`-moz-fit-content` is invalid there).
    static func intrinsicSizeKeyword(_ v: String) -> CSSIntrinsicSize? {
        switch v {
        case "min-content", "-webkit-min-content": return .minContent
        case "max-content", "-webkit-max-content": return .maxContent
        case "fit-content", "-webkit-fit-content": return .fitContent
        default: return nil
        }
    }

    /// Re-enters `apply` for one physical longhand. The logical axis shorthands
    /// use it so each side goes through the real property parser rather than a
    /// hand-rolled copy of it.
    @discardableResult
    private func applySub(_ property: String, _ value: String, to style: inout ResolvedStyle) -> Bool {
        let property = Self.logicalToPhysical[property] ?? property
        return applyProperty(property, value.trimmingCharacters(in: .whitespacesAndNewlines), to: &style)
    }

    /// A two-value logical axis shorthand (`margin-block`, `padding-inline`,
    /// `border-inline-width`, …): one component sets both sides of the axis, two
    /// set block/inline-start then -end (CSS Logical 1 §4.3).
    /// All-or-nothing: an invalid component leaves both sides untouched.
    private func applyAxisPair(_ value: String, startProperty: String, endProperty: String,
                               style: inout ResolvedStyle) -> Bool {
        let parts = Self.splitTopLevelComponents(value)
        guard let first = parts.first, parts.count <= 2 else { return false }
        var scratch = style
        guard applySub(startProperty, first, to: &scratch),
              applySub(endProperty, parts.count > 1 ? parts[1] : first, to: &scratch) else { return false }
        style = scratch
        return true
    }

    private func parseFlexFlow(_ value: String, style: inout ResolvedStyle) {
        let parts = value.lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        for part in parts {
            switch part {
            case "row": style.flexDirection = .row
            case "column": style.flexDirection = .column
            case "row-reverse": style.flexDirection = .rowReverse
            case "column-reverse": style.flexDirection = .columnReverse
            case "nowrap": style.flexWrap = .nowrap
            case "wrap": style.flexWrap = .wrap
            case "wrap-reverse": style.flexWrap = .wrapReverse
            default: break
            }
        }
    }

    private func parseAlignSelf(_ value: String) -> CSSAlignSelf {
        switch Self.alignmentKeyword(value) {
        case "flex-start": return .flexStart
        case "flex-end": return .flexEnd
        // Align 3 §6.1 / §9.1.
        case "start": return .start
        case "end": return .end
        case "self-start": return .selfStart
        case "self-end": return .selfEnd
        case "last baseline": return .lastBaseline
        case "center": return .center
        case "baseline": return .baseline
        case "stretch": return .stretch
        default: return .auto
        }
    }

    private func parseAlignContent(_ value: String) -> CSSAlignContent {
        switch Self.alignmentKeyword(value) {
        case "flex-start": return .flexStart
        case "flex-end": return .flexEnd
        case "start": return .start   // follows the writing mode
        case "end": return .end
        case "center": return .center
        case "space-between": return .spaceBetween
        case "space-around": return .spaceAround
        case "space-evenly": return .spaceEvenly
        case "stretch": return .stretch
        default: return .stretch
        }
    }

    /// `gap: <row-gap> <column-gap>?` (Box Alignment 3 §8.4), all or nothing.
    private func parseGap(_ value: String, style: inout ResolvedStyle) -> Bool {
        let parts = Self.splitTopLevelComponents(value)
        guard (1...2).contains(parts.count), let row = parseGapValue(parts[0]),
              let col = parts.count == 2 ? parseGapValue(parts[1]) : row else { return false }
        style.rowGap = row.px
        style.rowGapPercent = row.percent
        style.columnGap = col.px
        style.columnGapPercent = col.percent
        style.gap = col.px
        return true
    }

    /// One `row-gap` / `column-gap` value: a length, or a percentage kept as a
    /// fraction for layout to resolve against the container (Align 3 §8.3).
    func parseGapValue(_ token: String) -> (px: CGFloat, percent: CGFloat?)? {
        if case .percent(let f)? = parseLengthPercentage(token, allowNegative: false) {
            return (0, f)
        }
        return parseGapComponent(token).map { ($0, nil) }
    }

    /// `normal | <length-percentage [0,∞]>`. `normal` is 0 outside multicol; a
    /// percentage keeps the old approximation (it has no basis here yet).
    func parseGapComponent(_ token: String) -> CGFloat? {
        if token.lowercased() == "normal" { return 0 }
        switch parseLengthPercentage(token, allowNegative: false) {
        case .px(let px)?: return px
        case .percent(let f)?: return f * 100
        case .calc(let c)?: return c.evaluate(percentBase: 100).map { CGFloat($0) }
        case nil: return nil
        }
    }

    /// `auto || <ratio>`; nil for an invalid value (the declaration is dropped).
    /// A `<ratio>` is `<number [0,∞]> [ / <number [0,∞]> ]?`; a degenerate ratio
    /// (a zero on either side) behaves as `auto`.
    private func parseAspectRatioValue(_ value: String) -> (ratio: CGFloat?, auto: Bool)? {
        var t = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.isEmpty { return nil }
        var auto = false
        if t == "auto" { return (nil, true) }
        if t.hasPrefix("auto") && t.count > 4 && (t.dropFirst(4).first?.isWhitespace ?? false) {
            auto = true
            t = String(t.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        } else if t.hasSuffix("auto") && t.count > 4 && (t.dropLast(4).last?.isWhitespace ?? false) {
            auto = true
            t = String(t.dropLast(4)).trimmingCharacters(in: .whitespaces)
        }
        let parts = t.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 1 || parts.count == 2,
              let a = Double(parts[0]), a >= 0, a.isFinite else { return nil }
        var b = 1.0
        if parts.count == 2 {
            guard let d = Double(parts[1]), d >= 0, d.isFinite else { return nil }
            b = d
        }
        guard a > 0, b > 0 else { return (nil, auto) }
        return (CGFloat(a / b), auto)
    }

    /// The used `line-height` of a `<number>` (CSS 2.2 §10.8.1: the number times the element's own font-size), as
    /// WebKit computes it. WebKit stores a number as a percentage `Length` (`number * 100`, a float) and
    /// `RenderStyle::computeLineHeight` returns `minimumValueForLength(length,
    /// LayoutUnit(computedFontSize())).toInt()`: the font size truncated to a 1/64 px LayoutUnit, multiplied in float,
    /// truncated to a whole pixel. So a 16pt (21.333 px) font with `line-height: 1.5` has 31 px lines, not 32 (threes
    /// `td.team-spacer`), and 15px × 1.3 is 19. A `<length>`/`<percentage>` line-height is a computed length and keeps
    /// its fraction (`150%` / `1.5em` of the same font: 32).
    static func usedLineHeight(multiplier: CGFloat, fontSize: CGFloat) -> CGFloat {
        guard multiplier > 0, fontSize > 0 else { return 0 }
        let fontLayoutUnit = Float((fontSize * 64).rounded(.towardZero) / 64)
        let percent = Float(Double(multiplier) * 100)
        return CGFloat((fontLayoutUnit * percent / 100).rounded(.towardZero))
    }

    /// Parses a line-height CSS value and applies it to the style.
    /// Handles "normal", absolute units (px/em/rem/pt/%), and unitless
    /// multipliers (which are stored as `lineHeightMultiplier` for correct
    /// CSS inheritance behavior).
    /// `normal | <number [0,∞]> | <length-percentage [0,∞]>` (CSS 2.2
    /// §10.8.1). Returns `false` — writing nothing — for anything else.
    @discardableResult
    private func parseLineHeightValue(_ value: String, style: inout ResolvedStyle) -> Bool {
        let lhv = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fontSize = style.fontSize ?? emBase
        if lhv == "normal" {
            style.lineHeight = nil
            style.lineHeightMultiplier = nil
            // `normal` is a real computed value, not "unset": it must block the
            // parent's line-height from being inherited (UA form controls).
            style.lineHeightIsNormal = true
            return true
        }
        if CSSCalc.isMathFunction(lhv) {
            // A `<number>`-typed expression is a multiplier; a length or a
            // percentage (of the element's own font-size) is a length.
            guard let r = CSSCalc.evaluate(lhv, accepts: [.number, .length, .percent], percentAs: .length,
                                           resolve: pxForCalcDimension),
                  let raw = r.value.evaluate(percentBase: Double(fontSize)) else { return false }
            let v = Swift.max(0, CGFloat(raw))
            if r.type == .number {
                style.lineHeightMultiplier = v
                style.lineHeight = Self.usedLineHeight(multiplier: v, fontSize: fontSize)
            } else {
                style.lineHeight = v
                style.lineHeightMultiplier = nil
            }
            style.lineHeightIsNormal = false
            return true
        }
        guard let (n, unit) = Self.scanNumeric(lhv), n >= 0 else { return false }
        if unit == "" {
            if n > 0 {
                style.lineHeightMultiplier = CGFloat(n)
                style.lineHeight = Self.usedLineHeight(multiplier: CGFloat(n), fontSize: fontSize)
            } else {
                style.lineHeight = 0
                style.lineHeightMultiplier = nil
            }
            style.lineHeightIsNormal = false
            return true
        }
        guard unit == "%" || CSSCalc.lengthUnits.contains(unit) else { return false }
        if unit == "%" {
            // Percentage line-height is relative to the element's own font-size and
            // is inherited as the computed length (not as a multiplier).
            style.lineHeight = CGFloat(n / 100) * fontSize
            style.lineHeightMultiplier = nil
        } else if lhv.hasSuffix("px") || lhv.hasSuffix("em") || lhv.hasSuffix("rem") || lhv.hasSuffix("pt") {
            // The *computed* value of a `<length>` line-height keeps its
            // fraction — `line-height: 14pt` computes to 18.666666px, which is
            // what `getComputedStyle` reports (47 elements of CSSLayoutTest
            // said 18px here). This used to `floor()` so that the line *box*
            // came out at WebKit's integer height; the line-box rounding in
            // layout already produces that, and dropping the floor left every
            // box on CSSLayoutTest where it was.
            guard let v = parseLength(lhv) else { return false }
            style.lineHeight = v
            style.lineHeightMultiplier = nil
        } else {
            guard case .px(let v)? = parseLengthPercentage(lhv, allowNegative: false) else { return false }
            style.lineHeight = v
            style.lineHeightMultiplier = nil
        }
        style.lineHeightIsNormal = false
        return true
    }

    func parseFontShorthand(_ value: String, style: inout ResolvedStyle) {
        // CSS font shorthand: [font-style] [font-variant] [font-weight] [font-stretch] font-size [/ line-height]
        // font-family e.g. font: italic small-caps 700 16px/1.4 "a brand variable font", Arial, sans-serif
        //      font: 700 30px / 1.08 Georgia, "Times New Roman", serif;
        let tokens = value
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return }

        // Pre-size token sets (style, variant, weight, stretch come before size)
        let fontStyleKeywords: Set<String> = ["italic", "oblique"]
        let fontVariantKeywords: Set<String> = ["small-caps"]
        let fontWeightKeywords: Set<String> = ["bold", "bolder", "lighter"]
        let fontWeightNumbers: Set<String> = ["100", "200", "300", "400", "500", "600", "700", "800", "900"]
        let fontStretchKeywords: Set<String> = [
            "ultra-condensed", "extra-condensed", "condensed", "semi-condensed",
            "semi-expanded", "expanded", "extra-expanded", "ultra-expanded"
        ]

        func isPreSizeToken(_ token: String) -> Bool {
            let lower = token.lowercased()
            return lower == "normal" ||
                   fontStyleKeywords.contains(lower) ||
                   fontVariantKeywords.contains(lower) ||
                   fontWeightKeywords.contains(lower) ||
                   fontWeightNumbers.contains(lower) ||
                   (Double(lower).map { $0 >= 1 && $0 <= 1000 } ?? false) ||   // 350
                   fontStretchKeywords.contains(lower)
        }

        // Find the size token by skipping pre-size tokens
        var foundSizeIndex: Int?
        for (idx, token) in tokens.enumerated() {
            if !isPreSizeToken(token) {
                foundSizeIndex = idx
                break
            }
        }
        guard let sizeIndex = foundSizeIndex else { return }

        // The shorthand is only valid if the token in the size slot really is a
        // <font-size> (possibly with an attached `/<line-height>`); `font: menu`
        // and other system-font keywords are left alone rather than wiping the
        // element's font.
        let sizeSlot = tokens[sizeIndex]
        let sizeOnly = sizeSlot.contains("/") ? String(sizeSlot.split(separator: "/")[0]) : sizeSlot
        guard parseFontSize(sizeOnly) != nil else { return }

        // Fonts 4 §2.8: "values for properties that are not given are set to
        // their initial values" — font-style, font-variant, font-weight,
        // font-stretch and, crucially, line-height. Without this a preceding
        // `line-height: 40px` survived a later `font: 10px monospace`.
        style.fontStyle = "normal"
        style.fontWeight = .regular
        style.fontWeightNumber = 400   // explicit reset
        style.fontStretch = 100          // nil would mean "inherit"
        parseLineHeightValue("normal", style: &style)
        // (font-variant / font-stretch are not modelled in ResolvedStyle, so
        // there is nothing of theirs to reset.)

        // Parse style/variant/weight from pre-size tokens
        for token in tokens[..<sizeIndex] {
            let lower = token.lowercased()
            if fontStyleKeywords.contains(lower) {
                style.fontStyle = "italic"
            } else if lower == "normal" {
                // `normal` in a pre-size slot is already the reset value for
                // whichever of style/variant/weight/stretch it belongs to.
                continue
            } else if let stretch = ResolvedStyle.fontStretchKeywords[lower] {
                style.fontStretch = stretch
            } else if lower != "bolder", lower != "lighter", let n = Self.parseFontWeightNumber(lower) {
                style.fontWeight = ResolvedStyle.fontWeight(fromCSSNumber: n)
                style.fontWeightNumber = Int16(n)
            }
        }

        // Parse font-size and optional line-height
        var familyStartIndex = sizeIndex + 1
        let sizeToken = tokens[sizeIndex]
        if sizeToken.contains("/") {
            // "16px/1.4" combined form
            let parts = sizeToken.split(separator: "/").map(String.init)
            if let size = parts.first, let parsed = parseFontSize(size) {
                style.fontSize = parsed
                style.fontSizeKeyword = Self.fontSizeKind(size)
            }
            if parts.count > 1 {
                parseLineHeightValue(parts[1], style: &style)
            }
        } else if let parsed = parseFontSize(sizeToken) {
            style.fontSize = parsed
            style.fontSizeKeyword = Self.fontSizeKind(sizeToken)
            // Check for line-height: "30px / 1.08" or "30px /1.08"
            if sizeIndex + 1 < tokens.count {
                let nextToken = tokens[sizeIndex + 1]
                if nextToken == "/" {
                    // "30px / 1.08" — slash is its own token
                    if sizeIndex + 2 < tokens.count {
                        parseLineHeightValue(tokens[sizeIndex + 2], style: &style)
                        familyStartIndex = sizeIndex + 3
                    } else {
                        familyStartIndex = sizeIndex + 2
                    }
                } else if nextToken.hasPrefix("/") {
                    // "30px /1.08" — slash attached to line-height
                    let lhToken = String(nextToken.dropFirst())
                    parseLineHeightValue(lhToken, style: &style)
                    familyStartIndex = sizeIndex + 2
                }
            }
        }

        // Parse font-family from remaining tokens
        if familyStartIndex < tokens.count {
            let family = tokens[familyStartIndex...].joined(separator: " ")
            if !family.isEmpty {
                style.fontFamily = family
            }
        }
    }

    // MARK: - Background Shorthand Tokenizer

    /// Splits a CSS background shorthand value into individual tokens,
    /// keeping functional notation (e.g. `rgb(...)`, `linear-gradient(...)`, `url(...)`)
    /// as single tokens.
    private func tokenizeBackgroundShorthand(_ value: String) -> [String] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var tokens: [String] = []
        var current = ""
        var depth = 0

        for ch in trimmed {
            if ch == "(" {
                depth += 1
                current.append(ch)
            } else if ch == ")" {
                depth -= 1
                current.append(ch)
            } else if ch == "/" && depth == 0 {
                // Slash separates position from size
                if !current.trimmingCharacters(in: .whitespaces).isEmpty {
                    tokens.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                }
                tokens.append("/")
            } else if ch.isWhitespace && depth == 0 {
                if !current.trimmingCharacters(in: .whitespaces).isEmpty {
                    tokens.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            tokens.append(current.trimmingCharacters(in: .whitespaces))
        }
        return tokens
    }

    // MARK: - Color Parsing

    /// Parses `linear-gradient(...)` and `radial-gradient(...)` (plus `-webkit-`
    /// prefixed forms). Only the first gradient of a multi-layer background is used.
    public func parseLinearGradient(_ value: String) -> CSSLinearGradient? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // conic gradients exist only as a spec.
        if trimmed.range(of: "conic-gradient(", options: .caseInsensitive) != nil {
            return conicGradientLayer(trimmed)
        }
        let isRadial: Bool
        var isRepeating = false
        let gradientRange: Range<String.Index>
        if let r = trimmed.range(of: "repeating-linear-gradient(", options: .caseInsensitive) {
            gradientRange = r
            isRadial = false
            isRepeating = true
        } else if let r = trimmed.range(of: "repeating-radial-gradient(", options: .caseInsensitive) {
            gradientRange = r
            isRadial = true
            isRepeating = true
        } else if let r = trimmed.range(of: "linear-gradient(", options: .caseInsensitive) {
            gradientRange = r
            isRadial = false
        } else if let r = trimmed.range(of: "radial-gradient(", options: .caseInsensitive) {
            gradientRange = r
            isRadial = true
        } else {
            return nil
        }

        // Find the matching close paren for this gradient (multi-layer backgrounds
        // may have several gradients; `lastIndex(of: ")")` would over-run).
        var depth = 1
        var cursor = gradientRange.upperBound
        while cursor < trimmed.endIndex {
            let ch = trimmed[cursor]
            if ch == "(" { depth += 1 }
            if ch == ")" {
                depth -= 1
                if depth == 0 { break }
            }
            cursor = trimmed.index(after: cursor)
        }
        guard cursor < trimmed.endIndex else { return nil }
        let closeParen = cursor

        let argsStart = gradientRange.upperBound
        guard argsStart <= closeParen else { return nil }
        let argsString = String(trimmed[argsStart..<closeParen])
        let arguments = splitFunctionArguments(argsString).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }

        guard !arguments.isEmpty else { return nil }

        var startPoint: UnitPoint = .top
        var endPoint: UnitPoint = .bottom
        var colorArgs = arguments
        var kind: CSSGradientKind = .linear

        if isRadial {
            // Optional shape/size/position descriptor: "circle", "ellipse at center",
            // "closest-side", "farthest-corner at 50% 50%", "100px 50px at 20% 30%", ...
            let first = arguments[0].lowercased()
            let looksLikeDescriptor = parseGradientColorStop(arguments[0]) == nil ||
                first.hasPrefix("circle") || first.hasPrefix("ellipse") ||
                first.hasPrefix("closest-") || first.hasPrefix("farthest-") || first.hasPrefix("at ")
            var descriptor = ""
            if looksLikeDescriptor {
                descriptor = first
                colorArgs.removeFirst()
            }
            let geometry = Self.radialGeometry(descriptor: descriptor)
            kind = .radial(circle: geometry.circle)
            startPoint = geometry.center
            endPoint = geometry.edge
        } else if let direction = parseLinearGradientDirection(arguments[0]) {
            startPoint = direction.start
            endPoint = direction.end
            colorArgs.removeFirst()
        }

        var colors: [Color] = []
        var rawLocations: [CGFloat?] = []
        for arg in colorArgs {
            guard let stop = parseGradientStop(arg) else { continue }
            colors.append(stop.color)
            rawLocations.append(stop.position)
            // Double-position stops ("red 20% 40%") produce a hard stop.
            if let second = stop.secondPosition {
                colors.append(stop.color)
                rawLocations.append(second)
            }
        }
        guard colors.count >= 2 else { return nil }

        var locations = Self.fillGradientLocations(rawLocations)
        if isRepeating {
            (colors, locations) = Self.tileRepeatingStops(colors: colors, locations: locations)
        }

        var result = CSSLinearGradient(
            colors: colors,
            startPoint: startPoint,
            endPoint: endPoint,
            locations: locations,
            kind: kind
        )
        // the gradient as specified, for the CoreGraphics painter and the computed-style serialiser. The function text
        // starts at its `repeating-` / `-webkit-` prefix.
        var fnStart = gradientRange.lowerBound
        for prefix in ["repeating-", "-webkit-"] {
            if let r = trimmed.range(of: prefix, options: [.caseInsensitive, .backwards],
                                     range: trimmed.startIndex..<fnStart), r.upperBound == fnStart {
                fnStart = r.lowerBound
            }
        }
        result.spec = parseGradientSpec(String(trimmed[fnStart...closeParen]))
        return result
    }

    /// `repeating-*-gradient` has no CAGradientLayer equivalent, so the stop list is
    /// tiled across 0...1 at the period given by the last declared stop.
    static func tileRepeatingStops(colors: [Color], locations: [CGFloat]) -> ([Color], [CGFloat]) {
        guard let period = locations.last, period > 0.0001, period < 0.999 else {
            return (colors, locations)
        }
        var outColors: [Color] = []
        var outLocations: [CGFloat] = []
        var offset: CGFloat = 0
        var guardCount = 0
        while offset < 1.0 && guardCount < 64 {
            for (i, c) in colors.enumerated() {
                let loc = offset + locations[i]
                if loc > 1.0 { break }
                // Duplicate locations are kept: CAGradientLayer reads two stops at
                // the same offset as a hard colour break, which is what the seam
                // between two tiles of a repeating gradient is.
                outColors.append(c)
                outLocations.append(loc)
            }
            offset += period
            guardCount += 1
        }
        guard outColors.count >= 2 else { return (colors, locations) }
        return (outColors, outLocations)
    }

    /// Resolves a radial-gradient shape/size/position descriptor into a CAGradientLayer
    /// `startPoint` (the centre) and `endPoint` (centre + unit radii).
    static func radialGeometry(descriptor: String) -> (center: UnitPoint, edge: UnitPoint, circle: Bool) {
        let d = descriptor.trimmingCharacters(in: .whitespaces)
        let circle = d.contains("circle")
        var cx: CGFloat = 0.5
        var cy: CGFloat = 0.5
        var sizePart = d

        if let atRange = d.range(of: "at ") {
            sizePart = String(d[d.startIndex..<atRange.lowerBound])
            let posTokens = d[atRange.upperBound...].split(whereSeparator: \.isWhitespace).map(String.init)
            func component(_ token: String, horizontal: Bool) -> CGFloat? {
                switch token {
                case "left": return horizontal ? 0 : nil
                case "right": return horizontal ? 1 : nil
                case "top": return horizontal ? nil : 0
                case "bottom": return horizontal ? nil : 1
                case "center": return 0.5
                default:
                    if token.hasSuffix("%"), let v = Double(token.dropLast()) { return CGFloat(v / 100) }
                    return nil
                }
            }
            if let first = posTokens.first {
                if let h = component(first, horizontal: true) { cx = h }
                else if let v = component(first, horizontal: false) { cy = v }
            }
            if posTokens.count > 1, let v = component(posTokens[1], horizontal: false) { cy = v }
        }

        // Explicit radii ("60% 40%") take precedence over the size keywords.
        let sizeTokens = sizePart.split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { $0 != "circle" && $0 != "ellipse" }
        var rx: CGFloat
        var ry: CGFloat
        let explicit = sizeTokens.compactMap { t -> CGFloat? in
            if t.hasSuffix("%"), let v = Double(t.dropLast()) { return CGFloat(v / 100) }
            return nil
        }
        if !explicit.isEmpty {
            rx = explicit[0]
            ry = explicit.count > 1 ? explicit[1] : explicit[0]
        } else if sizePart.contains("closest-side") || sizePart.contains("closest-corner") {
            rx = min(cx, 1 - cx)
            ry = min(cy, 1 - cy)
        } else {
            // farthest-side / farthest-corner (the CSS default).
            rx = max(cx, 1 - cx)
            ry = max(cy, 1 - cy)
        }
        if circle {
            let r = max(rx, ry)
            rx = r
            ry = r
        }
        return (UnitPoint(x: cx, y: cy), UnitPoint(x: cx + rx, y: cy + ry), circle)
    }

    /// Interpolates missing stop positions (CSS Images §3.4.3): first → 0, last → 1,
    /// gaps spread evenly between their known neighbours, and positions are made
    /// monotonically non-decreasing.
    static func fillGradientLocations(_ raw: [CGFloat?]) -> [CGFloat] {
        guard !raw.isEmpty else { return [] }
        var locs = raw
        if locs[0] == nil { locs[0] = 0 }
        if locs[locs.count - 1] == nil { locs[locs.count - 1] = 1 }
        // Enforce monotonic order on known positions.
        var runningMax: CGFloat = 0
        for i in locs.indices {
            if let v = locs[i] {
                let clamped = max(v, runningMax)
                locs[i] = clamped
                runningMax = clamped
            }
        }
        var i = 0
        while i < locs.count {
            if locs[i] == nil {
                let prevIndex = i - 1
                var nextIndex = i + 1
                while nextIndex < locs.count && locs[nextIndex] == nil { nextIndex += 1 }
                let prev = locs[prevIndex] ?? 0
                let next = locs[min(nextIndex, locs.count - 1)] ?? 1
                let gapCount = CGFloat(nextIndex - prevIndex)
                for k in i..<nextIndex {
                    locs[k] = prev + (next - prev) * CGFloat(k - prevIndex) / gapCount
                }
                i = nextIndex
            } else {
                i += 1
            }
        }
        return locs.map { $0 ?? 0 }
    }

    /// Parses a single gradient stop: `<color> [<position> [<position>]]`.
    /// Positions are `%`, or px when the author also hints the box size (ignored → nil).
    private func parseGradientStop(_ stop: String) -> (color: Color, position: CGFloat?, secondPosition: CGFloat?)? {
        let trimmed = stop.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Split into the colour token (may contain parens/spaces) and trailing positions.
        var tokens: [String] = []
        var current = ""
        var depth = 0
        for ch in trimmed {
            if ch == "(" { depth += 1 }
            if ch == ")" { depth = max(0, depth - 1) }
            if ch.isWhitespace && depth == 0 {
                if !current.isEmpty { tokens.append(current); current = "" }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        guard let colorToken = tokens.first, let color = parseColor(colorToken) else {
            // Colour could not be parsed — try the whole string (legacy behaviour).
            guard let full = parseGradientColorStop(trimmed) else { return nil }
            return (full, nil, nil)
        }

        func position(_ token: String) -> CGFloat? {
            let t = token.lowercased()
            if t.hasSuffix("%"), let n = Double(t.dropLast()) { return CGFloat(n / 100) }
            if t == "0" { return 0 }
            return nil  // absolute lengths need the box size; treated as auto
        }
        let p1 = tokens.count > 1 ? position(tokens[1]) : nil
        let p2 = tokens.count > 2 ? position(tokens[2]) : nil
        return (color, p1, p2)
    }

    /// Splits a comma-separated CSS list at top level only, so
    /// `url(a.svg), linear-gradient(transparent, transparent)` is two layers,
    /// not three.
    static func splitTopLevelCommaList(_ value: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        var quote: Character?
        for ch in value {
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
                continue
            }
            switch ch {
            case "\"", "'": quote = ch; current.append(ch)
            case "(": depth += 1; current.append(ch)
            case ")": depth = max(0, depth - 1); current.append(ch)
            case ",":
                if depth == 0 { parts.append(current); current = "" } else { current.append(ch) }
            default: current.append(ch)
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(current) }
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Parses a `background-image` value into its ordered layer list. Index 0 is
    /// the first-listed layer, which CSS Backgrounds §3.10 paints **closest to
    /// the user**.
    ///
    /// This used to be `applyFirstBackgroundLayer`, which kept exactly one URL
    /// and one gradient plus a flag for which came first — so
    /// `background-image: url(a), linear-gradient(...), url(b)` silently lost a
    /// layer, and two gradients could not be stacked at all.
    func parseBackgroundImageList(_ value: String) -> [CSSBackgroundImageLayer] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "none" || trimmed.isEmpty { return [] }
        var layers: [CSSBackgroundImageLayer] = []
        for part in Self.splitTopLevelCommaList(trimmed) {
            if let layer = parseBackgroundImageLayer(part) { layers.append(layer) }
        }
        // A value the splitter could not make sense of layer by layer (a legacy
        // single gradient whose commas confused an older parser) still gets one
        // chance as a whole.
        if layers.isEmpty, let g = parseLinearGradient(trimmed) {
            layers.append(CSSBackgroundImageLayer(gradient: g))
        }
        return layers
    }

    /// One layer of a `background-image` list: a `url()`, a gradient, or `none`
    /// (which occupies a slot so the other longhands still cycle in step).
    func parseBackgroundImageLayer(_ part: String) -> CSSBackgroundImageLayer? {
        let t = part.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if t.lowercased() == "none" { return CSSBackgroundImageLayer() }
        if t.range(of: "url(", options: .caseInsensitive) != nil,
           let url = parseBackgroundImageURL(t) {
            return CSSBackgroundImageLayer(url: url)
        }
        if let g = parseLinearGradient(t) { return CSSBackgroundImageLayer(gradient: g) }
        return nil
    }

    static func parseBackgroundBox(_ value: String) -> CSSBackgroundBox? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "border-box": return .borderBox
        case "padding-box": return .paddingBox
        case "content-box": return .contentBox
        case "text": return .text
        default: return nil
        }
    }

    /// The `background` shorthand, one comma-separated layer at a time
    /// (CSS Backgrounds §2.11). Every longhand the shorthand owns has already
    /// been reset by the caller; each layer appends exactly one entry to every
    /// list so the lists stay in step, and only the **final** layer may carry
    /// the `background-color`.
    func applyBackgroundShorthand(_ value: String, to style: inout ResolvedStyle) {
        let parts = Self.splitTopLevelCommaList(value)
        guard !parts.isEmpty else { return }
        let positionKeywords: Set<String> = ["center", "top", "bottom", "left", "right"]

        for (index, part) in parts.enumerated() {
            let isLastLayer = index == parts.count - 1
            var image = CSSBackgroundImageLayer()
            var size: CSSBackgroundSize = .auto
            var repeatMode: CSSBackgroundRepeat = .repeat
            var position = CSSBackgroundPosition.backgroundInitial
            var origin: CSSBackgroundBox? = nil
            var clip: CSSBackgroundBox? = nil
            var positionTokens: [String] = []
            var sizeTokens: [String] = []
            var repeatTokens: [String] = []
            var attachment: CSSBackgroundAttachment = .scroll
            var parsingSize = false
            var foundColor = false

            for token in tokenizeBackgroundShorthand(part) {
                let lower = token.lowercased()
                if lower == "/" { parsingSize = true; continue }
                if parsingSize {
                    // `<bg-size>` is one or two components right after the `/`;
                    // anything else (the colour, a repeat keyword) ends it.
                    if sizeTokens.count < 2, lower == "auto" || lower == "cover" || lower == "contain"
                        || parseLengthPercentage(lower, allowNegative: false) != nil {
                        sizeTokens.append(lower)
                        continue
                    }
                    parsingSize = false
                }
                if lower == "no-repeat" || lower == "repeat" || lower == "repeat-x" || lower == "repeat-y"
                    || lower == "space" || lower == "round" {
                    // `<repeat-style>` is one or two keywords.
                    repeatTokens.append(lower); continue
                }
                if lower == "scroll" { attachment = .scroll; continue }
                if lower == "fixed" { attachment = .fixed; continue }
                if lower == "local" { attachment = .local; continue }
                // `border-box`/`padding-box`/`content-box`: the first is
                // `background-origin`, the second `background-clip`; one alone
                // sets both (CSS Backgrounds §2.11).
                if let box = Self.parseBackgroundBox(lower), lower != "text" {
                    if origin == nil { origin = box; clip = box } else { clip = box }
                    continue
                }
                if positionKeywords.contains(lower) { positionTokens.append(lower); continue }
                if lower == "cover" || lower == "contain" { sizeTokens.append(lower); continue }
                if lower.hasPrefix("url(") || lower.hasSuffix("gradient(") || lower.contains("gradient(") || lower == "none" {
                    if let parsed = parseBackgroundImageLayer(token) { image = parsed }
                    continue
                }
                if lower.hasSuffix("%") || parseLength(lower) != nil { positionTokens.append(lower); continue }
                if isLastLayer, !foundColor {
                    if Self.isCurrentColorKeyword(token) {
                        style.setBackgroundCurrentColor()
                        foundColor = true
                    } else if let c = parseColor(token) {
                        style.backgroundColor = c
                        foundColor = true
                    }
                }
            }
            if !positionTokens.isEmpty {
                position = parseBackgroundPosition(positionTokens.joined(separator: " "))
            }
            if !sizeTokens.isEmpty {
                size = parseBackgroundSize(sizeTokens.joined(separator: " "))
            }
            if !repeatTokens.isEmpty {
                repeatMode = parseBackgroundRepeat(repeatTokens.joined(separator: " "))
            }
            // `none` layers are kept so the cycled longhands stay aligned, but a
            // shorthand that is *only* a colour (`background: #fff`) must not
            // leave a phantom layer behind.
            if image.isEmpty, parts.count == 1 { continue }
            style.backgroundImageLayers.append(image)
            style.backgroundSizes.append(size)
            style.backgroundRepeats.append(repeatMode)
            style.backgroundPositions.append(position)
            style.backgroundOrigins.append(origin ?? .paddingBox)
            style.backgroundClips.append(clip ?? .borderBox)
            style.backgroundAttachments.append(attachment)
        }
    }

    public func parseBackgroundImageURL(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let urlOpen = trimmed.range(of: "url(", options: .caseInsensitive),
              let closeParen = trimmed[urlOpen.upperBound...].firstIndex(of: ")") else {
            return nil
        }

        let rawValue = trimmed[urlOpen.upperBound..<closeParen]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))

        guard !rawValue.isEmpty, rawValue.lowercased() != "none" else { return nil }
        return rawValue
    }

    /// `<bg-size>` (Backgrounds 3 §2.9). Percentages and math functions are kept (`.lengthPercent`) and resolved
    /// against the positioning area at paint time — they used to be read as px.
    public func parseBackgroundSize(_ value: String) -> CSSBackgroundSize {
        let tokens = Self.splitGradientTokens(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())

        guard !tokens.isEmpty else { return .auto }
        if tokens[0] == "cover" { return .cover }
        if tokens[0] == "contain" { return .contain }

        func component(_ t: String) -> CSSBackgroundSizeComponent? {
            switch parseLengthPercentage(t, allowNegative: false) {
            case .px(let v)?: return .px(v)
            case .percent(let f)?: return .percent(f)
            case .calc(let c)?: return .calc(c)
            case nil: return nil
            }
        }
        // "auto" means nil (maintain aspect ratio from the other dimension).
        let w = tokens[0] == "auto" ? nil : component(tokens[0])
        let h = tokens.count < 2 || tokens[1] == "auto" ? nil : component(tokens[1])
        if w == nil && h == nil { return .auto }
        func px(_ c: CSSBackgroundSizeComponent?) -> CGFloat?? {
            guard let c else { return .some(nil) }
            if case .px(let v) = c { return .some(v) }
            return nil
        }
        if let pw = px(w), let ph = px(h) { return .length(width: pw, height: ph) }
        return .lengthPercent(width: w, height: h)
    }

    /// `<repeat-style>` (Backgrounds 3 §2.4): `repeat-x`, `repeat-y`, or one or
    /// two of `repeat | space | round | no-repeat`.
    public func parseBackgroundRepeat(_ value: String) -> CSSBackgroundRepeat {
        let tokens = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .split(whereSeparator: \.isWhitespace).map(String.init)
        func style(_ t: String) -> CSSBackgroundRepeatStyle? {
            switch t {
            case "repeat": return .repeat
            case "no-repeat": return .noRepeat
            case "space": return .space
            case "round": return .round
            default: return nil
            }
        }
        if tokens.count == 1 {
            if tokens[0] == "repeat-x" { return .repeatX }
            if tokens[0] == "repeat-y" { return .repeatY }
            if let s = style(tokens[0]) { return .make(s, s) }
        } else if tokens.count == 2, let x = style(tokens[0]), let y = style(tokens[1]) {
            return .make(x, y)
        }
        return .repeat
    }

    /// `<bg-position>` (Backgrounds 3 §2.5), 1-4 values with edge offsets and
    /// math functions (`parseBackgroundPositionStrict`). An invalid value keeps
    /// the old lenient reading (center for what cannot be read).
    public func parseBackgroundPosition(_ value: String) -> CSSBackgroundPosition {
        let tokens = Self.splitGradientTokens(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())

        guard !tokens.isEmpty else { return CSSBackgroundPosition() }
        if let strict = parseBackgroundPositionStrict(tokens) { return strict }
        if tokens.count == 1 {
            if let x = parseBackgroundPositionComponent(tokens[0], isHorizontal: true) {
                return CSSBackgroundPosition(x: x, y: .percentage(0.5))
            }
            if let y = parseBackgroundPositionComponent(tokens[0], isHorizontal: false) {
                return CSSBackgroundPosition(x: .percentage(0.5), y: y)
            }
            return CSSBackgroundPosition()
        }

        let x = parseBackgroundPositionComponent(tokens[0], isHorizontal: true) ?? .percentage(0.5)
        let y = parseBackgroundPositionComponent(tokens[1], isHorizontal: false) ?? .percentage(0.5)
        return CSSBackgroundPosition(x: x, y: y)
    }

    private func parseBackgroundPositionComponent(_ token: String, isHorizontal: Bool) -> CSSBackgroundPosition.Value? {
        switch token {
        case "left":
            return isHorizontal ? .percentage(0) : nil
        case "right":
            return isHorizontal ? .percentage(1) : nil
        case "top":
            return isHorizontal ? nil : .percentage(0)
        case "bottom":
            return isHorizontal ? nil : .percentage(1)
        case "center":
            return .percentage(0.5)
        default:
            // Percentages → normalized 0–1
            if token.hasSuffix("%"), let value = Double(token.dropLast()) {
                return .percentage(CGFloat(max(0, min(1, value / 100.0))))
            }
            // Pixel / length values → absolute offset
            if let px = parseLength(token) {
                return .pixels(px)
            }
            return nil
        }
    }

    private func parseGradientColorStop(_ stop: String) -> Color? {
        let trimmed = stop.trimmingCharacters(in: .whitespacesAndNewlines)
        if let full = parseColor(trimmed) {
            return full
        }

        if let closeParen = trimmed.lastIndex(of: ")") {
            let functionPrefix = String(trimmed[...closeParen])
            if let functionColor = parseColor(functionPrefix) {
                return functionColor
            }
        }

        let firstToken = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        return parseColor(firstToken)
    }

    private func parseLinearGradientDirection(_ value: String) -> (start: UnitPoint, end: UnitPoint)? {
        let trimmed = value.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.hasSuffix("deg") {
            let numeric = trimmed.replacingOccurrences(of: "deg", with: "")
            guard let degrees = Double(numeric) else { return nil }
            return points(forCSSAngleDegrees: degrees)
        }

        guard trimmed.hasPrefix("to ") else { return nil }
        let direction = trimmed.dropFirst(3)
        switch direction {
        case "top":
            return (.bottom, .top)
        case "bottom":
            return (.top, .bottom)
        case "left":
            return (.trailing, .leading)
        case "right":
            return (.leading, .trailing)
        case "top left", "left top":
            return (.bottomTrailing, .topLeading)
        case "top right", "right top":
            return (.bottomLeading, .topTrailing)
        case "bottom left", "left bottom":
            return (.topTrailing, .bottomLeading)
        case "bottom right", "right bottom":
            return (.topLeading, .bottomTrailing)
        default:
            return nil
        }
    }

    private func points(forCSSAngleDegrees degrees: Double) -> (start: UnitPoint, end: UnitPoint) {
        let radians = degrees * .pi / 180.0
        let dx = sin(radians)
        let dy = -cos(radians)
        let startX = clamp01(0.5 - dx / 2.0)
        let startY = clamp01(0.5 - dy / 2.0)
        let endX = clamp01(0.5 + dx / 2.0)
        let endY = clamp01(0.5 + dy / 2.0)
        return (
            UnitPoint(x: startX, y: startY),
            UnitPoint(x: endX, y: endY)
        )
    }

    private func clamp01(_ value: Double) -> Double {
        max(0, min(1, value))
    }

    private func splitFunctionArguments(_ input: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var parenDepth = 0

        for ch in input {
            if ch == "(" { parenDepth += 1 }
            if ch == ")" { parenDepth = max(0, parenDepth - 1) }

            if ch == "," && parenDepth == 0 {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }

        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(current)
        }

        return parts
    }

    /// Splits the inside of an `rgb()`/`hsl()` into its components for both the
    /// legacy comma syntax and the CSS Color 4 space syntax, where the alpha is
    /// introduced by a `/` that may or may not be surrounded by spaces
    /// (`rgb(255 255 255/25%)` is legal).
    static func splitColorComponents(_ inner: String) -> [String] {
        let spaced = inner.replacingOccurrences(of: "/", with: " / ")
        let separator: Character = spaced.contains(",") ? "," : " "
        return spaced.split(separator: separator)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "/" }
            .flatMap { part -> [String] in
                // A comma-separated value can still carry the slash alpha.
                guard separator == ",", part.contains(" / ") else { return [part] }
                return part.components(separatedBy: " / ").map { $0.trimmingCharacters(in: .whitespaces) }
            }
    }

    /// CSS Color 4 §4.1: an alpha component is a `<number>` **or** a
    /// `<percentage>`. `Double("25%")` is nil, so the percentage form used to fall
    /// back to a fully opaque 1.0 — `rgb(255 255 255 / 25%)` painted solid white.
    static func parseAlphaComponent(_ s: String) -> Double {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.hasSuffix("%") {
            return max(0, min(1, (Double(t.dropLast()) ?? 100) / 100.0))
        }
        return max(0, min(1, Double(t) ?? 1.0))
    }

    // MARK: - Named Colors

    /// The 148 CSS named colours (CSS Color 4 §6.1) as exact sRGB values.
    /// This table used to hold 42 entries, several of them SwiftUI *system*
    /// colours (`.gray`, `.orange`, `.yellow`, `.purple`, …) which are dynamic and
    /// nowhere near the CSS value — `gray` painted UIKit's (142,142,147) instead of
    /// #808080 — and the other 106 keywords simply did not parse, so any box using
    /// one had no background at all.
    static let namedColors: [String: Color] = [
        "aliceblue": Color(.sRGB, red: 0.941176, green: 0.972549, blue: 1.000000, opacity: 1),
        "antiquewhite": Color(.sRGB, red: 0.980392, green: 0.921569, blue: 0.843137, opacity: 1),
        "aqua": Color(.sRGB, red: 0.000000, green: 1.000000, blue: 1.000000, opacity: 1),
        "aquamarine": Color(.sRGB, red: 0.498039, green: 1.000000, blue: 0.831373, opacity: 1),
        "azure": Color(.sRGB, red: 0.941176, green: 1.000000, blue: 1.000000, opacity: 1),
        "beige": Color(.sRGB, red: 0.960784, green: 0.960784, blue: 0.862745, opacity: 1),
        "bisque": Color(.sRGB, red: 1.000000, green: 0.894118, blue: 0.768627, opacity: 1),
        "black": Color(.sRGB, red: 0.000000, green: 0.000000, blue: 0.000000, opacity: 1),
        "blanchedalmond": Color(.sRGB, red: 1.000000, green: 0.921569, blue: 0.803922, opacity: 1),
        "blue": Color(.sRGB, red: 0.000000, green: 0.000000, blue: 1.000000, opacity: 1),
        "blueviolet": Color(.sRGB, red: 0.541176, green: 0.168627, blue: 0.886275, opacity: 1),
        "brown": Color(.sRGB, red: 0.647059, green: 0.164706, blue: 0.164706, opacity: 1),
        "burlywood": Color(.sRGB, red: 0.870588, green: 0.721569, blue: 0.529412, opacity: 1),
        "cadetblue": Color(.sRGB, red: 0.372549, green: 0.619608, blue: 0.627451, opacity: 1),
        "chartreuse": Color(.sRGB, red: 0.498039, green: 1.000000, blue: 0.000000, opacity: 1),
        "chocolate": Color(.sRGB, red: 0.823529, green: 0.411765, blue: 0.117647, opacity: 1),
        "coral": Color(.sRGB, red: 1.000000, green: 0.498039, blue: 0.313725, opacity: 1),
        "cornflowerblue": Color(.sRGB, red: 0.392157, green: 0.584314, blue: 0.929412, opacity: 1),
        "cornsilk": Color(.sRGB, red: 1.000000, green: 0.972549, blue: 0.862745, opacity: 1),
        "crimson": Color(.sRGB, red: 0.862745, green: 0.078431, blue: 0.235294, opacity: 1),
        "cyan": Color(.sRGB, red: 0.000000, green: 1.000000, blue: 1.000000, opacity: 1),
        "darkblue": Color(.sRGB, red: 0.000000, green: 0.000000, blue: 0.545098, opacity: 1),
        "darkcyan": Color(.sRGB, red: 0.000000, green: 0.545098, blue: 0.545098, opacity: 1),
        "darkgoldenrod": Color(.sRGB, red: 0.721569, green: 0.525490, blue: 0.043137, opacity: 1),
        "darkgray": Color(.sRGB, red: 0.662745, green: 0.662745, blue: 0.662745, opacity: 1),
        "darkgreen": Color(.sRGB, red: 0.000000, green: 0.392157, blue: 0.000000, opacity: 1),
        "darkgrey": Color(.sRGB, red: 0.662745, green: 0.662745, blue: 0.662745, opacity: 1),
        "darkkhaki": Color(.sRGB, red: 0.741176, green: 0.717647, blue: 0.419608, opacity: 1),
        "darkmagenta": Color(.sRGB, red: 0.545098, green: 0.000000, blue: 0.545098, opacity: 1),
        "darkolivegreen": Color(.sRGB, red: 0.333333, green: 0.419608, blue: 0.184314, opacity: 1),
        "darkorange": Color(.sRGB, red: 1.000000, green: 0.549020, blue: 0.000000, opacity: 1),
        "darkorchid": Color(.sRGB, red: 0.600000, green: 0.196078, blue: 0.800000, opacity: 1),
        "darkred": Color(.sRGB, red: 0.545098, green: 0.000000, blue: 0.000000, opacity: 1),
        "darksalmon": Color(.sRGB, red: 0.913725, green: 0.588235, blue: 0.478431, opacity: 1),
        "darkseagreen": Color(.sRGB, red: 0.560784, green: 0.737255, blue: 0.560784, opacity: 1),
        "darkslateblue": Color(.sRGB, red: 0.282353, green: 0.239216, blue: 0.545098, opacity: 1),
        "darkslategray": Color(.sRGB, red: 0.184314, green: 0.309804, blue: 0.309804, opacity: 1),
        "darkslategrey": Color(.sRGB, red: 0.184314, green: 0.309804, blue: 0.309804, opacity: 1),
        "darkturquoise": Color(.sRGB, red: 0.000000, green: 0.807843, blue: 0.819608, opacity: 1),
        "darkviolet": Color(.sRGB, red: 0.580392, green: 0.000000, blue: 0.827451, opacity: 1),
        "deeppink": Color(.sRGB, red: 1.000000, green: 0.078431, blue: 0.576471, opacity: 1),
        "deepskyblue": Color(.sRGB, red: 0.000000, green: 0.749020, blue: 1.000000, opacity: 1),
        "dimgray": Color(.sRGB, red: 0.411765, green: 0.411765, blue: 0.411765, opacity: 1),
        "dimgrey": Color(.sRGB, red: 0.411765, green: 0.411765, blue: 0.411765, opacity: 1),
        "dodgerblue": Color(.sRGB, red: 0.117647, green: 0.564706, blue: 1.000000, opacity: 1),
        "firebrick": Color(.sRGB, red: 0.698039, green: 0.133333, blue: 0.133333, opacity: 1),
        "floralwhite": Color(.sRGB, red: 1.000000, green: 0.980392, blue: 0.941176, opacity: 1),
        "forestgreen": Color(.sRGB, red: 0.133333, green: 0.545098, blue: 0.133333, opacity: 1),
        "fuchsia": Color(.sRGB, red: 1.000000, green: 0.000000, blue: 1.000000, opacity: 1),
        "gainsboro": Color(.sRGB, red: 0.862745, green: 0.862745, blue: 0.862745, opacity: 1),
        "ghostwhite": Color(.sRGB, red: 0.972549, green: 0.972549, blue: 1.000000, opacity: 1),
        "gold": Color(.sRGB, red: 1.000000, green: 0.843137, blue: 0.000000, opacity: 1),
        "goldenrod": Color(.sRGB, red: 0.854902, green: 0.647059, blue: 0.125490, opacity: 1),
        "gray": Color(.sRGB, red: 0.501961, green: 0.501961, blue: 0.501961, opacity: 1),
        "green": Color(.sRGB, red: 0.000000, green: 0.501961, blue: 0.000000, opacity: 1),
        "greenyellow": Color(.sRGB, red: 0.678431, green: 1.000000, blue: 0.184314, opacity: 1),
        "grey": Color(.sRGB, red: 0.501961, green: 0.501961, blue: 0.501961, opacity: 1),
        "honeydew": Color(.sRGB, red: 0.941176, green: 1.000000, blue: 0.941176, opacity: 1),
        "hotpink": Color(.sRGB, red: 1.000000, green: 0.411765, blue: 0.705882, opacity: 1),
        "indianred": Color(.sRGB, red: 0.803922, green: 0.360784, blue: 0.360784, opacity: 1),
        "indigo": Color(.sRGB, red: 0.294118, green: 0.000000, blue: 0.509804, opacity: 1),
        "ivory": Color(.sRGB, red: 1.000000, green: 1.000000, blue: 0.941176, opacity: 1),
        "khaki": Color(.sRGB, red: 0.941176, green: 0.901961, blue: 0.549020, opacity: 1),
        "lavender": Color(.sRGB, red: 0.901961, green: 0.901961, blue: 0.980392, opacity: 1),
        "lavenderblush": Color(.sRGB, red: 1.000000, green: 0.941176, blue: 0.960784, opacity: 1),
        "lawngreen": Color(.sRGB, red: 0.486275, green: 0.988235, blue: 0.000000, opacity: 1),
        "lemonchiffon": Color(.sRGB, red: 1.000000, green: 0.980392, blue: 0.803922, opacity: 1),
        "lightblue": Color(.sRGB, red: 0.678431, green: 0.847059, blue: 0.901961, opacity: 1),
        "lightcoral": Color(.sRGB, red: 0.941176, green: 0.501961, blue: 0.501961, opacity: 1),
        "lightcyan": Color(.sRGB, red: 0.878431, green: 1.000000, blue: 1.000000, opacity: 1),
        "lightgoldenrodyellow": Color(.sRGB, red: 0.980392, green: 0.980392, blue: 0.823529, opacity: 1),
        "lightgray": Color(.sRGB, red: 0.827451, green: 0.827451, blue: 0.827451, opacity: 1),
        "lightgreen": Color(.sRGB, red: 0.564706, green: 0.933333, blue: 0.564706, opacity: 1),
        "lightgrey": Color(.sRGB, red: 0.827451, green: 0.827451, blue: 0.827451, opacity: 1),
        "lightpink": Color(.sRGB, red: 1.000000, green: 0.713725, blue: 0.756863, opacity: 1),
        "lightsalmon": Color(.sRGB, red: 1.000000, green: 0.627451, blue: 0.478431, opacity: 1),
        "lightseagreen": Color(.sRGB, red: 0.125490, green: 0.698039, blue: 0.666667, opacity: 1),
        "lightskyblue": Color(.sRGB, red: 0.529412, green: 0.807843, blue: 0.980392, opacity: 1),
        "lightslategray": Color(.sRGB, red: 0.466667, green: 0.533333, blue: 0.600000, opacity: 1),
        "lightslategrey": Color(.sRGB, red: 0.466667, green: 0.533333, blue: 0.600000, opacity: 1),
        "lightsteelblue": Color(.sRGB, red: 0.690196, green: 0.768627, blue: 0.870588, opacity: 1),
        "lightyellow": Color(.sRGB, red: 1.000000, green: 1.000000, blue: 0.878431, opacity: 1),
        "lime": Color(.sRGB, red: 0.000000, green: 1.000000, blue: 0.000000, opacity: 1),
        "limegreen": Color(.sRGB, red: 0.196078, green: 0.803922, blue: 0.196078, opacity: 1),
        "linen": Color(.sRGB, red: 0.980392, green: 0.941176, blue: 0.901961, opacity: 1),
        "magenta": Color(.sRGB, red: 1.000000, green: 0.000000, blue: 1.000000, opacity: 1),
        "maroon": Color(.sRGB, red: 0.501961, green: 0.000000, blue: 0.000000, opacity: 1),
        "mediumaquamarine": Color(.sRGB, red: 0.400000, green: 0.803922, blue: 0.666667, opacity: 1),
        "mediumblue": Color(.sRGB, red: 0.000000, green: 0.000000, blue: 0.803922, opacity: 1),
        "mediumorchid": Color(.sRGB, red: 0.729412, green: 0.333333, blue: 0.827451, opacity: 1),
        "mediumpurple": Color(.sRGB, red: 0.576471, green: 0.439216, blue: 0.858824, opacity: 1),
        "mediumseagreen": Color(.sRGB, red: 0.235294, green: 0.701961, blue: 0.443137, opacity: 1),
        "mediumslateblue": Color(.sRGB, red: 0.482353, green: 0.407843, blue: 0.933333, opacity: 1),
        "mediumspringgreen": Color(.sRGB, red: 0.000000, green: 0.980392, blue: 0.603922, opacity: 1),
        "mediumturquoise": Color(.sRGB, red: 0.282353, green: 0.819608, blue: 0.800000, opacity: 1),
        "mediumvioletred": Color(.sRGB, red: 0.780392, green: 0.082353, blue: 0.521569, opacity: 1),
        "midnightblue": Color(.sRGB, red: 0.098039, green: 0.098039, blue: 0.439216, opacity: 1),
        "mintcream": Color(.sRGB, red: 0.960784, green: 1.000000, blue: 0.980392, opacity: 1),
        "mistyrose": Color(.sRGB, red: 1.000000, green: 0.894118, blue: 0.882353, opacity: 1),
        "moccasin": Color(.sRGB, red: 1.000000, green: 0.894118, blue: 0.709804, opacity: 1),
        "navajowhite": Color(.sRGB, red: 1.000000, green: 0.870588, blue: 0.678431, opacity: 1),
        "navy": Color(.sRGB, red: 0.000000, green: 0.000000, blue: 0.501961, opacity: 1),
        "oldlace": Color(.sRGB, red: 0.992157, green: 0.960784, blue: 0.901961, opacity: 1),
        "olive": Color(.sRGB, red: 0.501961, green: 0.501961, blue: 0.000000, opacity: 1),
        "olivedrab": Color(.sRGB, red: 0.419608, green: 0.556863, blue: 0.137255, opacity: 1),
        "orange": Color(.sRGB, red: 1.000000, green: 0.647059, blue: 0.000000, opacity: 1),
        "orangered": Color(.sRGB, red: 1.000000, green: 0.270588, blue: 0.000000, opacity: 1),
        "orchid": Color(.sRGB, red: 0.854902, green: 0.439216, blue: 0.839216, opacity: 1),
        "palegoldenrod": Color(.sRGB, red: 0.933333, green: 0.909804, blue: 0.666667, opacity: 1),
        "palegreen": Color(.sRGB, red: 0.596078, green: 0.984314, blue: 0.596078, opacity: 1),
        "paleturquoise": Color(.sRGB, red: 0.686275, green: 0.933333, blue: 0.933333, opacity: 1),
        "palevioletred": Color(.sRGB, red: 0.858824, green: 0.439216, blue: 0.576471, opacity: 1),
        "papayawhip": Color(.sRGB, red: 1.000000, green: 0.937255, blue: 0.835294, opacity: 1),
        "peachpuff": Color(.sRGB, red: 1.000000, green: 0.854902, blue: 0.725490, opacity: 1),
        "peru": Color(.sRGB, red: 0.803922, green: 0.521569, blue: 0.247059, opacity: 1),
        "pink": Color(.sRGB, red: 1.000000, green: 0.752941, blue: 0.796078, opacity: 1),
        "plum": Color(.sRGB, red: 0.866667, green: 0.627451, blue: 0.866667, opacity: 1),
        "powderblue": Color(.sRGB, red: 0.690196, green: 0.878431, blue: 0.901961, opacity: 1),
        "purple": Color(.sRGB, red: 0.501961, green: 0.000000, blue: 0.501961, opacity: 1),
        "rebeccapurple": Color(.sRGB, red: 0.400000, green: 0.200000, blue: 0.600000, opacity: 1),
        "red": Color(.sRGB, red: 1.000000, green: 0.000000, blue: 0.000000, opacity: 1),
        "rosybrown": Color(.sRGB, red: 0.737255, green: 0.560784, blue: 0.560784, opacity: 1),
        "royalblue": Color(.sRGB, red: 0.254902, green: 0.411765, blue: 0.882353, opacity: 1),
        "saddlebrown": Color(.sRGB, red: 0.545098, green: 0.270588, blue: 0.074510, opacity: 1),
        "salmon": Color(.sRGB, red: 0.980392, green: 0.501961, blue: 0.447059, opacity: 1),
        "sandybrown": Color(.sRGB, red: 0.956863, green: 0.643137, blue: 0.376471, opacity: 1),
        "seagreen": Color(.sRGB, red: 0.180392, green: 0.545098, blue: 0.341176, opacity: 1),
        "seashell": Color(.sRGB, red: 1.000000, green: 0.960784, blue: 0.933333, opacity: 1),
        "sienna": Color(.sRGB, red: 0.627451, green: 0.321569, blue: 0.176471, opacity: 1),
        "silver": Color(.sRGB, red: 0.752941, green: 0.752941, blue: 0.752941, opacity: 1),
        "skyblue": Color(.sRGB, red: 0.529412, green: 0.807843, blue: 0.921569, opacity: 1),
        "slateblue": Color(.sRGB, red: 0.415686, green: 0.352941, blue: 0.803922, opacity: 1),
        "slategray": Color(.sRGB, red: 0.439216, green: 0.501961, blue: 0.564706, opacity: 1),
        "slategrey": Color(.sRGB, red: 0.439216, green: 0.501961, blue: 0.564706, opacity: 1),
        "snow": Color(.sRGB, red: 1.000000, green: 0.980392, blue: 0.980392, opacity: 1),
        "springgreen": Color(.sRGB, red: 0.000000, green: 1.000000, blue: 0.498039, opacity: 1),
        "steelblue": Color(.sRGB, red: 0.274510, green: 0.509804, blue: 0.705882, opacity: 1),
        "tan": Color(.sRGB, red: 0.823529, green: 0.705882, blue: 0.549020, opacity: 1),
        "teal": Color(.sRGB, red: 0.000000, green: 0.501961, blue: 0.501961, opacity: 1),
        "thistle": Color(.sRGB, red: 0.847059, green: 0.749020, blue: 0.847059, opacity: 1),
        "tomato": Color(.sRGB, red: 1.000000, green: 0.388235, blue: 0.278431, opacity: 1),
        "turquoise": Color(.sRGB, red: 0.250980, green: 0.878431, blue: 0.815686, opacity: 1),
        "violet": Color(.sRGB, red: 0.933333, green: 0.509804, blue: 0.933333, opacity: 1),
        "wheat": Color(.sRGB, red: 0.960784, green: 0.870588, blue: 0.701961, opacity: 1),
        "white": Color(.sRGB, red: 1.000000, green: 1.000000, blue: 1.000000, opacity: 1),
        "whitesmoke": Color(.sRGB, red: 0.960784, green: 0.960784, blue: 0.960784, opacity: 1),
        "yellow": Color(.sRGB, red: 1.000000, green: 1.000000, blue: 0.000000, opacity: 1),
        "yellowgreen": Color(.sRGB, red: 0.603922, green: 0.803922, blue: 0.196078, opacity: 1),
        "transparent": Color(.sRGB, red: 0, green: 0, blue: 0, opacity: 0),
    ]

    // MARK: - Box Shadow Parser

    public func parseBoxShadow(_ value: String) -> CSSBoxShadow? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != "none" else { return nil }

        var shadow = CSSBoxShadow()
        // Multiple shadows: use the first layer only.
        var remaining = trimmed
        if let comma = findTopLevelComma(trimmed) {
            remaining = String(trimmed[trimmed.startIndex..<comma]).trimmingCharacters(in: .whitespaces)
        }

        // Check for inset keyword
        if remaining.hasPrefix("inset") {
            shadow.inset = true
            remaining = String(remaining.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        }

        // Tokenize: we need to handle color functions like rgb() and space-separated lengths
        let tokens = tokenizeBoxShadowValue(remaining)

        var lengthValues: [CGFloat] = []
        var foundColor = false

        for token in tokens {
            if token == "inset" {
                shadow.inset = true
            } else if let len = parseLength(token) {
                lengthValues.append(len)
            } else if !foundColor, Self.isCurrentColorKeyword(token) {
                shadow.colorIsCurrentColor = true
                foundColor = true
            } else if !foundColor, let color = parseColor(token) {
                shadow.color = color
                foundColor = true
            }
        }
        // Backgrounds 3 §7.1: an omitted colour is `currentColor`.
        if !foundColor { shadow.colorIsCurrentColor = true }

        // box-shadow: offset-x offset-y [blur [spread]] [color]
        if lengthValues.count >= 1 { shadow.offsetX = lengthValues[0] }
        if lengthValues.count >= 2 { shadow.offsetY = lengthValues[1] }
        if lengthValues.count >= 3 { shadow.blur = max(0, lengthValues[2]) }
        if lengthValues.count >= 4 { shadow.spread = lengthValues[3] }

        return shadow
    }

    /// Parses every comma-separated `box-shadow` layer (CSS paints the first on top).
    public func parseBoxShadowList(_ value: String) -> [CSSBoxShadow] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "none" else { return [] }
        return splitFunctionArguments(trimmed).compactMap { parseBoxShadow($0) }
    }

    /// Extracts the `drop-shadow(...)` layers out of a `filter` value.
    public func parseDropShadows(_ value: String) -> [CSSBoxShadow] {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard lower.lowercased().contains("drop-shadow(") else { return [] }
        var result: [CSSBoxShadow] = []
        var search = lower.startIndex
        while let r = lower.range(of: "drop-shadow(", options: .caseInsensitive, range: search..<lower.endIndex) {
            var depth = 1
            var cursor = r.upperBound
            while cursor < lower.endIndex {
                let ch = lower[cursor]
                if ch == "(" { depth += 1 }
                if ch == ")" {
                    depth -= 1
                    if depth == 0 { break }
                }
                cursor = lower.index(after: cursor)
            }
            guard cursor < lower.endIndex else { break }
            let inner = String(lower[r.upperBound..<cursor])
            if var shadow = parseBoxShadow(inner) {
                // drop-shadow has no spread and defaults to a fully opaque colour.
                shadow.spread = 0
                result.append(shadow)
            }
            search = lower.index(after: cursor)
        }
        return result
    }

    // MARK: - clip-path / mask-image

    /// Parses a `<length-percentage>` for shapes (`50%`, `12px`, `0`).
    private func parseLengthPercent(_ token: String) -> CSSLengthPercent? {
        let t = token.trimmingCharacters(in: .whitespaces).lowercased()
        if t.isEmpty { return nil }
        if t.hasSuffix("%"), let v = Double(t.dropLast()) { return .percent(CGFloat(v)) }
        if let v = parseLength(t) { return .px(v) }
        return nil
    }

    /// `clip-path: inset() | circle() | ellipse() | polygon()`.
    public func parseBasicShape(_ value: String) -> CSSBasicShape? {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        guard lower != "none", let open = raw.firstIndex(of: "("), raw.hasSuffix(")") else { return nil }
        let name = String(raw[raw.startIndex..<open]).trimmingCharacters(in: .whitespaces).lowercased()
        let inner = String(raw[raw.index(after: open)..<raw.index(before: raw.endIndex)])

        switch name {
        case "inset":
            // inset(<lp>{1,4} [round <radius>])
            var body = inner
            var radius: CGFloat = 0
            if let roundRange = inner.range(of: " round ", options: .caseInsensitive) {
                body = String(inner[inner.startIndex..<roundRange.lowerBound])
                let radiusToken = String(inner[roundRange.upperBound...]).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                radius = parseLength(radiusToken) ?? 0
            }
            let parts = body.split(whereSeparator: \.isWhitespace).compactMap { parseLengthPercent(String($0)) }
            guard !parts.isEmpty else { return nil }
            let top = parts[0]
            let right = parts.count > 1 ? parts[1] : top
            let bottom = parts.count > 2 ? parts[2] : top
            let left = parts.count > 3 ? parts[3] : right
            return .inset(top: top, right: right, bottom: bottom, left: left, radius: radius)

        case "circle", "ellipse":
            var radiusTokens: [String] = []
            var centre: (CSSLengthPercent, CSSLengthPercent) = (.percent(50), .percent(50))
            let atSplit = inner.range(of: " at ", options: .caseInsensitive)
            let radiusPart = atSplit.map { String(inner[inner.startIndex..<$0.lowerBound]) } ?? inner
            radiusTokens = radiusPart.split(whereSeparator: \.isWhitespace).map(String.init)
            if let atSplit {
                let posTokens = inner[atSplit.upperBound...].split(whereSeparator: \.isWhitespace).map(String.init)
                centre = (shapePosition(posTokens.first, horizontal: true) ?? .percent(50),
                          shapePosition(posTokens.count > 1 ? posTokens[1] : nil, horizontal: false) ?? .percent(50))
            }
            if name == "circle" {
                let r = radiusTokens.first.flatMap { parseLengthPercent($0) }
                return .circle(radius: r, cx: centre.0, cy: centre.1)
            }
            let rx = radiusTokens.first.flatMap { parseLengthPercent($0) }
            let ry = radiusTokens.count > 1 ? parseLengthPercent(radiusTokens[1]) : rx
            return .ellipse(rx: rx, ry: ry, cx: centre.0, cy: centre.1)

        case "polygon":
            var pts: [CSSPolygonPoint] = []
            for pair in splitFunctionArguments(inner) {
                let tokens = pair.split(whereSeparator: \.isWhitespace).map(String.init)
                // `polygon(nonzero, 0 0, ...)` — skip a leading fill-rule.
                if tokens.count == 1, tokens[0] == "nonzero" || tokens[0] == "evenodd" { continue }
                guard tokens.count >= 2,
                      let x = parseLengthPercent(tokens[0]),
                      let y = parseLengthPercent(tokens[1]) else { continue }
                pts.append(CSSPolygonPoint(x: x, y: y))
            }
            return pts.count >= 3 ? .polygon(points: pts) : nil

        default:
            return nil
        }
    }

    private func shapePosition(_ token: String?, horizontal: Bool) -> CSSLengthPercent? {
        guard let token else { return nil }
        switch token.lowercased() {
        case "left": return horizontal ? .percent(0) : nil
        case "right": return horizontal ? .percent(100) : nil
        case "top": return horizontal ? nil : .percent(0)
        case "bottom": return horizontal ? nil : .percent(100)
        case "center": return .percent(50)
        default: return parseLengthPercent(token)
        }
    }

    /// `mask-image: url(...)` or a gradient.
    public func parseMaskSource(_ value: String) -> CSSMaskSource? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "none" else { return nil }
        if let gradient = parseLinearGradient(trimmed) { return .gradient(gradient) }
        if let url = parseBackgroundImageURL(trimmed) { return .url(url) }
        return nil
    }

    private func tokenizeBoxShadowValue(_ value: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var parenDepth = 0

        for ch in value {
            if ch == "(" { parenDepth += 1 }
            if ch == ")" { parenDepth = max(0, parenDepth - 1) }

            if ch == " " && parenDepth == 0 {
                let trimmed = current.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { tokens.append(trimmed) }
                current = ""
            } else {
                current.append(ch)
            }
        }
        let trimmed = current.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { tokens.append(trimmed) }
        return tokens
    }

    // MARK: - Transition Parser

    /// Parses every comma-separated entry of a `transition` shorthand.
    public func parseTransitionList(_ value: String) -> [CSSTransition] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != "none" else { return [] }
        return splitFunctionArguments(trimmed).compactMap { parseSingleTransition($0) }
    }

    public func parseTransitionShorthand(_ value: String) -> CSSTransition? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != "none" else { return nil }

        // Shorthand: property duration timing-function delay
        // e.g. "all 0.3s ease 0s" or "opacity 200ms linear"
        // For multiple transitions (comma-separated), take the first one.
        let firstTransition: String
        if let commaIndex = findTopLevelComma(trimmed) {
            firstTransition = String(trimmed[trimmed.startIndex..<commaIndex]).trimmingCharacters(in: .whitespaces)
        } else {
            firstTransition = trimmed
        }
        return parseSingleTransition(firstTransition)
    }

    private func parseSingleTransition(_ firstTransition: String) -> CSSTransition? {
        // Function-aware split: `cubic-bezier(.2, 0, 0, 1)` is one token.
        let tokens = CSSValueParser.splitTopLevelComponents(firstTransition)
        guard !tokens.isEmpty else { return nil }

        var transition = CSSTransition()
        var timeValues: [Double] = []

        for token in tokens {
            if let time = parseTimeDurationValue(token) {
                timeValues.append(time)
            } else if isTimingFunctionToken(token) {
                transition.timingFunction = parseTimingFunction(token)
            } else {
                // Assume it's a property name
                transition.property = token
            }
        }

        if timeValues.count >= 1 { transition.duration = timeValues[0] }
        if timeValues.count >= 2 { transition.delay = timeValues[1] }

        return transition
    }

    private func findTopLevelComma(_ value: String) -> String.Index? {
        var parenDepth = 0
        for idx in value.indices {
            let ch = value[idx]
            if ch == "(" { parenDepth += 1 }
            else if ch == ")" { parenDepth = max(0, parenDepth - 1) }
            else if ch == "," && parenDepth == 0 { return idx }
        }
        return nil
    }

    // MARK: - Animation Parser

    /// Applies one list-valued `animation-*` longhand: entry `i` takes value
    /// `i % count` (CSS Animations 1 §3, "repeated to match animation-name").
    /// A longhand seen before any `animation-name` creates one `none` entry.
    private func setAnimationLonghand<T>(_ style: inout ResolvedStyle, _ values: [T],
                                         _ set: (inout CSSAnimation, T) -> Void) {
        guard !values.isEmpty else { return }
        if style.animations.isEmpty { style.animations = [CSSAnimation()] }
        for i in style.animations.indices { set(&style.animations[i], values[i % values.count]) }
    }

    /// Every entry of an `animation` shorthand; `[]` when every name is `none`.
    public func parseAnimationList(_ value: String) -> [CSSAnimation] {
        let list = CSSValueParser.splitTopLevelCommaList(value.trimmingCharacters(in: .whitespacesAndNewlines))
            .compactMap { parseSingleAnimation($0) }
        return list.allSatisfy({ $0.name.lowercased() == "none" }) ? [] : list
    }

    public func parseAnimationShorthand(_ value: String) -> CSSAnimation? {
        parseAnimationList(value).first
    }

    /// One `<single-animation>` (CSS Animations 1 §3.10). The first `<time>` is
    /// the duration and the second the delay; a keyword goes to the first
    /// property that accepts it *and has not been set yet*, and only a token no
    /// other property takes is the name — so `… paused none` is play-state
    /// `paused` + fill-mode `none` with no name, and `infinite infinite` is an
    /// infinite animation named `infinite`.
    private func parseSingleAnimation(_ raw: String) -> CSSAnimation? {
        let tokens = CSSValueParser.splitTopLevelComponents(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !tokens.isEmpty else { return nil }

        var animation = CSSAnimation()
        var timeValues: [Double] = []
        var haveTiming = false, haveCount = false, haveDirection = false
        var haveFill = false, havePlayState = false, haveName = false

        let directionKeywords: Set<String> = ["normal", "reverse", "alternate", "alternate-reverse"]
        let fillModeKeywords: Set<String> = ["none", "forwards", "backwards", "both"]

        for token in tokens {
            let lower = token.lowercased()
            if let time = parseTimeDurationValue(lower) {
                timeValues.append(time)
            } else if !haveTiming, isTimingFunctionToken(lower) {
                animation.timingFunction = parseTimingFunction(lower)
                haveTiming = true
            } else if !haveCount, lower == "infinite" {
                animation.iterationCount = .infinite
                haveCount = true
            } else if !haveCount, let count = Double(lower), count >= 0 {
                animation.iterationCount = .finite(count)
                haveCount = true
            } else if !haveDirection, directionKeywords.contains(lower) {
                animation.direction = parseAnimationDirection(lower)
                haveDirection = true
            } else if !haveFill, fillModeKeywords.contains(lower) {
                animation.fillMode = parseAnimationFillMode(lower)
                haveFill = true
            } else if !havePlayState, lower == "running" || lower == "paused" {
                animation.paused = lower == "paused"
                havePlayState = true
            } else if !haveName {
                // `<keyframes-name>`: an identifier (names are case-sensitive)
                // or a string.
                animation.name = token.count >= 2 && (token.hasPrefix("\"") || token.hasPrefix("'"))
                    ? String(token.dropFirst().dropLast()) : token
                haveName = true
            } else {
                return nil   // two names: invalid entry
            }
        }

        if timeValues.count >= 1 { animation.duration = max(0, timeValues[0]) }
        if timeValues.count >= 2 { animation.delay = timeValues[1] }

        return animation
    }

    // MARK: - Shared Timing Helpers

    public func parseTimeDuration(_ value: String) -> Double {
        parseTimeDurationValue(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? 0
    }

    private func parseTimeDurationValue(_ token: String) -> Double? {
        let t = token.trimmingCharacters(in: .whitespaces)
        if t.hasSuffix("ms") {
            if let ms = Double(t.dropLast(2)) { return ms / 1000.0 }
        } else if t.hasSuffix("s") {
            if let s = Double(t.dropLast(1)) { return s }
        }
        return nil
    }

    public func parseTimingFunction(_ value: String) -> CSSTimingFunction {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch v {
        case "ease": return .ease
        case "linear": return .linear
        case "ease-in": return .easeIn
        case "ease-out": return .easeOut
        case "ease-in-out": return .easeInOut
        default:
            // cubic-bezier(x1, y1, x2, y2)
            if v.hasPrefix("cubic-bezier("), v.hasSuffix(")") {
                let inner = v.dropFirst("cubic-bezier(".count).dropLast()
                let parts = inner.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                if parts.count == 4 {
                    return .cubicBezier(parts[0], parts[1], parts[2], parts[3])
                }
            }
            // Easing 1 §3.2: steps(<integer>[, <step-position>]?), step-start, step-end.
            if v == "step-start" { return .steps(1, .jumpStart) }
            if v == "step-end" { return .steps(1, .jumpEnd) }
            if v.hasPrefix("steps("), v.hasSuffix(")") {
                let parts = v.dropFirst("steps(".count).dropLast().split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                if let first = parts.first, let n = Int(first) {
                    let position: CSSStepPosition
                    switch parts.count > 1 ? parts[1] : "end" {
                    case "jump-start", "start": position = .jumpStart
                    case "jump-none": position = .jumpNone
                    case "jump-both": position = .jumpBoth
                    default: position = .jumpEnd
                    }
                    if n >= (position == .jumpNone ? 2 : 1) { return .steps(n, position) }
                }
            }
            return .ease
        }
    }

    private func isTimingFunctionKeyword(_ token: String) -> Bool {
        ["ease", "linear", "ease-in", "ease-out", "ease-in-out", "step-start", "step-end"].contains(token)
    }

    /// A `<easing-function>` token of a `transition`/`animation` shorthand.
    private func isTimingFunctionToken(_ token: String) -> Bool {
        isTimingFunctionKeyword(token) || token.hasPrefix("cubic-bezier(") || token.hasPrefix("steps(")
    }

    public func parseAnimationIterationCount(_ value: String) -> CSSAnimationIterationCount {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if v == "infinite" { return .infinite }
        if let count = Double(v), count >= 0 { return .finite(count) }
        return .finite(1)
    }

    public func parseAnimationDirection(_ value: String) -> CSSAnimationDirection {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "reverse": return .reverse
        case "alternate": return .alternate
        case "alternate-reverse": return .alternateReverse
        default: return .normal
        }
    }

    public func parseAnimationFillMode(_ value: String) -> CSSAnimationFillMode {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "forwards": return .forwards
        case "backwards": return .backwards
        case "both": return .both
        default: return .none
        }
    }

    // MARK: - Cursor Parser

    public func parseCursor(_ value: String) -> CSSCursor {
        // cursor can have fallbacks like "pointer, auto" — take the first recognized one
        let tokens = value.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        for token in tokens {
            // Strip url() fallbacks
            if token.hasPrefix("url(") { continue }
            if let cursor = CSSCursor(rawValue: token) {
                return cursor
            }
        }
        return .auto
    }

    // MARK: - Content Property

    /// Parses the CSS `content` property value.
    /// Returns the resolved string, or `nil` for `none` / `normal`.
    func parseContentValue(_ value: String) -> String? {
        // strings with their escapes decoded (`"a\A b"` is a newline, CSS Syntax 3 §4.3.7), concatenated;
        // `none`/`normal`/invalid → nil. Counters, quotes, `attr()` and images are resolved by `CSSContentParser` /
        // `CSSGeneratedContentPass`.
        CSSContentParser.literalString(value)
    }

    // MARK: - Border image

    static let borderImageRepeatKeywords: Set<String> = ["stretch", "repeat", "round", "space"]

    /// `url(…)` or a gradient.
    func parseBorderImageSource(_ raw: String) -> CSSBorderImage.Source? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        let l = t.lowercased()
        if l.hasPrefix("url("), t.hasSuffix(")") {
            var inner = String(t.dropFirst(4).dropLast()).trimmingCharacters(in: .whitespaces)
            if inner.count >= 2, let f = inner.first, (f == "\"" || f == "'"), inner.last == f {
                inner = String(inner.dropFirst().dropLast())
            }
            return inner.isEmpty ? nil : .url(inner)
        }
        if l.contains("gradient("), let g = parseLinearGradient(t) { return .gradient(g) }
        return nil
    }

    private func parseBorderImageRepeat(_ parts: [String]) -> (String, String)? {
        guard (1...2).contains(parts.count), parts.allSatisfy({ Self.borderImageRepeatKeywords.contains($0) }) else { return nil }
        return (parts[0], parts.count == 2 ? parts[1] : parts[0])
    }

    /// 1-4 values expanded to top, right, bottom, left.
    private func parseBorderImageValues(_ value: String, number: Bool, percent: Bool, length: Bool,
                                        auto: Bool, fill: Bool) -> ([CSSBorderImage.Value], Bool)? {
        var vals: [CSSBorderImage.Value] = []
        var sawFill = false
        for part in Self.splitTopLevelComponents(value.lowercased()) {
            if fill, part == "fill", !sawFill { sawFill = true; continue }
            if auto, part == "auto" { vals.append(.auto); continue }
            if part.hasSuffix("%"), let n = Double(part.dropLast()), n >= 0 {
                guard percent else { return nil }
                vals.append(.percent(CGFloat(n))); continue
            }
            if let n = Double(part) {
                guard n >= 0 else { return nil }
                if number { vals.append(.number(CGFloat(n))); continue }
                if n == 0, length { vals.append(.length(0)); continue }
                return nil
            }
            guard length, let v = parseLength(part), v >= 0 else { return nil }
            vals.append(.length(v))
        }
        guard (1...4).contains(vals.count) else { return nil }
        let e: [CSSBorderImage.Value]
        switch vals.count {
        case 1: e = [vals[0], vals[0], vals[0], vals[0]]
        case 2: e = [vals[0], vals[1], vals[0], vals[1]]
        case 3: e = [vals[0], vals[1], vals[2], vals[1]]
        default: e = vals
        }
        return (e, sawFill)
    }

    /// `<'border-image-source'> || <'border-image-slice'> [ / <'border-image-width'>
    /// | / <'border-image-width'>? / <'border-image-outset'> ]? || <'border-image-repeat'>`;
    /// omitted parts take their initial values.
    func parseBorderImageShorthand(_ value: String) -> CSSBorderImage? {
        var img = CSSBorderImage()
        var rest: [String] = []
        var repeats: [String] = []
        var sawSource = false
        for c in Self.splitTopLevelComponents(value.trimmingCharacters(in: .whitespaces)) {
            let l = c.lowercased()
            if l == "none" || l.hasPrefix("url(") || l.contains("gradient(") {
                guard !sawSource else { return nil }
                sawSource = true
                if l != "none" {
                    guard let src = parseBorderImageSource(c) else { return nil }
                    img.source = src
                }
            } else if Self.borderImageRepeatKeywords.contains(l) {
                repeats.append(l)
            } else {
                rest.append(c)
            }
        }
        if !repeats.isEmpty {
            guard let (x, y) = parseBorderImageRepeat(repeats) else { return nil }
            img.repeatX = x
            img.repeatY = y
        }
        let segs = rest.joined(separator: " ").split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard segs.count <= 3 else { return nil }
        if !segs[0].isEmpty {
            guard let (v, fill) = parseBorderImageValues(segs[0], number: true, percent: true, length: false,
                                                         auto: false, fill: true) else { return nil }
            img.slice = v
            img.fill = fill
        } else if segs.count > 1 {
            return nil   // a width/outset needs a slice before it
        }
        if segs.count >= 2, !segs[1].isEmpty {
            guard let (v, _) = parseBorderImageValues(segs[1], number: true, percent: true, length: true,
                                                      auto: true, fill: false) else { return nil }
            img.width = v
        }
        if segs.count == 3 {
            guard !segs[2].isEmpty, let (v, _) = parseBorderImageValues(segs[2], number: true, percent: false,
                                                                         length: true, auto: false, fill: false) else { return nil }
            img.outset = v
        }
        return img
    }

    // MARK: - Outline

    /// Parses the `outline` shorthand: `[width] [style] [color]` in any order.
    private func parseOutlineShorthand(_ value: String, style: inout ResolvedStyle) {
        let lower = value.lowercased().trimmingCharacters(in: .whitespaces)
        if lower == "none" || lower == "0" {
            style.outline.style = "none"
            style.outline.width = 0
            return
        }

        let parts = Self.splitTopLevelComponents(lower)
        let outlineStyles: Set<String> = ["none", "solid", "dashed", "dotted", "double", "groove", "ridge", "inset", "outset", "auto"]

        // CSS UI 4 §4.1: omitted components reset to their initial values — `medium`, `none`, `currentColor` — and
        // `auto` is a style (u04).
        var outline = CSSOutline()
        outline.width = 3
        outline.offset = style.outline.offset
        for part in parts {
            if outlineStyles.contains(part) {
                outline.style = part
            } else if let w = parseLineWidth(part) {
                outline.width = w
            } else if Self.isCurrentColorKeyword(part) || part == "invert" {
                outline.color = nil
            } else if let c = parseColor(part) {
                outline.color = c
            } else {
                return
            }
        }
        style.outline = outline
    }

    // MARK: - Vertical Align

    static let verticalAlignKeywords: Set<String> = [
        "baseline", "top", "middle", "bottom", "text-top", "text-bottom", "sub", "super"
    ]

    private func parseVerticalAlign(_ value: String) -> CSSVerticalAlign {
        switch value.lowercased().trimmingCharacters(in: .whitespaces) {
        case "baseline": return .baseline
        case "top": return .top
        case "middle": return .middle
        case "bottom": return .bottom
        case "text-top": return .textTop
        case "text-bottom": return .textBottom
        case "sub": return .sub
        case "super": return .super
        default: return .baseline
        }
    }

    // MARK: - Word Break

    /// CSS Text §5.5. `normal` must *reset*, which the old aliasing onto
    /// `word-break` could not express.
    static func parseOverflowWrap(_ value: String) -> CSSOverflowWrap {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "break-word": return .breakWord
        case "anywhere": return .anywhere
        default: return .normal
        }
    }

    private func parseWordBreak(_ value: String) -> CSSWordBreak {
        switch value.lowercased().trimmingCharacters(in: .whitespaces) {
        case "break-all": return .breakAll
        case "keep-all": return .keepAll
        case "break-word": return .breakWord
        default: return .normal
        }
    }

    // MARK: - Transform Origin
    // `parseTransformOriginValue` in Style/CSSTransform.swift.

    // MARK: - Border Shorthand Parsers

    /// Parses `border-width` shorthand: 1–4 values.
    /// Parses `border-width` shorthand: 1–4 `<line-width>`s, all or nothing.
    private func parseBorderWidthShorthand(_ value: String, style: inout ResolvedStyle) -> Bool {
        let parts = Self.splitTopLevelComponents(value)
        guard parts.count <= 4, let sides = Self.expandBoxSides(parts),
              let t = parseLineWidth(sides.top), let r = parseLineWidth(sides.right),
              let b = parseLineWidth(sides.bottom), let l = parseLineWidth(sides.left) else { return false }
        if parts.count == 1 {
            style.border.specifiedWidth = t
            style.border.clearPerSide(.width)   // one value sets all four sides
            return true
        }
        style.border.specifiedTopWidth = t
        style.border.specifiedRightWidth = r
        style.border.specifiedBottomWidth = b
        style.border.specifiedLeftWidth = l
        return true
    }

    /// Parses `border-color` shorthand: 1–4 `<color>`s, all or nothing.
    /// `currentColor` components stay `currentColor` (Color 4 §6.3).
    private func parseBorderColorShorthand(_ value: String, style: inout ResolvedStyle) -> Bool {
        let tokens = Self.splitTopLevelComponents(value)
        guard tokens.count <= 4, let sides = Self.expandBoxSides(tokens) else { return false }
        // nil = currentColor
        func component(_ t: String) -> Color?? {
            if Self.isCurrentColorKeyword(t) { return .some(nil) }
            return parseColor(t).map { .some($0) }
        }
        guard let t = component(sides.top), let r = component(sides.right),
              let b = component(sides.bottom), let l = component(sides.left) else { return false }
        let current = style.color ?? .black
        if tokens.count == 1 {
            style.border.clearPerSide(.color)   // one value sets all four sides
            if let t { style.border.color = t } else { style.border.setCurrentColor(side: nil, provisional: current) }
            return true
        }
        for (side, c) in [("top", t), ("right", r), ("bottom", b), ("left", l)] {
            if let c {
                switch side {
                case "top": style.border.topColor = c
                case "right": style.border.rightColor = c
                case "bottom": style.border.bottomColor = c
                default: style.border.leftColor = c
                }
            } else {
                style.border.setCurrentColor(side: side, provisional: current)
            }
        }
        return true
    }

    /// Parses `border-style` shorthand: 1–4 `<line-style>`s, all or nothing.
    private func parseBorderStyleShorthand(_ value: String, style: inout ResolvedStyle) -> Bool {
        let parts = Self.splitTopLevelComponents(value.lowercased())
        guard parts.count <= 4, let sides = Self.expandBoxSides(parts),
              parts.allSatisfy({ Self.borderStyleKeywords.contains($0) }) else { return false }
        if parts.count == 1 {
            style.border.style = sides.top
            style.border.clearPerSide(.style)   // one value sets all four sides
            return true
        }
        style.border.topStyle = sides.top; style.border.rightStyle = sides.right
        style.border.bottomStyle = sides.bottom; style.border.leftStyle = sides.left
        return true
    }

    // MARK: - Grid Parsers
    // Moved to `Style/CSSGridTemplate.swift`.

    // MARK: - Border Radius Shorthand

    /// Parses `border-radius` (Backgrounds 3 §5.1): `<length-percentage>{1,4} [ / <length-percentage>{1,4} ]?` —
    /// horizontal radii, then optionally the vertical ones, each list expanded top-left, top-right, bottom-right,
    /// bottom-left like `margin`; an omitted vertical list copies the horizontal one. Percentages refer to the border
    /// box (resolved at paint by `CSSBorderRadius.used(in:)`). the slash form used to be dropped and `50%` was read as
    /// 50 px.
    private func parseBorderRadiusShorthand(_ value: String, style: inout ResolvedStyle) {
        // The `/` between the horizontal and vertical radii is a top-level one: a `calc(12 * (1rem / 14.4))` radius (a
        // search site's design tokens) has its own, and splitting there dropped the whole declaration.
        var halves: [Substring] = []
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        var depth = 0
        var start = trimmed.startIndex
        for i in trimmed.indices {
            switch trimmed[i] {
            case "(": depth += 1
            case ")": depth = max(0, depth - 1)
            case "/" where depth == 0:
                halves.append(trimmed[start..<i])
                start = trimmed.index(after: i)
            default: break
            }
        }
        halves.append(trimmed[start...])
        guard halves.count == 1 || halves.count == 2 else { return }
        func list(_ s: Substring) -> [CSSLengthPercent]? {
            let parts = Self.splitTopLevelComponents(String(s))
            guard (1...4).contains(parts.count) else { return nil }
            var out: [CSSLengthPercent] = []
            for part in parts {
                guard let v = parseRadiusLength(part) else { return nil }
                out.append(v)
            }
            // tl, tr, br, bl
            switch out.count {
            case 1: return [out[0], out[0], out[0], out[0]]
            case 2: return [out[0], out[1], out[0], out[1]]
            case 3: return [out[0], out[1], out[2], out[1]]
            default: return out
            }
        }
        guard let h = list(halves[0]) else { return }
        var v = h
        if halves.count == 2 {
            guard let vv = list(halves[1]) else { return }
            v = vv
        }
        for corner in 0..<4 {
            style.borderRadius.setCorner(corner, horizontal: h[corner], vertical: v[corner])
        }
    }

    /// One `<length-percentage [0,∞]>` of a radius.
    private func parseRadiusLength(_ raw: String) -> CSSLengthPercent? {
        let t = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if t.hasSuffix("%"), let n = Double(t.dropLast()) {
            return n >= 0 ? .percent(CGFloat(n)) : nil
        }
        guard let v = parseLength(t), v >= 0 else { return nil }
        return .px(v)
    }

    /// A corner longhand: `<length-percentage>{1,2}` (horizontal, vertical).
    private func parseCornerRadius(_ value: String) -> (CSSLengthPercent, CSSLengthPercent)? {
        let parts = Self.splitTopLevelComponents(value)
        guard (1...2).contains(parts.count), let h = parseRadiusLength(parts[0]) else { return nil }
        if parts.count == 1 { return (h, h) }
        guard let v = parseRadiusLength(parts[1]) else { return nil }
        return (h, v)
    }

    // MARK: - contain / clip

    /// CSS Containment 2 §2 `contain`. nil = invalid.
    static func parseContain(_ value: String) -> CSSContain? {
        let words = value.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
        guard !words.isEmpty else { return nil }
        if words.count == 1 {
            switch words[0] {
            case "none": return []
            case "strict": return [.size, .layout, .style, .paint]
            case "content": return [.layout, .style, .paint]
            default: break
            }
        }
        var out: CSSContain = []
        for w in words {
            let flag: CSSContain
            switch w {
            case "size": flag = .size
            case "inline-size": flag = .inlineSize
            case "layout": flag = .layout
            case "style": flag = .style
            case "paint": flag = .paint
            default: return nil
            }
            if out.contains(flag) { return nil }
            out.insert(flag)
        }
        if out.contains(.size) && out.contains(.inlineSize) { return nil }
        return out
    }

    /// `rect(<top>, <right>, <bottom>, <left>)` — each a `<length>` or `auto`;
    /// the legacy comma-less form is accepted too (Masking 1 §6.1).
    func parseClipRect(_ value: String) -> CSSClipRect? {
        guard value.hasPrefix("rect("), value.hasSuffix(")") else { return nil }
        let inner = value.dropFirst(5).dropLast()
        let parts = inner.contains(",")
            ? inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            : inner.split(separator: " ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard parts.count == 4 else { return nil }
        var v: [CGFloat?] = []
        for p in parts {
            if p == "auto" { v.append(nil); continue }
            guard !p.hasSuffix("%"), let len = parseLength(p) else { return nil }
            v.append(len)
        }
        return CSSClipRect(top: v[0], right: v[1], bottom: v[2], left: v[3])
    }

    // MARK: - Filter

    /// Parses `filter` value: `blur(5px) brightness(0.8) grayscale(100%) ...`
    private func parseFilter(_ value: String) -> CSSFilter {
        let lower = value.lowercased().trimmingCharacters(in: .whitespaces)
        if lower == "none" { return CSSFilter() }

        var filter = CSSFilter()

        // Match function calls like blur(5px), brightness(0.8), etc.
        var scanner = lower[lower.startIndex...]
        while let parenStart = scanner.firstIndex(of: "(") {
            let funcName = String(scanner[scanner.startIndex..<parenStart]).trimmingCharacters(in: .whitespaces)
            // Depth-aware close paren so nested colour functions
            // (`drop-shadow(0 1px 2px rgba(0,0,0,.4))`) do not truncate the scan.
            var depth = 1
            var parenEnd = scanner.index(after: parenStart)
            while parenEnd < scanner.endIndex {
                let ch = scanner[parenEnd]
                if ch == "(" { depth += 1 }
                if ch == ")" {
                    depth -= 1
                    if depth == 0 { break }
                }
                parenEnd = scanner.index(after: parenEnd)
            }
            guard parenEnd < scanner.endIndex else { break }
            let argStr = String(scanner[scanner.index(after: parenStart)..<parenEnd]).trimmingCharacters(in: .whitespaces)

            // append in specified order. Filter Effects 1 §13: an omitted amount is 1 (blur / hue-rotate: 0), negative
            // values are invalid, and grayscale/invert/opacity/sepia clamp amounts over 100 % to 1.
            let amount: Double? = argStr.isEmpty ? 1 : parseFilterNumericArg(argStr).flatMap { $0 >= 0 ? $0 : nil }
            switch funcName {
            case "blur":
                if argStr.isEmpty { filter.functions.append(.blur(0)) }
                else if let v = parseLength(argStr), v >= 0 { filter.functions.append(.blur(v)) }
            case "brightness":
                if let v = amount { filter.functions.append(.brightness(v)) }
            case "contrast":
                if let v = amount { filter.functions.append(.contrast(v)) }
            case "grayscale":
                if let v = amount { filter.functions.append(.grayscale(min(1, v))) }
            case "saturate":
                if let v = amount { filter.functions.append(.saturate(v)) }
            case "opacity":
                if let v = amount { filter.functions.append(.opacity(min(1, v))) }
            case "sepia":
                if let v = amount { filter.functions.append(.sepia(min(1, v))) }
            case "invert":
                if let v = amount { filter.functions.append(.invert(min(1, v))) }
            case "hue-rotate":
                if argStr.isEmpty { filter.functions.append(.hueRotate(0)) }
                else if let v = Self.parseAngleDegrees(argStr) { filter.functions.append(.hueRotate(v)) }
            default:
                // `drop-shadow()` is deliberately not a colour-matrix term: it
                // is a separate compositing pass, parsed by `parseDropShadows`
                // into `style.dropShadows` and painted as a layer shadow.
                // Everything else (`url()`, `backdrop-filter`-only functions) is
                // genuinely unsupported.
                break
            }

            scanner = scanner[scanner.index(after: parenEnd)...]
        }

        return filter
    }

    /// Parses a filter function argument that can be a number or percentage.
    /// An `<angle>` in degrees. `filter: hue-rotate(90deg | 1.57rad | .25turn | 100grad)`.
    static func parseAngleDegrees(_ arg: String) -> Double? {
        let a = arg.trimmingCharacters(in: .whitespaces).lowercased()
        if a == "0" { return 0 }
        func num(_ suffix: String) -> Double? {
            a.hasSuffix(suffix) ? Double(a.dropLast(suffix.count)) : nil
        }
        if let v = num("deg") { return v }
        if let v = num("rad") { return v * 180 / Double.pi }
        if let v = num("grad") { return v * 0.9 }
        if let v = num("turn") { return v * 360 }
        return Double(a)
    }

    private func parseFilterNumericArg(_ arg: String) -> Double? {
        if arg.hasSuffix("%") {
            if let v = Double(arg.dropLast()) { return v / 100.0 }
        }
        return Double(arg)
    }
}

nonisolated private extension Array {
    subscript(safe index: Int) -> Element? {
        guard indices.contains(index) else { return nil }
        return self[index]
    }
}

// MARK: - CSS Color 4 / 5 colour syntax

nonisolated extension CSSValueParser {

    /// A colour in (gamma-encoded) sRGB; channels may leave 0…1 for a colour
    /// outside the sRGB gamut until `swiftUIColor` clips it.
    struct RGBA {
        var r: Double, g: Double, b: Double, a: Double
    }

    static func swiftUIColor(_ c: RGBA) -> Color {
        func clip(_ x: Double) -> Double { x.isNaN ? 0 : Swift.max(0, Swift.min(1, x)) }
        return Color(.sRGB, red: clip(c.r), green: clip(c.g), blue: clip(c.b), opacity: clip(c.a))
    }

    /// Parses a lowercased, trimmed colour (not `currentColor`) into sRGB.
    /// `nil` for anything Color 4/5 does not define.
    static func parseColorRGBA(_ v: String) -> RGBA? {
        if let named = namedColors[v] { return rgba(of: named) }
        if v == "transparent" { return RGBA(r: 0, g: 0, b: 0, a: 0) }
        if v.hasPrefix("#") { return parseHex(v.dropFirst()) }
        if let system = systemColors[v] { return system }
        guard let open = v.firstIndex(of: "("), v.hasSuffix(")") else { return nil }
        let name = String(v[..<open])
        let inner = String(v[v.index(after: open)..<v.index(before: v.endIndex)])
        switch name {
        case "rgb", "rgba": return parseRGB(inner)
        case "hsl", "hsla": return parseHSL(inner)
        case "hwb": return parseHWB(inner)
        case "lab", "lch", "oklab", "oklch": return parseLabFamily(name, inner)
        case "color": return parseColorFunction(inner)
        case "color-mix": return parseColorMix(inner)
        case "light-dark":
            // Color 5 §5: the page renders in the light scheme.
            let parts = splitTopLevelCommaList(inner)
            guard parts.count == 2 else { return nil }
            return parseColorRGBA(parts[0])
        default: return nil
        }
    }

    static func rgba(of color: Color) -> RGBA {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return RGBA(r: Double(r), g: Double(g), b: Double(b), a: Double(a))
    }

    /// Color 4 §5.2: 3, 4, 6 or 8 hex digits — any other length, or a
    /// non-hex character, is not a colour (`#12345`, `#ggg`).
    static func parseHex(_ hex: Substring) -> RGBA? {
        var digits: [Double] = []
        for ch in hex {
            guard let d = ch.hexDigitValue else { return nil }
            digits.append(Double(d))
        }
        switch digits.count {
        case 3, 4:
            return RGBA(r: digits[0] / 15, g: digits[1] / 15, b: digits[2] / 15,
                        a: digits.count == 4 ? digits[3] / 15 : 1)
        case 6, 8:
            func pair(_ i: Int) -> Double { (digits[i] * 16 + digits[i + 1]) / 255 }
            return RGBA(r: pair(0), g: pair(2), b: pair(4), a: digits.count == 8 ? pair(6) : 1)
        default:
            return nil
        }
    }

    // MARK: Component lists

    /// One channel of a colour function.
    enum ColorArg {
        case number(Double)
        case percent(Double)
        /// An angle, in degrees.
        case angle(Double)
        case none
    }

    /// The arguments of a colour function in either syntax: the legacy comma
    /// form (Color 4 §5.1 `rgb(1, 2, 3, .5)`) or the modern space form with an
    /// optional `/ <alpha>`.
    struct ColorArgs {
        var channels: [ColorArg]
        var alpha: ColorArg?
        var legacy: Bool
    }

    static func parseColorArg(_ raw: String) -> ColorArg? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t == "none" { return ColorArg.none }
        if CSSCalc.isMathFunction(t) {
            guard let r = CSSCalc.evaluate(t, accepts: [.number, .percent, .angle], percentAs: nil,
                                           resolve: { _, _ in nil }) else { return nil }
            switch (r.type, r.value) {
            case (.number, .linear(let s, _)): return .number(s)
            case (.percent, .linear(_, let p)): return .percent(p)
            case (.angle, .linear(let s, _)): return .angle(s)
            default: return nil
            }
        }
        guard let (n, unit) = scanNumeric(t) else { return nil }
        switch unit {
        case "": return .number(n)
        case "%": return .percent(n)
        default:
            if let k = CSSCalc.angleUnits[unit] { return .angle(n * k) }
            return nil
        }
    }

    /// Splits at top-level commas / whitespace / `/`, then parses each part.
    static func parseColorArgs(_ inner: String, channelCount: Int = 3) -> ColorArgs? {
        var parts: [String] = []
        var current = ""
        var depth = 0
        var sawComma = false
        var slashIndex: Int? = nil
        func flush() {
            let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { parts.append(t) }
            current = ""
        }
        for ch in inner {
            if ch == "(" { depth += 1 }
            if ch == ")" { depth -= 1 }
            if depth == 0 && (ch == "," || ch == "/" || ch == " " || ch == "\t" || ch == "\n") {
                flush()
                if ch == "," { sawComma = true }
                if ch == "/" {
                    guard slashIndex == nil else { return nil }
                    slashIndex = parts.count
                }
                continue
            }
            current.append(ch)
        }
        flush()
        var args: [ColorArg] = []
        for p in parts {
            guard let a = parseColorArg(p) else { return nil }
            args.append(a)
        }
        if sawComma {
            // Legacy: `a, b, c[, alpha]` — commas only, no `/`, no `none`.
            let commaCount = inner.reduce(0) { $0 + ($1 == "," ? 1 : 0) }
            guard slashIndex == nil, commaCount == args.count - 1,
                  args.count == channelCount || args.count == channelCount + 1,
                  !args.contains(where: { if case .none = $0 { return true }; return false }) else { return nil }
            return ColorArgs(channels: Array(args.prefix(channelCount)),
                             alpha: args.count > channelCount ? args[channelCount] : nil, legacy: true)
        }
        if let slash = slashIndex {
            guard slash == channelCount, args.count == channelCount + 1 else { return nil }
            return ColorArgs(channels: Array(args.prefix(channelCount)), alpha: args[channelCount], legacy: false)
        }
        guard args.count == channelCount else { return nil }
        return ColorArgs(channels: args, alpha: nil, legacy: false)
    }

    /// `<alpha-value> | none`, clamped.
    static func alphaValue(_ arg: ColorArg?) -> Double? {
        switch arg {
        case nil: return 1
        case .number(let n)?: return Swift.max(0, Swift.min(1, n))
        case .percent(let p)?: return Swift.max(0, Swift.min(1, p / 100))
        case .none?: return 0
        case .angle?: return nil
        }
    }

    /// A hue in degrees (`<number> | <angle>`, or `none` = 0).
    static func hueValue(_ arg: ColorArg) -> Double? {
        switch arg {
        case .number(let n), .angle(let n): return n
        case .none: return 0
        case .percent: return nil
        }
    }

    // MARK: rgb() / hsl() / hwb()

    /// Color 4 §5.1. Legacy: three numbers or three percentages, never mixed.
    /// Modern: each channel a number, a percentage or `none`. Out-of-range
    /// channels clamp.
    static func parseRGB(_ inner: String) -> RGBA? {
        guard let args = parseColorArgs(inner) else { return nil }
        if args.legacy {
            let allNumbers = args.channels.allSatisfy { if case .number = $0 { return true }; return false }
            let allPercents = args.channels.allSatisfy { if case .percent = $0 { return true }; return false }
            guard allNumbers || allPercents else { return nil }
        }
        var c: [Double] = []
        for ch in args.channels {
            switch ch {
            case .number(let n): c.append(Swift.max(0, Swift.min(255, n)) / 255)
            case .percent(let p): c.append(Swift.max(0, Swift.min(100, p)) / 100)
            case .none: c.append(0)
            case .angle: return nil
            }
        }
        guard let a = alphaValue(args.alpha) else { return nil }
        return RGBA(r: c[0], g: c[1], b: c[2], a: a)
    }

    /// Saturation / lightness / whiteness / blackness as 0…1: a percentage,
    /// a number in the same 0…100 scale (modern syntax only), or `none`.
    static func unitComponent(_ arg: ColorArg, legacy: Bool) -> Double? {
        switch arg {
        case .percent(let p): return Swift.max(0, Swift.min(100, p)) / 100
        case .number(let n): return legacy ? nil : Swift.max(0, Swift.min(100, n)) / 100
        case .none: return 0
        case .angle: return nil
        }
    }

    static func hslToRGB(h: Double, s: Double, l: Double) -> (Double, Double, Double) {
        // Color 4 §7.1 sample algorithm.
        var hue = h.truncatingRemainder(dividingBy: 360)
        if hue < 0 { hue += 360 }
        func f(_ n: Double) -> Double {
            let k = (n + hue / 30).truncatingRemainder(dividingBy: 12)
            let a = s * Swift.min(l, 1 - l)
            return l - a * Swift.max(-1, Swift.min(k - 3, 9 - k, 1))
        }
        return (f(0), f(8), f(4))
    }

    /// Color 4 §7: `hsl()`/`hsla()`; the legacy form wants percentages.
    static func parseHSL(_ inner: String) -> RGBA? {
        guard let args = parseColorArgs(inner),
              let h = hueValue(args.channels[0]),
              let s = unitComponent(args.channels[1], legacy: args.legacy),
              let l = unitComponent(args.channels[2], legacy: args.legacy),
              let a = alphaValue(args.alpha) else { return nil }
        let (r, g, b) = hslToRGB(h: h, s: s, l: l)
        return RGBA(r: r, g: g, b: b, a: a)
    }

    /// Color 4 §8: `hwb(H W B [/ A])`, modern syntax only. When W + B ≥ 1 the
    /// result is the grey W / (W + B).
    static func parseHWB(_ inner: String) -> RGBA? {
        guard let args = parseColorArgs(inner), !args.legacy,
              let h = hueValue(args.channels[0]),
              let w = unitComponent(args.channels[1], legacy: false),
              let bl = unitComponent(args.channels[2], legacy: false),
              let a = alphaValue(args.alpha) else { return nil }
        if w + bl >= 1 {
            let grey = w / (w + bl)
            return RGBA(r: grey, g: grey, b: grey, a: a)
        }
        let (r, g, b) = hslToRGB(h: h, s: 1, l: 0.5)
        func mix(_ c: Double) -> Double { c * (1 - w - bl) + w }
        return RGBA(r: mix(r), g: mix(g), b: mix(b), a: a)
    }

    // MARK: lab() / lch() / oklab() / oklch() / color()

    static func gammaEncode(_ x: Double) -> Double {
        let ax = Swift.abs(x)
        let e = ax <= 0.0031308 ? 12.92 * ax : 1.055 * pow(ax, 1 / 2.4) - 0.055
        return x < 0 ? -e : e
    }

    static func gammaDecode(_ x: Double) -> Double {
        let ax = Swift.abs(x)
        let d = ax <= 0.04045 ? ax / 12.92 : pow((ax + 0.055) / 1.055, 2.4)
        return x < 0 ? -d : d
    }

    static func oklabToLinearSRGB(_ L: Double, _ a: Double, _ b: Double) -> (Double, Double, Double) {
        let l = pow(L + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m = pow(L - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s = pow(L - 0.0894841775 * a - 1.2914855480 * b, 3)
        return (4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
    }

    static func linearSRGBToOklab(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    /// CIE Lab (D50) → linear sRGB (Bradford-adapted to D65).
    static func labToLinearSRGB(_ L: Double, _ a: Double, _ b: Double) -> (Double, Double, Double) {
        let kappa = 24389.0 / 27, epsilon = 216.0 / 24389
        let fy = (L + 16) / 116, fx = a / 500 + fy, fz = fy - b / 200
        let xr = pow(fx, 3) > epsilon ? pow(fx, 3) : (116 * fx - 16) / kappa
        let yr = L > kappa * epsilon ? pow(fy, 3) : L / kappa
        let zr = pow(fz, 3) > epsilon ? pow(fz, 3) : (116 * fz - 16) / kappa
        return xyzD50ToLinearSRGB(xr * 0.3457 / 0.3585, yr, zr * (1 - 0.3457 - 0.3585) / 0.3585)
    }

    static func xyzD50ToLinearSRGB(_ x: Double, _ y: Double, _ z: Double) -> (Double, Double, Double) {
        (3.1341359569958707 * x - 1.6173863321612538 * y - 0.4906619460083532 * z,
         -0.978795502912089 * x + 1.916254567259524 * y + 0.03344273116131949 * z,
         0.07195537988411677 * x - 0.2289768264158322 * y + 1.405386058324125 * z)
    }

    static func xyzD65ToLinearSRGB(_ x: Double, _ y: Double, _ z: Double) -> (Double, Double, Double) {
        (3.2409699419045226 * x - 1.537383177570094 * y - 0.4986107602930034 * z,
         -0.9692436362808796 * x + 1.8759675015077202 * y + 0.04155505740717559 * z,
         0.05563007969699366 * x - 0.20397695888897652 * y + 1.0569715142428786 * z)
    }

    static func displayP3ToLinearSRGB(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        // Linear P3 → XYZ D65 → linear sRGB, folded into one matrix.
        (1.2249401 * r - 0.2249404 * g + 0.0 * b,
         -0.0420569 * r + 1.0420571 * g + 0.0 * b,
         -0.0196376 * r - 0.0786361 * g + 1.0982735 * b)
    }

    static func fromLinear(_ c: (Double, Double, Double), alpha: Double) -> RGBA {
        RGBA(r: gammaEncode(c.0), g: gammaEncode(c.1), b: gammaEncode(c.2), a: alpha)
    }

    /// Color 4 §9: `lab()`, `lch()`, `oklab()`, `oklch()` (modern syntax).
    /// Percentage references: L 100 % = 100 (lab/lch) or 1 (ok*); a/b 100 % =
    /// 125 (lab) or 0.4 (oklab); C 100 % = 150 (lch) or 0.4 (oklch).
    static func parseLabFamily(_ name: String, _ inner: String) -> RGBA? {
        guard let args = parseColorArgs(inner), !args.legacy, let alpha = alphaValue(args.alpha) else { return nil }
        let ok = name.hasPrefix("ok")
        func scalar(_ arg: ColorArg, percentRef: Double) -> Double? {
            switch arg {
            case .number(let n): return n
            case .percent(let p): return p / 100 * percentRef
            case .none: return 0
            case .angle: return nil
            }
        }
        guard let L = scalar(args.channels[0], percentRef: ok ? 1 : 100) else { return nil }
        let lightness = Swift.max(0, L)
        if name.hasSuffix("lab") {
            guard let a = scalar(args.channels[1], percentRef: ok ? 0.4 : 125),
                  let b = scalar(args.channels[2], percentRef: ok ? 0.4 : 125) else { return nil }
            return fromLinear(ok ? oklabToLinearSRGB(lightness, a, b) : labToLinearSRGB(lightness, a, b), alpha: alpha)
        }
        guard let c = scalar(args.channels[1], percentRef: ok ? 0.4 : 150),
              let h = hueValue(args.channels[2]) else { return nil }
        let chroma = Swift.max(0, c)
        let rad = h * Double.pi / 180
        let a = chroma * cos(rad), b = chroma * sin(rad)
        return fromLinear(ok ? oklabToLinearSRGB(lightness, a, b) : labToLinearSRGB(lightness, a, b), alpha: alpha)
    }

    /// Color 4 §10 `color(<space> c1 c2 c3 [/ A])`.
    static func parseColorFunction(_ inner: String) -> RGBA? {
        let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let space = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).first else { return nil }
        let rest = String(trimmed.dropFirst(space.count))
        guard let args = parseColorArgs(rest), !args.legacy, let alpha = alphaValue(args.alpha) else { return nil }
        var c: [Double] = []
        for ch in args.channels {
            switch ch {
            case .number(let n): c.append(n)
            case .percent(let p): c.append(p / 100)
            case .none: c.append(0)
            case .angle: return nil
            }
        }
        switch space {
        case "srgb", "a98-rgb", "prophoto-rgb", "rec2020":
            // The wide-gamut RGB spaces are approximated as sRGB.
            return RGBA(r: c[0], g: c[1], b: c[2], a: alpha)
        case "srgb-linear":
            return fromLinear((c[0], c[1], c[2]), alpha: alpha)
        case "display-p3":
            return fromLinear(displayP3ToLinearSRGB(gammaDecode(c[0]), gammaDecode(c[1]), gammaDecode(c[2])), alpha: alpha)
        case "xyz", "xyz-d65":
            return fromLinear(xyzD65ToLinearSRGB(c[0], c[1], c[2]), alpha: alpha)
        case "xyz-d50":
            return fromLinear(xyzD50ToLinearSRGB(c[0], c[1], c[2]), alpha: alpha)
        default:
            return nil
        }
    }

    // MARK: color-mix() (Color 5 §2)

    /// `color-mix(in <space>, <color> <p>?, <color> <p>?)`, interpolated with
    /// premultiplied alpha in sRGB (`srgb`, `hsl`, `hwb`), linear sRGB, or
    /// Oklab (`oklab`, `oklch`, `lab`, `lch`, `xyz*` — hue interpolation is
    /// approximated by the rectangular form).
    static func parseColorMix(_ inner: String) -> RGBA? {
        let parts = splitTopLevelCommaList(inner)
        guard parts.count == 3 else { return nil }
        let method = parts[0].split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
        guard method.count >= 2, method[0] == "in" else { return nil }
        let space = method[1]
        func colorAndPercent(_ part: String) -> (RGBA, Double?)? {
            var tokens = splitTopLevelComponents(part)
            var pct: Double? = nil
            if let last = tokens.last, let (n, unit) = scanNumeric(last), unit == "%" {
                pct = n; tokens.removeLast()
            } else if let first = tokens.first, let (n, unit) = scanNumeric(first), unit == "%" {
                pct = n; tokens.removeFirst()
            }
            if let p = pct, p < 0 || p > 100 { return nil }
            guard tokens.count == 1, let c = parseColorRGBA(tokens[0]) else { return nil }
            return (c, pct)
        }
        guard let (c1, p1raw) = colorAndPercent(parts[1]), let (c2, p2raw) = colorAndPercent(parts[2]) else { return nil }
        var p1 = p1raw ?? (p2raw.map { 100 - $0 } ?? 50)
        var p2 = p2raw ?? (100 - p1)
        let sum = p1 + p2
        guard sum > 0 else { return nil }
        let alphaMultiplier = sum < 100 ? sum / 100 : 1
        p1 /= sum; p2 /= sum

        func toSpace(_ c: RGBA) -> (Double, Double, Double) {
            switch space {
            case "srgb", "hsl", "hwb": return (c.r, c.g, c.b)
            case "srgb-linear": return (gammaDecode(c.r), gammaDecode(c.g), gammaDecode(c.b))
            default: return linearSRGBToOklab(gammaDecode(c.r), gammaDecode(c.g), gammaDecode(c.b))
            }
        }
        func fromSpace(_ v: (Double, Double, Double), _ a: Double) -> RGBA {
            switch space {
            case "srgb", "hsl", "hwb": return RGBA(r: v.0, g: v.1, b: v.2, a: a)
            case "srgb-linear": return fromLinear(v, alpha: a)
            default: return fromLinear(oklabToLinearSRGB(v.0, v.1, v.2), alpha: a)
            }
        }
        let v1 = toSpace(c1), v2 = toSpace(c2)
        let a = c1.a * p1 + c2.a * p2
        guard a > 0 else { return RGBA(r: 0, g: 0, b: 0, a: 0) }
        func mix(_ x: Double, _ y: Double) -> Double { (x * c1.a * p1 + y * c2.a * p2) / a }
        return fromSpace((mix(v1.0, v2.0), mix(v1.1, v2.1), mix(v1.2, v2.2)), a * alphaMultiplier)
    }

    // MARK: System colours (Color 4 §6.2), light scheme, WebKit iOS values

    static let systemColors: [String: RGBA] = {
        func rgb(_ r: Double, _ g: Double, _ b: Double) -> RGBA { RGBA(r: r / 255, g: g / 255, b: b / 255, a: 1) }
        let black = rgb(0, 0, 0), white = rgb(255, 255, 255)
        return [
            "canvas": white, "canvastext": black,
            "linktext": rgb(0, 0, 238), "visitedtext": rgb(85, 26, 139), "activetext": rgb(255, 0, 0),
            "buttonface": rgb(239, 239, 239), "buttontext": black, "buttonborder": rgb(118, 118, 118),
            "field": white, "fieldtext": black,
            "highlight": rgb(181, 213, 255), "highlighttext": black,
            "selecteditem": rgb(0, 122, 255), "selecteditemtext": white,
            "mark": rgb(255, 255, 0), "marktext": black, "graytext": rgb(128, 128, 128),
            "accentcolor": rgb(0, 122, 255), "accentcolortext": white,
            // CSS 2 deprecated system colours.
            "activeborder": white, "activecaption": white, "appworkspace": white, "background": white,
            "buttonhighlight": white, "buttonshadow": rgb(136, 136, 136), "captiontext": black,
            "inactiveborder": white, "inactivecaption": white, "inactivecaptiontext": rgb(128, 128, 128),
            "infobackground": white, "infotext": black, "menu": white, "menutext": black,
            "scrollbar": white, "threeddarkshadow": rgb(102, 102, 102), "threedface": rgb(192, 192, 192),
            "threedhighlight": white, "threedlightshadow": rgb(192, 192, 192), "threedshadow": rgb(136, 136, 136),
            "window": white, "windowframe": rgb(204, 204, 204), "windowtext": black,
            // WebKit extensions.
            "-webkit-link": rgb(0, 0, 238), "-webkit-activelink": rgb(255, 0, 0),
            "-webkit-text": black, "-webkit-focus-ring-color": rgb(16, 16, 16),
            "-apple-system-blue": rgb(0, 122, 255), "-apple-system-red": rgb(255, 59, 48),
            "-apple-system-green": rgb(52, 199, 89), "-apple-system-orange": rgb(255, 149, 0),
            "-apple-system-yellow": rgb(255, 204, 0), "-apple-system-purple": rgb(175, 82, 222),
            "-apple-system-pink": rgb(255, 45, 85), "-apple-system-gray": rgb(142, 142, 147),
            "-apple-system-label": black, "-apple-system-secondary-label": RGBA(r: 60 / 255, g: 60 / 255, b: 67 / 255, a: 0.6),
            "-apple-system-background": white, "-apple-system-grouped-background": rgb(242, 242, 247),
        ]
    }()
}
