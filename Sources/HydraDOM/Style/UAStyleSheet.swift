import SwiftUI

// MARK: - HTML user-agent stylesheet (HTML §15.3 "Rendering")
//
// The UA origin of the cascade: `applyUserAgentDefaults` is the HTML UA sheet (as WebKit's `html.css` ships it, values
// measured against iOS WKWebView) and `applyPresentationalAttributes` the presentational hints (§15.3.x "maps to the
// pixel length property"…). Both run before any author declaration, and `computeResolvedStyle` snapshots the result as
// the `revert` origin, so every rule here is overridable by author CSS exactly like a UA rule — do not put UA behaviour
// into layout or paint as special cases. Split out of `StyleResolver.swift` by the sheet pass.
nonisolated extension StyleResolver {

    /// Apply browser user-agent default styles for HTML element types.
    /// These are the lowest-priority styles in the cascade and can be
    /// overridden by any author stylesheet or inline style.
    /// Mobile Safari's default text colour for `<button>` / button-like inputs.
    static let formControlTextColor = Color(.sRGB, red: 0, green: 136.0 / 255.0, blue: 1, opacity: 1)
    /// WebKit iOS `button:disabled` text (measured on a product site: rgba(60, 60, 67, 0.298)).
    static let disabledButtonTextColor = Color(.sRGB, red: 60.0 / 255, green: 60.0 / 255, blue: 67.0 / 255, opacity: 0.298)

    /// html.css `input, textarea, select, button { color: FieldText; letter-spacing: normal; word-spacing: normal;
    /// text-transform: none; text-indent: 0; text-shadow: none }` — a control does not inherit the page's text styling
    /// (a product site's buttons inherited −0.374 px letter-spacing). FieldText is black in WebKit iOS's light scheme;
    /// the button / submit / select rules below replace it with their own.
    static func applyControlTextResets(to style: inout ResolvedStyle) {
        style.color = .black
        style.letterSpacing = 0
        style.wordSpacing = 0
        style.textTransform = CSSTextTransform.none
        style.textIndent = 0
        style.textIndentPercent = nil
        style.textIndentSpecified = true
        style.textShadows = []
        // html.css `input, textarea, select, button { … text-align: start }` (button then sets `center`): a control
        // does not inherit its container's alignment (a search site's search textarea sat centred).
        style.textAlign = .left
        style.textAlignLogical = .start
        style.textAlignWebkitCenter = false
    }

    /// html.css `button { text-align: center }` over `applyControlTextResets`' `start`: the reset's logical keyword has
    /// to go too, since `physicalLineAlign` reads `textAlignLogical` before `textAlign` — it kept every `<button>` /
    /// `<input type=button|submit|reset>` label `start` aligned (computed `start`, WebKit `center`), which only shows
    /// once the box is wider than its label. `HYDRADOM_UA_BUTTON_CENTER_LEGACY=1` = the logical `start` stays.
    static func applyButtonTextCenter(to style: inout ResolvedStyle, tag: String) {
        style.textAlign = .center
        guard !uaButtonCenterLegacy else { return }
        if uaButtonCenterDebug, style.textAlignLogical != nil {
            print("[UAButtonCenter] \(tag): text-align \(style.textAlignLogical.map { "\($0)" } ?? "-") -> center")
        }
        style.textAlignLogical = nil
        style.textAlignWebkitCenter = false
    }
    static let uaButtonCenterLegacy = ProcessInfo.processInfo.environment["HYDRADOM_UA_BUTTON_CENTER_LEGACY"] == "1"
    static let uaButtonCenterDebug = ProcessInfo.processInfo.environment["HYDRADOM_UA_BUTTON_CENTER_DEBUG"] == "1"

    /// WebKit `Settings::standardFontFamily` on iOS. Everything that never names
    /// a `font-family` renders in this, not in San Francisco.
    static let uaStandardFontFamily = "Times New Roman"

    /// `defaultFixedFontSize` (13) / `defaultFontSize` (16): the factor WebKit
    /// applies to any element whose computed family is the generic `monospace`.
    static let uaFixedFontScale: CGFloat = 13.0 / 16.0
    /// `pre`'s UA `margin: 1em 0` before the element's own font-size is known.
    static let uaPreBlockMarginPlaceholder: CGFloat = 16

    /// WebKit's `font: -webkit-small-control` for `<button>/<input>/<select>/
    /// <textarea>`. Form controls do **not** inherit the page font: they get the
    /// system face at 13.333 px with `line-height: normal`. Getting this wrong is
    /// worth ~12 px per button row, because a control that inherits `line-height:
    /// 1.5` has a line box 3 px taller than the browser's at 12 px.
    static func applySmallControlFont(to style: inout ResolvedStyle) {
        style.fontFamily = "system-ui"
        // Measured against WKWebView on iOS 26: a `<button>` with the padding and
        // border zeroed is 66.0 px wide for "- Decrement" and 14 px tall, and a
        // Georgia one is 60.5 px — both are exactly 11 px, not 13.333.
        style.fontSize = 11
        style.fontSizeIsAbsolute = true
        style.fontWeight = .regular
        style.fontStyle = "normal"
        style.lineHeightIsNormal = true
    }

    /// HTML §4.8.7: an `<object>` whose `data` names something the UA can show (an image, or a document it renders in a
    /// nested frame) *represents* that resource and is a replaced box; otherwise it represents its fallback content,
    /// i.e. its children render as an ordinary inline. WebKit iOS shows any `data` resource — an image, a frame, or the
    /// 300x150 plugin box for anything else (`data=x.pdf`: 300x150, the fallback not rendered); with no `data` the
    /// fallback renders.
    static func objectIsReplaced(_ node: HNode) -> Bool {
        guard let data = node.attributeValue("data")?.trimmingCharacters(in: .whitespaces),
              !data.isEmpty else { return false }
        return true
    }

    /// `<embed src>` / `<object data>` naming an image: by `type`, else by the
    /// URL's extension / `data:image/` scheme.
    static func embeddedResourceIsImage(_ node: HNode) -> Bool {
        let type = (node.attributeValue("type") ?? "").lowercased()
        if type.hasPrefix("image/") { return true }
        if !type.isEmpty { return false }
        let raw = (node.tagName == "object" ? node.attributeValue("data") : node.attributeValue("src")) ?? ""
        let lower = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if lower.hasPrefix("data:image/") { return true }
        let path = lower.split(separator: "?").first.map(String.init) ?? lower
        let ext = (path as NSString).pathExtension
        return ["png", "jpg", "jpeg", "gif", "webp", "avif", "svg", "bmp", "ico", "heic", "tif", "tiff"].contains(ext)
    }

    /// SVG elements. They are not in the HTML UA stylesheet, so their computed
    /// `display` is the initial `inline`; we keep the block layout box (the shape
    /// renderer owns them) and only correct the reported value. `<svg>` itself is
    /// excluded — WebKit's `svg { display: inline }` matches our inline handling
    /// of the root SVG box already.
    /// `HYDRADOM_CUSTOM_ELEMENT_BLOCK_LEGACY=1`: hyphenated (custom) element names fall back to `display: block` (old).
    static let customElementBlockLegacy = ProcessInfo.processInfo.environment["HYDRADOM_CUSTOM_ELEMENT_BLOCK_LEGACY"] == "1"
    static let svgDisplayInlineTags: Set<String> = [
        "g", "path", "polyline", "polygon", "line", "rect", "circle", "ellipse",
        "defs", "use", "symbol", "marker", "pattern", "clippath", "clipPath",
        "mask", "lineargradient", "linearGradient", "radialgradient",
        "radialGradient", "stop", "filter", "desc", "tspan", "textpath",
        "textPath", "foreignobject", "foreignObject", "switch", "animate",
        "animatetransform", "animateTransform", "feblend", "fecolormatrix",
        "fegaussianblur", "feoffset", "femerge", "femergenode", "fecomposite"
    ]

    /// iOS WKWebView form-control colours, read off `getComputedStyle` on the
    /// simulator: the text-field border (`-apple-system-secondary-label`), the
    /// filled-control grey of `select`/`button`, the search field fill, and
    /// the `ThreeDFace` system colour of `fieldset`.
    static let uaTextFieldBorderColor = Color(.sRGB, red: 60.0 / 255, green: 60.0 / 255, blue: 67.0 / 255, opacity: 0.6)
    static let uaControlFillColor = Color(.sRGB, red: 233.0 / 255, green: 233.0 / 255, blue: 234.0 / 255, opacity: 1)
    static let uaSearchFieldFillColor = Color(.sRGB, red: 238.0 / 255, green: 238.0 / 255, blue: 239.0 / 255, opacity: 1)
    static let uaThreeDFaceColor = Color(.sRGB, red: 192.0 / 255, green: 192.0 / 255, blue: 192.0 / 255, opacity: 1)

    /// The per-`type` part of the `input` UA rules, as iOS WKWebView computes
    /// them (measured with a probe page; values WebKit derives from the
    /// control's appearance are included, since they are what an author
    /// overrides). Types not listed keep the generic 1 px / 1 px 2 px field box.
    static func applyInputTypeDefaults(_ type: String, to style: inout ResolvedStyle) {
        // The html.css (iOS) values, i.e. what an `appearance: none` control computes to; `applyControlTheme` layers
        // WebKit iOS's RenderTheme adjustments over them after the cascade. The `em` paddings are resolved in
        // `resolveUAEmLengths`.
        switch type {
        case "text", "", "email", "number", "password", "url", "tel":
            style.backgroundColor = .white
            style.border = CSSBorder(width: 1, color: uaTextFieldBorderColor, style: "solid")
            style.boxSizing = .contentBox
        case "search":
            style.backgroundColor = uaSearchFieldFillColor
            style.border = CSSBorder(width: 1, color: .white, style: "solid")
        case "checkbox", "radio":
            // `appearance: auto` draws the control; the box itself has no
            // border or padding, a near-transparent fill, 3px 2px margins and
            // a 16 px minimum (dropped by `appearance: none`).
            style.border = CSSBorder(width: 0, color: nil, style: "none")
            style.padding = CSSEdgeInsets()
            style.margin = CSSEdgeInsets(top: 3, right: 2, bottom: 3, left: 2)
            style.backgroundColor = Color(.sRGB, red: 1, green: 1, blue: 1, opacity: 0.01)
            style.minWidth = 16
            style.minHeight = 16
        case "button", "submit", "reset":
            // html.css (iOS): `border-box`, `padding: 0 6px`, a 1 px white
            // border, the filled-control grey (submit: the accent with white
            // text), accent-coloured text, `white-space: pre`, centred.
            applyButtonTextCenter(to: &style, tag: "input")
            style.whiteSpace = .pre
            style.padding = CSSEdgeInsets(top: 0, right: 6, bottom: 0, left: 6)
            style.border = CSSBorder(width: 1, color: .white, style: "solid")
            if type == "submit" {
                style.backgroundColor = formControlTextColor
                style.color = .white
            } else {
                style.backgroundColor = uaControlFillColor
                style.color = formControlTextColor
            }
        case "date", "time", "month", "week", "datetime-local":
            // WebKit iOS: `display: inline-flex` (laid out as the atomic
            // inline it is, reported as `inline-flex`), `content-box`,
            // `overflow: hidden`, `align-items: center`, grey fill, 1 px white
            // border, accent text; padding `0.2em 0.5em` (em pass).
            style.computedDisplay = "inline-flex"
            style.boxSizing = .contentBox
            style.overflow = .hidden
            style.alignItems = .center
            style.backgroundColor = uaControlFillColor
            style.border = CSSBorder(width: 1, color: .white, style: "solid")
            style.color = formControlTextColor
        case "image":
            style.border = CSSBorder(width: 0, color: nil, style: "none")
            style.padding = CSSEdgeInsets()
        case "hidden":
            // `input[type=hidden]` is never themed: no border or padding, content-box.
            style.border = CSSBorder(width: 0, color: nil, style: "none")
            style.padding = CSSEdgeInsets()
            style.boxSizing = .contentBox
        case "file":
            style.border = CSSBorder(width: 0, color: nil, style: "none")
            style.padding = CSSEdgeInsets()
            style.boxSizing = .contentBox
            style.alignItems = .baseline
        case "range":
            style.border = CSSBorder(width: 0, color: nil, style: "none")
            style.padding = CSSEdgeInsets()
            style.margin = CSSEdgeInsets(top: 2, right: 2, bottom: 2, left: 2)
            style.boxSizing = .contentBox
            style.backgroundColor = .white
            style.color = Color(.sRGB, red: 144.0 / 255, green: 144.0 / 255, blue: 144.0 / 255, opacity: 1)
        case "color":
            style.border = CSSBorder(width: 0, color: nil, style: "none")
            style.padding = CSSEdgeInsets(top: 3, right: 3, bottom: 3, left: 3)
            style.backgroundColor = .white
        default:
            break
        }
    }

    /// The CSS named colour `yellow`, rgb(255, 255, 0).
    static let uaYellow = Color(.sRGB, red: 1, green: 1, blue: 0, opacity: 1)

    /// `gray` from the HTML UA sheet's `hr` rule — the CSS named colour, which
    /// is exactly rgb(128, 128, 128).
    static let uaHorizontalRuleColor = Color(.sRGB, red: 128.0 / 255, green: 128.0 / 255, blue: 128.0 / 255, opacity: 1)

    /// HTML §15.3.3 / §15.3.6 / §15.3.7 / §15.3.8: the UA block margins that
    /// are given in **`em`**, as WebKit's `html.css` has them — `margin-block`
    /// in units of the element's *own* computed font-size (`h1` is
    /// `margin-block: 0.67em` of its 2em font, `pre` 1em of the 13 px fixed
    /// font, a `ul` in a 10 px block 10 px). The UA pass runs before the
    /// font-size is known, so `computeResolvedStyle` calls `resolveUAEmLengths`
    /// once it is (and before any author declaration, which still wins).
    static let uaBlockMarginEm: [String: CGFloat] = [
        "p": 1, "blockquote": 1, "figure": 1, "dl": 1,
        "ul": 1, "ol": 1, "menu": 1, "dir": 1,
        "pre": 1, "xmp": 1, "listing": 1, "plaintext": 1,
        "h1": 0.67, "h2": 0.83, "h3": 1, "h4": 1.33, "h5": 1.67, "h6": 2.33,
        "hr": 0.5,
    ]

    /// List tags for the nested-list rules of HTML §15.3.8.
    static let uaListTags: Set<String> = ["ul", "ol", "menu", "dir"]

    /// How many `ul`/`ol`/`menu`/`dir` ancestors `node` has (the descendant
    /// combinator of `ul ul, ol ul, …`).
    /// `text-indent: 0` as a UA declaration (`ruby, rt { text-indent: 0 }`).
    static func applyUATextIndentZero(to style: inout ResolvedStyle) {
        style.textIndent = 0
        style.textIndentPercent = nil
        style.textIndentHanging = false
        style.textIndentEachLine = false
        style.textIndentSpecified = true
    }

    static func uaListNestingDepth(_ node: HNode) -> Int {
        var depth = 0
        var ancestor = node.parent
        while let current = ancestor {
            if let tag = current.tagName, uaListTags.contains(tag) { depth += 1 }
            ancestor = current.parent
        }
        return depth
    }

    /// True for the summary of a `details` element: its first `summary` child
    /// (`details > summary:first-of-type`).
    static func isDetailsSummary(_ node: HNode) -> Bool {
        guard node.tagName == "summary", let parent = node.parent, parent.tagName == "details" else { return false }
        return parent.children.first { $0.tagName == "summary" } == node
    }

    /// HTML §15.5.4: a closed `details` renders only its summary. The spec (and WebKit) hide the rest through the
    /// details' content slot, which author CSS cannot reach, so this runs **after** the cascade. WebKit's slot has
    /// `content-visibility: hidden`: the child keeps its box but adds no height and is not painted — the
    /// `isSkippedContent` flag (layout: `CSSLayoutEngine.layoutNode`). (Text directly inside a closed `details` is not
    /// hidden yet — it has no style of its own; that needs the layout walk.)
    static func applyDetailsContentSlot(for node: HNode, style: inout ResolvedStyle) {
        guard let parent = node.parent, parent.tagName == "details",
              parent.attributeValue("open") == nil, style.display != .none,
              !isDetailsSummary(node) else { return }
        style.isSkippedContent = true
    }

    /// The `summary` disclosure marker (`list-style: inside disclosure-closed`
    /// / `disclosure-open`): the counter style's symbol and its space, "▸ " /
    /// "▾ ", which WebKit lays out as an inline marker box before the text
    /// (12 px at 10 px Courier). Nil when the summary is not a list item any
    /// more (an author `display`) or its `list-style-type` is not a disclosure
    /// type (`list-style: none`).
    ///
    /// Until `::marker` boxes are generated for inside list markers this is emitted as a UA `::before` box by
    /// `computeResolvedStyle`; move it to the marker when that lands.
    static func uaDisclosureMarker(for node: HNode, style: ResolvedStyle) -> String? {
        guard isDetailsSummary(node),
              style.display == .listItem || style.computedDisplayCSS == "list-item" else { return nil }
        switch style.listStyleType {
        case "disclosure-closed": return "\u{25B8} "
        case "disclosure-open": return "\u{25BE} "
        default: return nil
        }
    }

    /// HTML §15.3.8: the `type` attribute of `ol`/`li` as a `list-style-type`.
    static func olTypeHint(_ value: String) -> String? {
        switch value.trimmingCharacters(in: .whitespaces) {
        case "1": return "decimal"
        case "a": return "lower-alpha"
        case "A": return "upper-alpha"
        case "i": return "lower-roman"
        case "I": return "upper-roman"
        default: return nil
        }
    }

    /// Resolve the UA sheet's `em` lengths against the element's own computed
    /// font-size (see `uaBlockMarginEm`). Also applies HTML §15.3.8
    /// `:is(ul, ol, menu, dir) :is(ul, ol, menu, dir) { margin-block: 0 }`.
    static func resolveUAEmLengths(for node: HNode, ownFontSize: CGFloat, style: inout ResolvedStyle) {
        guard let tag = node.tagName else { return }
        if tag == "fieldset" {
            // `padding-block: 0.35em 0.625em; padding-inline: 0.75em`.
            style.padding = CSSEdgeInsets(top: 0.35 * ownFontSize, right: 0.75 * ownFontSize,
                                          bottom: 0.625 * ownFontSize, left: 0.75 * ownFontSize)
        }
        applyControlEmLengths(for: node, tag: tag, fs: ownFontSize, style: &style)
        if tag == "form", isInQuirksModeDocument(node) {
            // HTML §15.3.3, quirks mode only: `form { margin-block-end: 1em }` (a table-layout site's search form).
            style.margin.bottom = ownFontSize
        }
        if tag == "dialog" {
            // `dialog { padding: 1em }`.
            style.padding = CSSEdgeInsets(top: ownFontSize, right: ownFontSize,
                                          bottom: ownFontSize, left: ownFontSize)
        }
        if let em = uaBlockMarginEm[tag] {
            let nestedList = uaListTags.contains(tag) && uaListNestingDepth(node) > 0
            let margin = nestedList ? 0 : em * ownFontSize
            style.margin.top = margin
            style.margin.bottom = margin
            if quirksDefaultMarginTags.contains(tag), isInQuirksModeDocument(node) {
                applyMarginCollapsingQuirks(for: node, tag: tag, style: &style)
            }
        }
    }

    /// HTML §15.3.9 "the elements with default margins".
    static let quirksDefaultMarginTags: Set<String> = [
        "blockquote", "dir", "dl", "h1", "h2", "h3", "h4", "h5", "h6",
        "listing", "menu", "ol", "p", "plaintext", "pre", "ul", "xmp",
    ]

    /// HTML §15.3.9 margin collapsing quirks (quirks mode only; UA-level, so an
    /// author margin still wins). For an element with default margins that is a
    /// child of `body`, `td` or `th`:
    /// - no substantial previous sibling → `margin-block-start: 0` (and
    ///   `margin-block-end: 0` too when it is blank);
    /// - (`td`/`th` only) no substantial following sibling and blank →
    ///   `margin-block-start: 0`;
    /// - a `p` child of `td`/`th` with no substantial following sibling →
    ///   `margin-block-end: 0`. A node is substantial if it is an element or a text node that is not inter-element
    ///   whitespace; blank = an element with no substantial child. The sides are recorded in `uaQuirkyMargins` and
    ///   zeroed by layout only.
    static func applyMarginCollapsingQuirks(for node: HNode, tag: String, style: inout ResolvedStyle) {
        guard let parent = node.parent, let parentTag = parent.tagName,
              parentTag == "body" || parentTag == "td" || parentTag == "th",
              let index = parent.children.firstIndex(where: { $0 == node }) else { return }
        func isSubstantial(_ n: HNode) -> Bool {
            switch n.nodeType {
            case .element: return true
            case .text:
                return (n.textContent ?? "").unicodeScalars.contains {
                    !($0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\u{0C}")
                }
            default: return false
            }
        }
        let siblings = parent.children
        let hasPrevious = siblings[..<index].contains(where: isSubstantial)
        let hasFollowing = siblings[(index + 1)...].contains(where: isSubstantial)
        let blank = !node.children.contains(where: isSubstantial)
        let cellParent = parentTag != "body"
        var sides: UInt8 = 0
        if !hasPrevious {
            sides |= 1
            if blank { sides |= 2 }
        }
        if cellParent, !hasFollowing, blank { sides |= 1 }
        if cellParent, tag == "p", !hasFollowing { sides |= 2 }
        // Dropped at layout (`CSSLayoutEngine.computeLayout`): WebKit keeps the
        // UA value as the computed margin (k01p `margin-top: 13px`).
        style.uaQuirkyMargins = sides
    }

    func applyUserAgentDefaults(tag: String, to style: inout ResolvedStyle, node: HNode? = nil) {
        let uaBorderColor = Color(.sRGB, red: 0.7, green: 0.7, blue: 0.7, opacity: 1)
        // WebKit html.css `ruby > :not(rb, rbc, ruby) { white-space: nowrap }` ("avoid wrapping children of implicit
        // ruby bases").
        if node?.parent?.tagName == "ruby", tag != "rb", tag != "rbc", tag != "ruby" {
            style.whiteSpace = .nowrap
        }

        switch tag {

        // --- Document root ---
        case "html":
            style.display = .block
            // WebKit's `standardFontFamily` on iOS is Times, at `defaultFontSize`
            // 16 px — NOT the system sans. An unstyled page measures ~10 % narrower
            // than San Francisco at the same size, which is exactly the gap we
            // used to show on every site that never sets `font-family`.
            style.fontFamily = Self.uaStandardFontFamily
            style.fontSize = Self.defaultFontSize
            style.fontSizeKeyword = 4   // the initial `medium` keyword
        case "body":
            style.display = .block
            style.margin = CSSEdgeInsets(top: 8, right: 8, bottom: 8, left: 8)

        // --- Headings ---
        // html.css sizes these in `em` of the *parent*, so a heading inside a
        // 20 px block is bigger. `fontSizeScale` defers that to inheritance.
        case "h1":
            style.fontSizeScale = 2.0; style.fontWeight = .bold; style.display = .block
            style.margin = CSSEdgeInsets(top: 21.44, right: 0, bottom: 21.44, left: 0)
        case "h2":
            style.fontSizeScale = 1.5; style.fontWeight = .bold; style.display = .block
            style.margin = CSSEdgeInsets(top: 19.92, right: 0, bottom: 19.92, left: 0)
        case "h3":
            style.fontSizeScale = 1.17; style.fontWeight = .bold; style.display = .block
            style.margin = CSSEdgeInsets(top: 18.72, right: 0, bottom: 18.72, left: 0)
        case "h4":
            style.fontSizeScale = 1.0; style.fontWeight = .bold; style.display = .block
            style.margin = CSSEdgeInsets(top: 21.28, right: 0, bottom: 21.28, left: 0)
        case "h5":
            style.fontSizeScale = 0.83; style.fontWeight = .bold; style.display = .block
            style.margin = CSSEdgeInsets(top: 22.17, right: 0, bottom: 22.17, left: 0)
        case "h6":
            style.fontSizeScale = 0.67; style.fontWeight = .bold; style.display = .block
            style.margin = CSSEdgeInsets(top: 24.97, right: 0, bottom: 24.97, left: 0)

        // --- Block text ---
        case "p":
            style.display = .block
            style.margin = CSSEdgeInsets(top: 16, right: 0, bottom: 16, left: 0)
        case "blockquote":
            style.display = .block
            style.margin = CSSEdgeInsets(top: 16, right: 40, bottom: 16, left: 40)
        case "pre", "xmp", "plaintext", "listing":
            style.fontFamily = "monospace"
            style.monospaceSizeQuirk = true
            style.display = .block
            style.whiteSpace = .pre
            // `margin: 1em 0`; the em is resolved in `computeResolvedStyle`
            // once this element's own font-size is known.
            style.margin = CSSEdgeInsets(top: Self.uaPreBlockMarginPlaceholder, right: 0,
                                         bottom: Self.uaPreBlockMarginPlaceholder, left: 0)
        case "center":
            // html.css `center { display: block; text-align: -webkit-center }`.
            style.display = .block
            style.textAlign = .center
            style.textAlignWebkitCenter = true

        // --- Generic block elements ---
        case "div", "header", "footer", "nav", "section", "article", "main", "aside",
             "figcaption", "details", "hgroup":
            style.display = .block
        // HTML §15.3.3 (WebKit html.css):
        //   dialog { position: absolute; inset-inline-start: 0; inset-inline-end: 0;
        //            width: fit-content; height: fit-content; margin: auto;
        //            border: solid; padding: 1em; background-color: Canvas;
        //            color: CanvasText }
        //   dialog:not([open]) { display: none }
        // `border: solid` is the `medium` width (3 px) in `currentColor`; the
        // 1em padding is resolved in `resolveUAEmLengths`. (A modal dialog's
        // `position: fixed` + `::backdrop` comes from `showModal()`, which the
        // top layer would own; not modelled.)
        case "dialog":
            style.display = node?.attributeValue("open") == nil ? .none : .block
            style.position = .absolute
            style.left = 0
            style.right = 0
            style.widthSizing = .fitContent
            style.heightSizing = .fitContent
            style.marginAutoX = true
            style.marginAutoY = true
            style.border = CSSBorder(width: 3, color: nil, style: "solid")
            style.padding = CSSEdgeInsets(top: 16, right: 16, bottom: 16, left: 16)
            style.backgroundColor = .white
            style.color = .black
        // html.css: `address { display: block; font-style: italic }`.
        case "address":
            style.display = .block
            style.fontStyle = "italic" 
        // HTML §15.5.4 (WebKit html.css): `summary { display: block }`, and
        //   details > summary:first-of-type { display: list-item;
        //       counter-increment: list-item 0; list-style: inside disclosure-closed }
        //   details[open] > summary:first-of-type { list-style-type: disclosure-open }
        // The list-item is laid out as a block; its marker is generated by
        // `uaDisclosureMarker`.
        case "summary":
            style.display = .block
            if let node, Self.isDetailsSummary(node), let details = node.parent {
                style.computedDisplay = "list-item"
                style.listStyleType = details.attributeValue("open") == nil ? "disclosure-closed" : "disclosure-open"
                // `list-style: inside …` — the marker is an inline box before the text (`CSSListMarkerPass`).
                style.listStylePosition = .inside
            }

        // `<canvas>` and `<video>` have **no** UA `display` rule (HTML rendering §15.4 only gives `<video>`
        // `object-fit: contain`), so their computed value is the initial `inline`: they are inline-level *replaced*
        // boxes, laid out as atomic inlines exactly like `img`.
        case "canvas", "video":
            style.display = .inlineBlock
            style.computedDisplay = "inline"
            // HTML rendering §15.4.2: `video { object-fit: contain; }` (letterbox).
            if tag == "video" { style.objectFit = .contain }

        // HTML rendering §15.3.1 / WebKit html.css: `audio:not([controls]) { display: none }`.
        // WebKit iOS: `audio { width: 200px; height: 25px }`, and with `controls` a
        // 250x31 control bar with `min-width: 44px; min-height: 31px` (what
        // `getComputedStyle` reports, au1a / au2a); computed display stays the
        // initial `inline` — an atomic inline like `<video>`.
        case "audio":
            if node?.attributeValue("controls") == nil {
                style.display = .none
                style.width = 200
                style.height = 25
            } else {
                style.display = .inlineBlock
                style.computedDisplay = "inline"
                style.width = 250
                style.height = 31
                style.minWidth = 44
                style.minHeight = 31
            }

        // HTML §15.4.1: `iframe`, `embed` and an `object` that shows its
        // resource are inline replaced boxes; WebKit html.css `iframe { border:
        // 2px inset }` (e01 304x154). An `object` with nothing to show renders
        // its fallback content: an ordinary inline box (e04). `<source>` and
        // `<track>` have no display rule (computed `inline`, v05s/v05t) but never
        // generate a box: they are laid out as `none`.
        case "iframe":
            style.display = .inlineBlock
            style.computedDisplay = "inline"
            style.border = CSSBorder(width: 2, color: nil, style: "inset")
        case "embed":
            style.display = .inlineBlock
            style.computedDisplay = "inline"
        case "object":
            if let node, Self.objectIsReplaced(node) {
                style.display = .inlineBlock
                style.computedDisplay = "inline"
            } else {
                style.display = .inline
            }
        case "source", "track":
            style.display = .none
            style.computedDisplay = "inline"
        // WebKit html.css: `marquee { display: inline-block; overflow: -webkit-marquee }`
        // (computed `overflow: hidden`, `white-space: nowrap`, m03). Its auto
        // width fills the line like a block (WebKit `sizesLogicalWidthToFitContent`).
        case "marquee":
            style.display = .inlineBlock
            style.overflow = .hidden
            style.whiteSpace = .nowrap

        // --- Metadata content: `display: none` (HTML rendering spec §15.3.1). Without this a `<style>` element in the
        // body is an ordinary block whose *CSS source text* is a text node in the flow — invisible, because the
        // renderer skips the tag, but very much present for measurement. Every a reference site infobox carries
        // TemplateStyles `<style>` blocks inside its cells, and the 488 px min-content width of one such stylesheet is
        // what forced the infobox 200 px wider than its container. `noscript` is `display: none` too while scripting is
        // enabled, which it always is here.
        case "style", "script", "head", "meta", "link", "title", "base",
             "template", "noscript", "datalist", "param",
             "area", "basefont", "noembed", "noframes", "rp":
            style.display = .none
        case "figure":
            style.display = .block
            style.margin = CSSEdgeInsets(top: 16, right: 40, bottom: 16, left: 40)

        // --- Inline text --- `<picture>` has NO UA display rule in the HTML rendering spec, so it keeps the initial
        // `inline` — WebKit reports `display: inline` for a product site's `picture.headline`, where we reported
        // `block` because the engine's default display is `block` for any tag it does not list. A block `<picture>`
        // around a hero image changes the whole tile's flow.
        case "span", "picture":
            style.display = .inline
        case "strong", "b":
            style.fontWeight = .bold; style.display = .inline
        case "em", "i":
            style.fontStyle = "italic"; style.display = .inline
        case "cite", "dfn":
            style.fontStyle = "italic"; style.display = .inline
        case "u", "ins":
            style.textDecoration.underline = true; style.display = .inline
        case "abbr", "acronym":
            // WebKit html.css: `abbr[title], acronym[title] { text-decoration: dotted underline }` — only with a title.
            if node?.attributeValue("title") != nil {
                style.textDecoration.underline = true
                style.textDecoration.style = .dotted
            }
            style.display = .inline
        case "s", "strike", "del":
            style.textDecoration.lineThrough = true; style.display = .inline
        case "a":
            // HTML §15.3.4 `:any-link { color: -webkit-link; text-decoration: underline }` — an `<a>` without `href` is
            // not a link and keeps the inherited colour.
            if node == nil || node?.attributeValue("href") != nil {
                style.color = Color(.sRGB, red: 0, green: 0, blue: 0.933, opacity: 1)
                style.textDecoration.underline = true
            }
            style.display = .inline
        case "code", "kbd", "samp", "tt":
            // WebKit's "monospace quirk": the generic monospace family also drags
            // the font size down to `defaultFixedFontSize` (13) / `defaultFontSize`
            // (16). `<code>` in a 16 px paragraph is 13 px, not 16 px.
            style.fontFamily = "monospace"
            style.monospaceSizeQuirk = true
            style.display = .inline
        case "var":
            style.fontStyle = "italic"; style.display = .inline
        case "small":
            style.fontSizeScale = 1.0 / 1.2; style.display = .inline   // font-size: smaller
        case "big":
            style.fontSizeScale = 1.2; style.display = .inline         // font-size: larger
        case "sub", "sup":
            style.fontSizeScale = 1.0 / 1.2; style.display = .inline   // font-size: smaller
            // HTML §15.3.4 `sub { vertical-align: sub }`, `sup { vertical-align: super }`.
            style.verticalAlign = tag == "sub" ? .sub : .super
        case "mark":
            // html.css `mark { background-color: yellow; color: black }` — the
            // CSS named colour rgb(255, 255, 0), not SwiftUI's `.yellow`
            // (rgb(255, 204, 0)).
            style.backgroundColor = Self.uaYellow
            style.color = .black
            style.display = .inline
        case "q", "font", "time", "data", "bdi", "bdo", "output", "label":
            style.display = .inline
        // HTML §15.3.4 / WebKit html.css: `ruby { display: ruby }`, `ruby, rt { text-indent: 0 }`, `ruby > rt {
        // display: ruby-text; font-size: -webkit-ruby-text (50%); text-align: start; line-height: normal }`, `ruby >
        // :not(rb, rbc, ruby) { white-space: nowrap }` (below the switch). An `rt` that is not a child of `ruby` is an
        // ordinary inline (WebKit: `rtc > rt` computes `inline`, 10px, inherited line-height). Layout:
        // `Layout/CSSRubyLayout.swift` — the ruby is an inline box, each `ruby-text` child the annotation of the base
        // content before it, laid out as an atomic box over the base.
        case "ruby":
            style.display = .inline
            style.computedDisplay = "ruby"
            Self.applyUATextIndentZero(to: &style)
        case "rt":
            style.display = .inline
            Self.applyUATextIndentZero(to: &style)
            if node?.parent?.tagName == "ruby" {
                style.display = .inlineBlock
                style.computedDisplay = "ruby-text"
                style.fontSizeScale = 0.5
                style.lineHeightIsNormal = true
                style.textAlign = .left
                style.textAlignLogical = .start
            }
        // WebKit: `rb`/`rtc` have no box type of their own outside `display: ruby` layout and compute to `inline`;
        // `slot` is `display: contents`. `wbr` is an inline break opportunity: the inline formatter turns it into a
        // U+200B.
        case "rb", "rtc", "wbr":
            style.display = .inline
        case "slot":
            style.display = .contents
        case "nobr":
            // HTML §15.3.4 `nobr { white-space: nowrap }`; no `display` rule, so
            // the initial `inline`.
            style.display = .inline
            style.whiteSpace = .nowrap

        // --- Lists ---
        case "ul", "menu", "dir":
            style.display = .block
            style.padding = CSSEdgeInsets(top: 0, right: 0, bottom: 0, left: 40)
            // `margin-block: 1em` — see `uaBlockMarginEm`.
            style.margin = CSSEdgeInsets(top: 16, right: 0, bottom: 16, left: 0)
            // `ul ul, ol ul, … { list-style-type: circle }`, and `square` two or
            // more list levels down (html.css; `ol` keeps `decimal`).
            switch node.map(Self.uaListNestingDepth) ?? 0 {
            case 0: style.listStyleType = "disc"
            case 1: style.listStyleType = "circle"
            default: style.listStyleType = "square"
            }
            // `ul[type]` presentational hint (ASCII case-insensitive).
            if tag == "ul", let t = node?.attributeValue("type")?.lowercased(),
               ["disc", "circle", "square", "none"].contains(t) { style.listStyleType = t }
        case "ol":
            style.display = .block
            style.padding = CSSEdgeInsets(top: 0, right: 0, bottom: 0, left: 40)
            style.margin = CSSEdgeInsets(top: 16, right: 0, bottom: 16, left: 0)
            style.listStyleType = "decimal"
            // HTML §15.3.8 presentational hint `ol[type]`: case-sensitive `1 A i I`.
            if let t = node?.attributeValue("type"), let type = Self.olTypeHint(t) { style.listStyleType = type }
        case "li":
            style.display = .listItem
            // `li[type]`: the `ol` letters (case-sensitive), or `ul`'s names.
            if let t = node?.attributeValue("type") {
                if let type = Self.olTypeHint(t) {
                    style.listStyleType = type
                } else if ["disc", "circle", "square", "none"].contains(t.lowercased()) {
                    style.listStyleType = t.lowercased()
                }
            }
        case "dl":
            style.display = .block
            style.margin = CSSEdgeInsets(top: 16, right: 0, bottom: 16, left: 0)
        case "dt":
            // html.css gives `dt` nothing but `display: block` — the bold here
            // belonged to `th` and made every definition term too wide.
            style.display = .block
        case "dd":
            style.display = .block
            style.margin = CSSEdgeInsets(top: 0, right: 0, bottom: 0, left: 40)

        // --- Table ---
        case "table":
            // The table *layout* is driven by tag name, so the box stays `.block` internally — but `getComputedStyle`
            // must say `table`, and WebKit's walker does. This one UA omission was 184 of a table-layout site's
            // `[ElementDiffState]` entries and 92 of CSSLayoutTest's.
            style.display = .block
            style.computedDisplay = "table"
            // HTML §15.3.9: `table { box-sizing: border-box; border-spacing: 2px; border-collapse: separate;
            // text-indent: initial }`.
            style.borderSpacingX = 2
            style.borderSpacingY = 2
            style.borderCollapse = false
            style.borderSpacingSpecified = true   // inherited
            style.borderCollapseSpecified = true   // properties set by this rule
            style.boxSizing = .borderBox
            style.textIndent = 0
            style.textIndentPercent = nil
            style.textIndentHanging = false
            style.textIndentEachLine = false
            style.textIndentSpecified = true
            // WebKit quirks.css / HTML §15.3.9 (quirks mode only): `table { white-space: normal; line-height: normal;
            // font-weight: normal; font-size: medium; font-variant: normal; font-style: normal; color:
            // -internal-quirk-inherit; text-align: start }` — a table does not inherit its surroundings' text styling,
            // and an enclosing `<center>` does not reach the cells (a table-layout site). `medium` is a keyword size,
            // so it follows the family (13 px under the fixed- font quirk). The colour rule is plain inheritance here.
            if let node, Self.isInQuirksModeDocument(node) {
                for (property, value) in Self.quirksTableResets {
                    valueParser.apply(declaration: CSSDeclaration(property: property, value: value, isImportant: false),
                                      to: &style)
                }
                style.textAlign = .left
                style.textAlignLogical = .start
                style.textAlignWebkitCenter = false
            }
        case "caption":
            style.display = .block
            style.computedDisplay = "table-caption"
            // html.css `caption { text-align: -webkit-center }`.
            style.textAlign = .center
            style.textAlignWebkitCenter = true
        case "thead":
            style.display = .block
            style.computedDisplay = "table-header-group"
            style.verticalAlign = .middle
        case "tbody":
            style.display = .block
            style.computedDisplay = "table-row-group"
            style.verticalAlign = .middle
        case "tfoot":
            style.display = .block
            style.computedDisplay = "table-footer-group"
            style.verticalAlign = .middle
        case "tr":
            // `vertical-align` (`table > tr { middle }`, `tr { inherit }`) needs
            // the parent's style: `applyPresentationalAttributes` (09-19).
            style.display = .block
            style.computedDisplay = "table-row"
        case "col":
            style.display = .block
            style.computedDisplay = "table-column"
        case "colgroup":
            style.display = .block
            style.computedDisplay = "table-column-group"
        case "th":
            style.display = .block
            style.computedDisplay = "table-cell"
            style.fontWeight = .bold
            // `text-align: -internal-center` and `vertical-align: inherit` read
            // the parent's style: `applyPresentationalAttributes` (09-18/09-19).
            style.padding = CSSEdgeInsets(top: 1, right: 1, bottom: 1, left: 1)
        case "td":
            style.display = .block
            style.computedDisplay = "table-cell"
            // No `text-align` (09-18): a cell inherits it (x01). The old forced
            // `left` stood in for quirks.css `table { text-align: start }`,
            // which the `table` rule above now applies in quirks mode only.
            // `vertical-align: inherit`: `applyPresentationalAttributes` (09-19).
            style.padding = CSSEdgeInsets(top: 1, right: 1, bottom: 1, left: 1)

        // --- Media / replaced ---
        case "img":
            // Laid out as an atomic inline (`inline-block`); computed value is the
            // initial `inline`, exactly as WebKit reports it.
            style.display = .inlineBlock
            style.computedDisplay = "inline"
        case "progress", "meter":
            // html.css: `display: inline-block; box-sizing: border-box; height: 1em; width: 10em (meter 5em);
            // vertical-align: -0.2em` (the em lengths in `resolveUAEmLengths`).
            style.display = .inlineBlock
            style.boxSizing = .borderBox
        // HTML §15.4.1 / SVG 2 §8.1: an inline `<svg>` has no `display` rule, so it is the initial `inline` — a
        // replaced, i.e. atomic, inline box (laid out as `inline-block`, like `img`) — and the UA sheet's
        // `svg:not(:root) { overflow: hidden }` applies (an `<svg>` in an HTML document is never the root).
        case "svg":
            style.display = .inlineBlock
            style.computedDisplay = "inline"
            style.overflow = .hidden

        // --- Form elements ---
        case "form":
            style.display = .block
        // html.css: `fieldset { display: block; margin-inline: 2px;
        // padding-block: 0.35em 0.625em; padding-inline: 0.75em;
        // border: 2px groove ThreeDFace; min-inline-size: min-content }` — the
        // em paddings are resolved in `resolveUAEmLengths`; ThreeDFace is
        // rgb(192, 192, 192) on iOS.
        case "fieldset":
            style.display = .block
            style.margin = CSSEdgeInsets(top: 0, right: 2, bottom: 0, left: 2)
            style.padding = CSSEdgeInsets(top: 5.6, right: 12, bottom: 10, left: 12)
            style.border = CSSBorder(width: 2, color: Self.uaThreeDFaceColor, style: "groove")
            style.minWidthSizing = .minContent
        case "legend":
            style.display = .block
            style.padding = CSSEdgeInsets(top: 0, right: 2, bottom: 0, left: 2)
        // SVG's animation and metadata elements are never rendered, but WebKit has no `display: none` rule for them:
        // `getComputedStyle(animate).display` is the initial `inline`. They have no box because the layout's SVG
        // content pass (`CSSLayoutEngine.placeSVGContent`) gives non-rendered SVG elements none (it used to be
        // `display: none` here, which kept a product site's four `<animate>` children from being laid out as 18x0
        // boxes).
        case "animate", "animatetransform", "animatemotion", "set", "mpath",
             "discard", "desc", "metadata":
            style.display = .block
            style.computedDisplay = "inline"
        case "input":
            Self.applySmallControlFont(to: &style)
            Self.applyControlTextResets(to: &style)
            style.display = .inlineBlock
            style.padding = CSSEdgeInsets(top: 1, right: 2, bottom: 1, left: 2)
            style.border = CSSBorder(width: 1, color: uaBorderColor, style: "solid")
            // WebKit's html.css: `input:not([type=image i]), textarea, select`
            // are `box-sizing: border-box`. Without it an author's
            // `input { width: 100px }` measured 104 here (100 + 2·2 padding +
            // 2·1 border) against WebKit's exact 100 — the single biggest source
            // of the sub-pixel form-control width misses, and a visible one on
            // any `width: 100%` form field.
            let inputType = node.map(Self.uaInputType) ?? "text"
            if inputType != "image" {
                style.boxSizing = .borderBox
            }
            Self.applyInputTypeDefaults(inputType, to: &style)
            // HTML §15.3.10 / WebKit quirks.css, quirks mode only: `input:not([type=image i]), textarea { box-sizing:
            // border-box }`.
            if inputType != "image", let node, Self.isInQuirksModeDocument(node) {
                style.boxSizing = .borderBox
            }
            // WebKit iOS: a disabled text field is drawn at 40 % opacity (fp02c computed `opacity: 0.4`).
            if node?.attributeValue("disabled") != nil, Self.uaTextFieldInputTypes.contains(inputType) {
                style.opacity = 0.4
                // `color: -apple-system-…` disabled text, color(srgb 0.34 0.34 0.34).
                style.color = Color(.sRGB, red: 0.34, green: 0.34, blue: 0.34, opacity: 1)
            }
        case "select":
            Self.applySmallControlFont(to: &style)
            Self.applyControlTextResets(to: &style)
            style.display = .inlineBlock
            style.boxSizing = .borderBox
            // iOS WKWebView (measured): the menulist is filled rgb(233, 233, 234) and its label is `white-space: pre`;
            // 1 px white border, `align-items: center`, `padding: 0 0.4em` (em pass; `applyControlTheme` adds the
            // menulist theme)..
            style.backgroundColor = Self.uaControlFillColor
            style.whiteSpace = .pre
            style.border = CSSBorder(width: 1, color: .white, style: "solid")
            style.alignItems = .center
            style.color = Self.formControlTextColor
        case "optgroup", "option":
            // An `<option>` is the control's data, not a box: WebKit never lays
            // one out inside the closed menulist, and while they were ordinary
            // inline-blocks a `<select>` was sized by stacking its options
            // (case 310: 63 px against WebKit's 38).
            Self.applySmallControlFont(to: &style)
            style.display = .none
        case "textarea":
            Self.applySmallControlFont(to: &style)
            Self.applyControlTextResets(to: &style)
            style.display = .inlineBlock
            // `content-box`, `padding: 2px 0.5em` (em pass).
            style.boxSizing = .contentBox
            if let node, Self.isInQuirksModeDocument(node) { style.boxSizing = .borderBox }
            style.whiteSpace = .preWrap
            style.padding = CSSEdgeInsets(top: 2, right: 2, bottom: 2, left: 2)
            // iOS WKWebView (measured): white field, `rgba(60, 60, 67, 0.6)`
            // (the system secondary label colour) border, and html.css
            // `textarea { overflow: auto }`.
            style.border = CSSBorder(width: 1, color: Self.uaTextFieldBorderColor, style: "solid")
            style.backgroundColor = .white
            style.overflow = .auto
        case "button":
            Self.applySmallControlFont(to: &style)
            Self.applyControlTextResets(to: &style)
            style.display = .inlineBlock
            // Html.css `button { box-sizing: border-box; padding: 0 6px; border: 1px solid white; background:
            // rgb(233,233,234); color: accent; text-align: center }` — what an author-styled or `appearance: none`
            // button computes to. The unstyled look (`padding: 0 1em`, `min-height: 20/11 em`, black text) is
            // `applyControlTheme`'s.
            style.boxSizing = .borderBox
            style.padding = CSSEdgeInsets(top: 0, right: 6, bottom: 0, left: 6)
            style.border = CSSBorder(width: 1, color: .white, style: "solid")
            style.backgroundColor = Self.uaControlFillColor
            // html.css `button { text-align: center }`.
            Self.applyButtonTextCenter(to: &style, tag: "button")
            style.color = Self.formControlTextColor
            if node?.attributeValue("disabled") != nil { style.color = Self.disabledButtonTextColor }

        // --- Misc block ---
        case "br":
            // HTML §15.3.8 / CSS 2.2 §9.4.2: `<br>` is an inline forced line break, not a block — it has no UA
            // `display` rule. As a block it split the run, so `<br><br>` lost the empty line (and its strut) between
            // the two breaks.
            style.display = .inline
        case "hr":
            // HTML UA sheet: `hr { display: block; margin: 0.5em auto;
            // border-style: inset; border-width: 1px; color: gray }` — the
            // border colour is `currentColor`, i.e. that literal gray
            // (rgb(128,128,128)), not the platform's dynamic system gray.
            style.display = .block
            style.margin = CSSEdgeInsets(top: 8, right: 0, bottom: 8, left: 0)
            // `margin: 0.5em auto`: the inline margins are `auto` (they centre an `<hr width=100>`).
            style.marginAutoX = true
            style.color = Self.uaHorizontalRuleColor
            style.border = CSSBorder(width: 1, color: Self.uaHorizontalRuleColor, style: "inset")
            style.overflow = .hidden

        // --- Fallback ---
        default:
            // SVG has no HTML UA sheet entry, so every SVG element keeps the *initial* `display: inline` —
            // `getComputedStyle(polyline).display` is `inline` in WebKit, where our "unlisted tag ⇒ block" fallback
            // said `block` (a product site's two `nav` polylines).
            if Self.svgDisplayInlineTags.contains(tag) {
                style.display = .block
                style.computedDisplay = "inline"
            } else if HNode.inlineElements.contains(tag) {
                style.display = .inline
            } else if tag.contains("-"), !Self.customElementBlockLegacy {
                // A custom element (valid names contain a hyphen) has no UA rule: the initial `display: inline`
                // (WebKit; web components' hosts flowed as blocks and broke their lines: a documentation site's header,
                // a social site).
                style.display = .inline
            } else {
                style.display = .block
            }
        }
    }

    /// SVG 2 §8.6 / §6.6 (presentation attributes): the `width` / `height` attributes of
    /// the *outermost* `<svg>` (no SVG parent, or a `foreignObject` parent — WebKit
    /// `SVGSVGElement::isOutermostSVGSVGElement`) map to the CSS `width` / `height`
    /// properties, as author-level declarations of specificity 0 (below every author
    /// rule and inline style). The value is a CSS `<length-percentage> | auto` parsed
    /// in SVG attribute mode, so a unitless number is px; `em` then resolves against
    /// the svg's own computed font-size like any `width: 1em` (react-icons'
    /// `<svg width="1em" height="1em">`: 14x14 in a 14 px cell, not 150x150). Values
    /// the CSS parser rejects (negative, junk) are dropped by the cascade as usual.
    /// Returned in cascade order, to be put before the author declarations.
    static func svgRootPresentationDeclarations(_ node: HNode) -> [CSSDeclaration] {
        guard node.tagName == "svg" else { return [] }
        let svgNS = "http://www.w3.org/2000/svg"
        guard node.namespaceURI == nil || node.namespaceURI == svgNS else { return [] }
        if let parent = node.parent, parent.namespaceURI == svgNS, parent.nodeType == .element {
            let ptag = parent.tagName ?? ""
            guard ptag == "foreignObject" || ptag == "foreignobject" else { return [] }
        }
        var out: [CSSDeclaration] = []
        for name in ["width", "height"] {
            guard let raw = node.attributeValue(name) else { continue }
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, t.count <= 64,
                  !t.contains(where: { $0 == ";" || $0 == "{" || $0 == "}" || $0 == "!" || $0 == ":" })
            else { continue }
            if let v = Double(t) {
                guard v.isFinite, v >= 0 else { continue }
                out.append(CSSDeclaration(property: name, value: t + "px", isImportant: false))
            } else {
                out.append(CSSDeclaration(property: name, value: t, isImportant: false))
            }
        }
        return out
    }

    /// Maps HTML presentational attributes to CSS equivalents.
    /// Applied at the lowest cascade priority (below author CSS and inline styles).
    func applyPresentationalAttributes(node: HNode, to style: inout ResolvedStyle,
                                       parentStyle: ResolvedStyle? = nil) {
        guard let tag = node.tagName else { return }
        let attrs = node.attributes

        // HTML §15.3.4 `<font>`: `color` maps to `color`, `face` to
        // `font-family`, and `size` (the legacy font size, 1…7 or ±n relative
        // to 3) to the `x-small` … `xxx-large` keyword.
        if tag == "font" {
            if let raw = attrs["color"], let color = valueParser.parseColor(raw.trimmingCharacters(in: .whitespaces)) {
                style.color = color
            }
            if let face = attrs["face"]?.trimmingCharacters(in: .whitespaces), !face.isEmpty {
                style.fontFamily = face
            }
            if let raw = attrs["size"], let keyword = Self.legacyFontSize(raw) {
                let family = style.fontFamily ?? parentStyle?.fontFamily
                style.fontSize = Self.fontSizeForKeyword(keyword,
                                                         fixedDefault: Self.isGenericMonospaceOnly(family))
                style.fontSizeIsAbsolute = true
            }
        }

        // SVG 2 §10.x/§12.x: the `width`/`height` attributes of `rect`, `image` and `foreignObject` are presentation
        // attributes of the CSS `width`/`height` properties (`getComputedStyle(rect).width` is `6px` in WebKit, `rc3`).
        // The shape geometry itself is laid out from the attributes (`CSSLayoutEngine.placeSVGContent`).
        if node.namespaceURI == "http://www.w3.org/2000/svg",
           tag == "rect" || tag == "image" || tag == "foreignObject" || tag == "foreignobject" {
            func svgLength(_ raw: String?) -> CGFloat? {
                guard var t = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
                if t.hasSuffix("px") { t = String(t.dropLast(2)) }
                guard let n = Double(t), n >= 0 else { return nil }
                return CGFloat(n)
            }
            if let w = svgLength(attrs["width"]) { style.width = w; style.widthPercent = nil }
            if let h = svgLength(attrs["height"]) { style.height = h; style.heightPercent = nil }
        }

        // HTML §15.3.4 (UA sheet): `[dir=ltr|rtl]` sets `direction` and `unicode-bidi: isolate`; `bdo` is
        // `bidi-override`.
        if let dir = attrs["dir"]?.trimmingCharacters(in: .whitespaces).lowercased() {
            if dir == "rtl" { style.direction = .rtl } else if dir == "ltr" { style.direction = .ltr }
            if dir == "rtl" || dir == "ltr" || dir == "auto" { style.unicodeBidi = .isolate }
        }
        if tag == "bdo" { style.unicodeBidi = .bidiOverride }

        // `cellpadding` / `cellspacing` (HTML §15.3.8). `cellspacing` maps to the table's own `border-spacing`;
        // `cellpadding` maps to the `padding` of every cell in *that* table, so a cell reads it off its nearest
        // ancestor `<table>` (a nested table's own attribute wins, which inheritance could not express). Both default
        // to the UA values (`border-spacing: 2px`, `td { padding: 1px }`) when absent — a table-layout site says
        // `cellpadding="0" cellspacing="0"`, so every column was 6 px too wide and the story titles wrapped a line
        // early.
        if tag == "table" {
            if let raw = attrs["cellspacing"], let spacing = Self.htmlPixelAttribute(raw) {
                style.borderSpacingX = spacing
                style.borderSpacingY = spacing
                style.borderSpacingSpecified = true
            }
        } else if tag == "td" || tag == "th" {
            if let raw = Self.nearestTableAttribute(of: node, named: "cellpadding"),
               let padding = Self.htmlPixelAttribute(raw) {
                style.padding = CSSEdgeInsets(top: padding, right: padding, bottom: padding, left: padding)
            }
        }

        // HTML §15.3.9 UA rules that read the parent's computed style: `table > tr { vertical-align: middle }`, `tr,
        // td, th { vertical-align: inherit }` (09-19: a row's alignment reaches its cells; the row groups' UA `middle`
        // is how an unstyled cell ends up centred), and WebKit's `th { text-align: -internal-center }`: centred only
        // when the parent's `text-align` is the initial `start`, otherwise the parent's value.
        if tag == "td" || tag == "th" || tag == "tr" {
            if tag == "tr", node.parent?.tagName == "table" {
                style.verticalAlign = .middle
            } else if let parentStyle {
                style.verticalAlign = parentStyle.verticalAlign
                style.verticalAlignLength = parentStyle.verticalAlignLength
                style.verticalAlignPercent = parentStyle.verticalAlignPercent
            }
            if tag == "th" {
                if let p = parentStyle, p.textAlign != nil, p.textAlignLogical != .start {
                    style.textAlign = p.textAlign
                    style.textAlignLogical = p.textAlignLogical
                    style.textAlignWebkitCenter = p.textAlignWebkitCenter
                } else {
                    style.textAlign = .center
                    style.textAlignLogical = nil
                    style.textAlignWebkitCenter = false
                }
            }
        }

        // HTML §15.3.10 / WebKit html.css `thead, tbody, tfoot, tr { border-color: inherit }`. A UA-origin rule, so it
        // runs before every author declaration; `currentColor` inherits as the keyword (Color 4 §6.4) and is
        // re-resolved against the part's own `color`. (No `table { border-color: gray }`: WebKit iOS reports the
        // table's `currentColor`)
        if let parentStyle, tag == "thead" || tag == "tbody" || tag == "tfoot" || tag == "tr" {
            style.border.copy(.color, side: nil, from: parentStyle.border)
            if let own = style.color ?? parentStyle.color { style.border.resolveCurrentColor(own) }
        }

        // `valign` (HTML §11.2.6) on a cell, row or row group.
        if tag == "td" || tag == "th" || tag == "tr"
            || tag == "thead" || tag == "tbody" || tag == "tfoot" {
            switch (attrs["valign"] ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
            case "top": style.verticalAlign = .top
            case "middle", "center": style.verticalAlign = .middle
            case "bottom": style.verticalAlign = .bottom
            case "baseline": style.verticalAlign = .baseline
            default: break
            }
        }

        // HTML §15.3.10 table hints.
        if Self.tablePartTags.contains(tag) {
            applyTableHints(tag: tag, node: node, attrs: attrs, to: &style)
        }

        // HTML §15.4.3: `width`/`height` "map to the dimension properties" on img, video, embed, object and iframe — px
        // or % (rules for parsing dimension values). Not on `<canvas>`: there they set the bitmap size, i.e. the
        // natural size (§4.12.5), so `width=100 height=20; width:50px` is 50x10, not 50x20.
        switch tag {
        case "img", "video", "embed", "object", "iframe":
            if let wStr = attrs["width"], let d = Self.htmlDimension(wStr) {
                if d.percent { style.widthPercent = d.value / 100; style.width = nil }
                else { style.width = d.value; style.widthPercent = nil }
            }
            if let hStr = attrs["height"], let d = Self.htmlDimension(hStr) {
                if d.percent { style.heightPercent = d.value / 100; style.height = nil }
                else { style.height = d.value; style.heightPercent = nil }
            }
        case "hr":
            applyHorizontalRuleHints(attrs, to: &style)
        default:
            break
        }

        // HTML §15.4.3: `iframe[frameborder]` that parses (rules for parsing integers) as zero or as an error zeroes
        // the border widths (a third-party widget sets `frameBorder = 0`: 302x76, not 306x80).
        if tag == "iframe", let raw = attrs["frameborder"] {
            let digits = raw.trimmingCharacters(in: .whitespaces).prefix { $0.isNumber || $0 == "-" || $0 == "+" }
            if (Int(digits) ?? 0) == 0 { style.border = CSSBorder(width: 0, color: nil, style: "none") }
        }

        // HTML §15.3.8: `br[clear=left|right|all|both]`.
        if tag == "br", let raw = attrs["clear"] {
            switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
            case "left": style.clear = .left
            case "right": style.clear = .right
            case "all", "both": style.clear = .both
            default: break
            }
        }

        // bgcolor attribute (deprecated but still used on some sites)
        if let bgcolor = attrs["bgcolor"] {
            style.backgroundColor = valueParser.parseColor(bgcolor)
        }

        // align attribute on block elements (deprecated); the table parts map
        // it in `applyTableHints`.
        if let align = attrs["align"], !Self.tablePartTags.contains(tag) {
            switch align.lowercased() {
            case "center":
                style.textAlign = .center
            case "right":
                style.textAlign = .right
            case "left":
                style.textAlign = .left
            default:
                break
            }
        }
    }

    /// Parses an HTML pixel-or-percentage presentational attribute
    /// (`cellpadding="0"`, `border="1"`). Percentages are not supported for these
    /// two, so anything non-numeric yields nil.
    /// HTML §2.3.4 "rules for parsing a legacy font size": optional `+`/`-`,
    /// digits, relative to 3, clamped to 1…7. Returns the keyword index
    /// 1 (`x-small`) … 7 (`xxx-large`), or nil (no hint).
    static func legacyFontSize(_ raw: String) -> Int? {
        var chars = Substring(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        var sign = 0
        if chars.first == "+" { sign = 1; chars = chars.dropFirst() } else if chars.first == "-" { sign = -1; chars = chars.dropFirst() }
        let digits = chars.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, var value = Int(digits.prefix(9)) else { return nil }
        if sign == 1 { value = 3 + value } else if sign == -1 { value = 3 - value }
        return min(7, max(1, value))
    }

    /// WebKit's absolute-size keyword table (`fontSizeForKeyword`): index 0 is
    /// `xx-small`, 3 `medium`, 7 `xxx-large`. The row is keyed to the default
    /// size the element uses — `defaultFontSize` 16, or `defaultFixedFontSize`
    /// 13 when its family is the lone generic `monospace` (measured on iOS
    /// WKWebView: `<font size=5>` under monospace is 20 px, `size=+1` 16 px).
    static let fontSizeKeywordTable16: [CGFloat] = [9, 10, 13, 16, 18, 24, 32, 48]
    static let fontSizeKeywordTable13: [CGFloat] = [9, 10, 12, 13, 16, 20, 26, 39]

    /// The px size of absolute-size keyword `index` (legacy font size 1…7 is
    /// keyword index 1…7).
    static func fontSizeForKeyword(_ index: Int, fixedDefault: Bool) -> CGFloat {
        let table = fixedDefault ? fontSizeKeywordTable13 : fontSizeKeywordTable16
        return table[min(table.count - 1, max(0, index))]
    }

    /// True when a `font-family` value is exactly the generic `monospace`
    /// (WebKit's `useFixedDefaultSize`).
    static func isGenericMonospaceOnly(_ family: String?) -> Bool {
        guard let family else { return false }
        // A quoted "monospace" is a family name, not the generic.
        let f = family.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return f == "monospace" || f == ResolvedStyle.latinMonospaceToken   // the lang=en generic too
    }

    /// the language-dependent `monospace` generic (see `ResolvedStyle.latinMonospaceToken`). Runs on the computed
    /// style, after inheritance, so a child with another `lang` flips an inherited token back.
    private static let monospaceBytes: [UInt8] = Array("monospace".utf8)

    static func applyLanguageGenericFamilies(node: HNode, style: inout ResolvedStyle) {
        guard let family = style.fontFamily else { return }
        // Style perf fix (value traits): a byte scan, not `lowercased().contains` per element.
        let hasGeneric = CSSValueTraits.legacy ? family.lowercased().contains("monospace")
            : CSSValueTraits.containsASCIICaseInsensitive(family, monospaceBytes)
        guard hasGeneric else { return }
        let latin = isLatinScriptLanguage(elementLanguage(node))
        var items = splitFamilyList(family)
        var changed = false
        for i in items.indices {
            let t = items[i].trimmingCharacters(in: .whitespacesAndNewlines)
            let key = t.lowercased()
            if latin, key == "monospace" { items[i] = ResolvedStyle.latinMonospaceToken; changed = true }
            else if !latin, key == ResolvedStyle.latinMonospaceToken { items[i] = "monospace"; changed = true }
        }
        if changed { style.fontFamily = items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: ", ") }
    }

    /// HTML §3.2.6.2 the language of a node: the nearest `lang` (or
    /// `xml:lang`) attribute on it or an ancestor (lowercased; `""` for an
    /// empty one); nil when none. The engine's cached `HNode.language` (the
    /// same value `:lang()` matches against) instead of an ancestor walk per
    /// element.
    static func elementLanguage(_ node: HNode) -> String? {
        node.language
    }

    /// Primary language subtags written in Latin script by default. WebKit derives the script from the locale; only
    /// `en` / `en-US` were measured, the rest follow the same script rule. An unknown tag (`zz`) or no language keeps
    /// the script-independent default (Courier).
    static func isLatinScriptLanguage(_ lang: String?) -> Bool {
        guard let lang else { return false }
        let tag = lang.trimmingCharacters(in: .whitespaces).lowercased()
        let primary = tag.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        if tag.contains("-latn") { return true }
        return latinScriptLanguages.contains(primary)
    }

    static let latinScriptLanguages: Set<String> = [
        "en", "fr", "de", "es", "it", "pt", "nl", "sv", "da", "no", "nb", "nn", "fi", "pl", "cs", "sk", "sl", "hr",
        "hu", "ro", "tr", "id", "ms", "vi", "ca", "eu", "gl", "et", "lv", "lt", "is", "ga", "cy", "sq", "af", "sw",
        "tl", "fil", "mt", "lb", "fo", "br", "oc", "co", "la", "eo", "ha", "yo", "ig", "zu", "xh", "so", "uz", "az",
    ]

    /// Top-level comma split of a `font-family` value (quotes respected).
    static func splitFamilyList(_ value: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var quote: Character? = nil
        for c in value {
            if let q = quote { cur.append(c); if c == q { quote = nil }; continue }
            if c == "\"" || c == "'" { quote = c; cur.append(c); continue }
            if c == "," { out.append(cur); cur = ""; continue }
            cur.append(c)
        }
        out.append(cur)
        return out
    }

    /// HTML §15.3.10 `<hr>` hints (WebKit `HTMLHRElement::collectPresentationalHintsForAttribute`):
    /// `align` → auto margins, `width` → `width` (a dimension value), `color` →
    /// solid border + border/background colour, `noshade` (without `color`) →
    /// solid gray, `size` → `height: size - 2px` (≤ 1: no bottom border).
    /// m01: `<hr width=100 size=6 noshade>` is 102x6, centred, gray.
    func applyHorizontalRuleHints(_ attrs: [String: String], to style: inout ResolvedStyle) {
        if let align = attrs["align"]?.trimmingCharacters(in: .whitespaces).lowercased() {
            switch align {
            case "left": style.margin.left = 0; style.marginAutoLeft = false; style.marginAutoRight = true
            case "right": style.marginAutoLeft = true; style.margin.right = 0; style.marginAutoRight = false
            default: style.marginAutoLeft = true; style.marginAutoRight = true
            }
        }
        if let raw = attrs["width"], let d = Self.htmlDimension(raw), d.value > 0 || d.percent {
            if d.percent { style.widthPercent = d.value / 100; style.width = nil }
            else { style.width = d.value; style.widthPercent = nil }
        }
        if let raw = attrs["color"], let c = valueParser.parseColor(raw.trimmingCharacters(in: .whitespaces)) {
            style.border.style = "solid"
            style.border.color = c
            style.backgroundColor = c
        } else if attrs["noshade"] != nil {
            style.border.style = "solid"
            style.border.color = Self.uaHorizontalRuleColor
            style.backgroundColor = Self.uaHorizontalRuleColor
        }
        if let raw = attrs["size"], let d = Self.htmlDimension(raw), !d.percent {
            if d.value <= 1 {
                style.border.bottomWidth = 0
            } else {
                style.height = d.value - 2
                style.heightPercent = nil
            }
        }
    }

    static func htmlPixelAttribute(_ raw: String) -> CGFloat? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.hasSuffix("%"), let n = Double(t), n >= 0 else { return nil }
        return CGFloat(n)
    }

    // MARK: HTML §15.3.10 table hints

    static let tablePartTags: Set<String> = ["table", "caption", "colgroup", "col", "thead", "tbody",
                                              "tfoot", "tr", "td", "th"]

    /// The quirks.css `table` declarations other than `text-align`.
    static let quirksTableResets: [(String, String)] = [
        ("white-space", "normal"), ("line-height", "normal"), ("font-weight", "normal"),
        ("font-size", "medium"), ("font-variant", "normal"), ("font-style", "normal"),
    ]

    /// True when the document `node` belongs to is in quirks mode (no doctype or
    /// a quirky one, HTML §13.2.6.4.1) — *not* limited-quirks, where none of
    /// the UA-sheet quirks apply.
    static func isInQuirksModeDocument(_ node: HNode) -> Bool {
        var root = node
        var hops = 0
        while let parent = root.parent, hops < 4096 { root = parent; hops += 1 }
        return root.quirksMode == .quirks
    }

    /// HTML §2.3.4.4 "rules for parsing dimension values" (WebKit
    /// `addHTMLLengthToStyle`): leading digits (a fraction allowed), then an
    /// optional `%`; trailing garbage (`50px`) is ignored.
    static func htmlDimension(_ raw: String) -> (value: CGFloat, percent: Bool)? {
        let chars = Array(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        var i = 0
        var digits = ""
        while i < chars.count, chars[i].isASCII, chars[i].isNumber { digits.append(chars[i]); i += 1 }
        guard !digits.isEmpty else { return nil }
        if i < chars.count, chars[i] == "." {
            var frac = ""
            var j = i + 1
            while j < chars.count, chars[j].isASCII, chars[j].isNumber { frac.append(chars[j]); j += 1 }
            if !frac.isEmpty { digits += "." + frac; i = j }
        }
        guard let v = Double(digits) else { return nil }
        return (CGFloat(v), i < chars.count && chars[i] == "%")
    }

    /// WebKit `parseBorderWidthAttribute`: a non-negative integer, else 1.
    static func htmlBorderWidthAttribute(_ raw: String) -> CGFloat {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = t.prefix { $0.isASCII && $0.isNumber }
        if let n = Int(digits.prefix(9)) { return CGFloat(n) }
        return 1
    }

    /// `width`/`height`/`align`/`border`/`nowrap` on the table parts
    /// (HTML §15.3.10, WebKit `HTMLTableElement`/`HTMLTablePartElement`/
    /// `HTMLTableCellElement::collectPresentationalHintsForAttribute`).
    private func applyTableHints(tag: String, node: HNode, attrs: [String: String],
                                 to style: inout ResolvedStyle) {
        let isCell = tag == "td" || tag == "th"
        // `width` on table/col/colgroup/cells, `height` on table and every
        // part but col/colgroup/caption: a dimension, `%` allowed. A cell
        // ignores `0` (WebKit, "for compatibility with WinIE").
        if tag == "table" || tag == "col" || tag == "colgroup" || isCell,
           let raw = attrs["width"], !((tag == "col" || tag == "colgroup") && raw.contains("*")),
           let d = Self.htmlDimension(raw), !(isCell && d.value <= 0) {
            if d.percent { style.widthPercent = d.value / 100; style.width = nil } else {
                style.width = d.value; style.widthPercent = nil
            }
        }
        if tag != "col", tag != "colgroup", tag != "caption",
           let raw = attrs["height"], let d = Self.htmlDimension(raw), !(isCell && d.value <= 0) {
            if d.percent { style.heightPercent = d.value / 100; style.height = nil } else {
                style.height = d.value; style.heightPercent = nil
            }
        }
        if isCell, attrs["nowrap"] != nil { style.whiteSpace = .nowrap }

        if tag == "table" {
            // `align=center` → `margin-inline: auto`; `left`/`right` → `float`.
            switch (attrs["align"] ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
            case "center":
                style.marginAutoLeft = true; style.marginAutoRight = true
                style.margin.left = 0; style.margin.right = 0
            case "left": style.cssFloat = .left
            case "right": style.cssFloat = .right
            default: break
            }
            // `border=n`: n px on every side, `outset` (`solid` with
            // `bordercolor`) unless `frame` is given; `border=0` → 0 px.
            if let raw = attrs["border"] {
                let width = Self.htmlBorderWidthAttribute(raw)
                if width > 0, attrs["frame"] == nil {
                    style.border = CSSBorder(width: width, color: nil,
                                             style: attrs["bordercolor"] == nil ? "outset" : "solid")
                } else {
                    var b = style.border
                    b.specifiedWidth = width
                    style.border = b
                }
            }
        } else if isCell, let table = Self.nearestTableElement(of: node) {
            // WebKit `HTMLTableElement::cellBorders`: a table with `border > 0`
            // and no `rules` gives its cells `border: 1px inset` (colour
            // inherited: the table's `currentColor`); `rules=all` 1px solid.
            let rules = (table.attributeValue("rules") ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            let tableBorder = table.attributeValue("border").map(Self.htmlBorderWidthAttribute) ?? 0
            if rules == "all" {
                style.border = CSSBorder(width: 1, color: nil, style: "solid")
            } else if rules.isEmpty, tableBorder > 0 {
                style.border = CSSBorder(width: 1, color: nil,
                                         style: table.attributeValue("bordercolor") == nil ? "inset" : "solid")
            }
        }

        // `align` on the other parts: WebKit's legacy `-webkit-*` keywords.
        if tag != "table", tag != "col", tag != "colgroup", tag != "caption", let raw = attrs["align"] {
            switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
            case "center", "middle":
                style.textAlign = .center; style.textAlignLogical = nil; style.textAlignWebkitCenter = true
            case "absmiddle":
                style.textAlign = .center; style.textAlignLogical = nil; style.textAlignWebkitCenter = false
            case "left":
                style.textAlign = .left; style.textAlignLogical = nil; style.textAlignWebkitCenter = true
            case "right":
                style.textAlign = .right; style.textAlignLogical = nil; style.textAlignWebkitCenter = true
            case "justify":
                style.textAlign = .justify; style.textAlignLogical = nil; style.textAlignWebkitCenter = false
            default: break
            }
        }
    }

    /// The nearest ancestor `<table>` of `node`.
    static func nearestTableElement(of node: HNode) -> HNode? {
        var ancestor = node.parent
        var hops = 0
        while let current = ancestor, hops < 8 {
            if current.tagName == "table" { return current }
            ancestor = current.parent
            hops += 1
        }
        return nil
    }

    /// The value of `name` on the nearest ancestor `<table>` of `node`, or nil.
    static func nearestTableAttribute(of node: HNode, named name: String) -> String? {
        var ancestor = node.parent
        var hops = 0
        while let current = ancestor, hops < 8 {
            if current.tagName == "table" { return current.attributeValue(name) }
            ancestor = current.parent
            hops += 1
        }
        return nil
    }
}
