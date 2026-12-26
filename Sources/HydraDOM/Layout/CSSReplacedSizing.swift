import Foundation
import CoreGraphics
import CoreText
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Replaced element sizing (CSS 2.2 §10.3.2 / §10.6.2 / §10.4, CSS Images 3 §4-§5,
// CSS Sizing 4 §5 `aspect-ratio`, HTML §15.4)
//
// One model for every layout path (block, atomic inline, abspos, flex, the
// intrinsic measurers):
//   1. `replacedNaturalSize` — the element's natural width / height / ratio
//      (Images 3 §4.1), each of which may be missing;
//   2. `replacedPreferredRatio` — Sizing 4 §5.1: `aspect-ratio`, the natural
//      ratio, or the HTML `width`/`height` attribute ratio (§15.4.3
//      `aspect-ratio: auto w / h`);
//   3. `replacedUsedContentSize` — CSS 2.2 §10.3.2 + §10.6.2 with the §10.4
//      constraint table, the default object size 300x150 (Images 3 §5.2) and
//      the stretch-fit width for a box that has a ratio but no natural size.

/// Natural dimensions of a replaced element (CSS Images 3 §4.1). Any of them
/// may be missing; a missing ratio with both sizes known is `width / height`.
struct CSSReplacedNaturalSize {
    var width: CGFloat?
    var height: CGFloat?
    var ratio: CGFloat?
}

extension CSSLayoutEngine {

    /// Stamps the renderer writes on an image-bearing element once its
    /// resource settled (`DOMNode` lives in Vendor/JeffJS, so the slots are
    /// attributes, lower case because `setAttribute` lower-cases names):
    /// `__intrinsicwidth`/`__intrinsicheight` (natural size, CSS px, already
    /// density-corrected), `__intrinsicratio` (the resource loaded but has no
    /// natural size: its ratio, `0` for none — an SVG with only a `viewBox`, or
    /// with neither) and `__imageerror` (the load failed).
    static let naturalRatioAttribute = "__intrinsicratio"
    static let imageErrorAttribute = "__imageerror"

    /// Replaced elements whose DOM children are never laid out as CSS boxes
    /// (HTML §15.4: the media/canvas/frame content replaces them; `<source>`,
    /// `<track>` and canvas fallback are not rendered).
    static let childlessReplacedTags: Set<String> = [
        "img", "video", "canvas", "iframe", "embed", "audio"
    ]

    /// True for the elements this file sizes: the image/media/frame replaced
    /// elements, an `<object>` that shows its resource, and inline `<svg>`.
    /// Form controls keep their own UA-defined path.
    func usesReplacedSizing(_ node: HNode) -> Bool {
        guard let tag = node.tagName else { return false }
        if Self.childlessReplacedTags.contains(tag) || tag == "svg" { return true }
        if tag == "object" { return StyleResolver.objectIsReplaced(node) }
        return false
    }

    /// HTML "rules for parsing non-negative integers" (canvas width/height).
    private static func htmlNonNegativeInteger(_ raw: String?) -> CGFloat? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var digits = ""
        var idx = s.startIndex
        if idx < s.endIndex, s[idx] == "+" { idx = s.index(after: idx) }
        while idx < s.endIndex, let d = s[idx].wholeNumberValue, s[idx].isASCII {
            digits.append(Character(String(d)))
            idx = s.index(after: idx)
        }
        guard !digits.isEmpty, let v = Double(digits) else { return nil }
        return CGFloat(v)
    }

    /// A positive CSS px number from an attribute (`12`, `12.5`, `12px`).
    private static func positiveAttributeLength(_ node: HNode, _ name: String) -> CGFloat? {
        guard let raw = node.attributes[name] else { return nil }
        var t = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if t.hasSuffix("px") { t = String(t.dropLast(2)) }
        guard let v = Double(t), v.isFinite, v > 0 else { return nil }
        return CGFloat(v)
    }

    /// Natural width / height / ratio (CSS Images 3 §4.1) of a replaced element.
    func replacedNaturalSize(_ node: HNode) -> CSSReplacedNaturalSize {
        let tag = node.tagName ?? ""
        let stampedW = Self.positiveAttributeLength(node, "__intrinsicwidth")
        let stampedH = Self.positiveAttributeLength(node, "__intrinsicheight")
        if let w = stampedW, let h = stampedH {
            return CSSReplacedNaturalSize(width: w, height: h, ratio: w / h)
        }
        switch tag {
        case "canvas":
            // HTML §4.12.5: the natural dimensions are the bitmap's, i.e. the
            // `width`/`height` attributes (300 / 150 when missing or invalid).
            let w = Self.htmlNonNegativeInteger(node.attributes["width"]) ?? 300
            let h = Self.htmlNonNegativeInteger(node.attributes["height"]) ?? 150
            return CSSReplacedNaturalSize(width: w, height: h, ratio: (w > 0 && h > 0) ? w / h : nil)
        case "svg":
            // SVG 2 §8.2 (outer `<svg>` in HTML): `width`/`height` attributes,
            // the `viewBox` ratio. The attributes are CSS lengths (WebKit
            // `SVGSVGElement::intrinsicWidth`): `em`/`ex` against the svg's own
            // font-size, a unitless number is px, a percentage is no natural
            // size. (They are also the CSS `width`/`height` presentation
            // attributes — `StyleResolver.svgRootPresentationDeclarations` — so
            // this matters when author CSS sets them back to `auto`.)
            let fontSize = styleMap[node.id]?.style.fontSize ?? 16
            func svgLength(_ name: String) -> CGFloat? {
                guard let raw = node.attributes[name] else { return nil }
                let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let units: [(String, CGFloat)] = [("px", 1), ("rem", 16), ("em", fontSize), ("ex", fontSize / 2),
                                                  ("pt", 4.0 / 3.0), ("pc", 16), ("in", 96), ("cm", 96 / 2.54),
                                                  ("mm", 96 / 25.4)]
                var number = t, scale: CGFloat = 1
                for (u, k) in units where t.hasSuffix(u) { number = String(t.dropLast(u.count)); scale = k; break }
                guard let v = Double(number), v.isFinite, v > 0 else { return nil }
                return CGFloat(v) * scale
            }
            let w = svgLength("width")
            let h = svgLength("height")
            var ratio: CGFloat?
            if let vb = node.attributes["viewBox"] ?? node.attributes["viewbox"] {
                let p = vb.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\n" || $0 == "\t" })
                    .compactMap { Double($0) }
                if p.count == 4, p[2] > 0, p[3] > 0 { ratio = CGFloat(p[2] / p[3]) }
            }
            if ratio == nil, let w, let h { ratio = w / h }
            return CSSReplacedNaturalSize(width: w, height: h, ratio: ratio)
        case "video":
            // HTML §4.8.12: the video's (or poster's) size once known; WebKit's
            // `RenderVideo` uses the 300x150 default object size, ratio 2:1, until
            // then (v01 300x150, v07 `width:100px` → 100x50).
            return CSSReplacedNaturalSize(width: 300, height: 150, ratio: 2)
        case "iframe", "audio":
            // HTML §15.4.1: no natural size — the default object size, no ratio.
            return CSSReplacedNaturalSize(width: 300, height: 150, ratio: nil)
        case "embed", "object":
            if node.attributes[Self.naturalRatioAttribute] != nil { return stampedRatioOnly(node) }
            // An image resource that has not arrived yet has no size; anything
            // else (a frame or plugin) is a 300x150 box.
            if StyleResolver.embeddedResourceIsImage(node) {
                return CSSReplacedNaturalSize(width: 0, height: 0, ratio: nil)
            }
            return CSSReplacedNaturalSize(width: 300, height: 150, ratio: nil)
        default:
            // <img>: the loaded resource's natural size, or — while it has none
            // (no `src`, still loading, lazily deferred) — nothing at all: the
            // element "represents nothing" and its box is 0x0 (HTML §15.4.4,
            // WebKit n01 / lz2). A failed load is WebKit's broken-image box
            // (grown to the alt text); an inline one with `alt=""` still
            // represents nothing (`imgRepresentsNothingInline`), a blockified one
            // keeps the 20x20 box. An img with no source at all and a non-empty
            // `alt` represents the alt text (HTML §15.4.4): a box of the text.
            if node.attributes[Self.naturalRatioAttribute] != nil { return stampedRatioOnly(node) }
            if node.attributes[Self.imageErrorAttribute] != nil {
                return brokenImageNaturalSize(node, alt: node.attributes["alt"], showsIcon: true)
            }
            if tag == "img", let alt = node.attributes["alt"], !alt.isEmpty, Self.imgHasNoSource(node) {
                return brokenImageNaturalSize(node, alt: alt, showsIcon: false)
            }
            return CSSReplacedNaturalSize(width: 0, height: 0, ratio: nil)
        }
    }

    /// A loaded resource with no natural width/height (Images 3 §4.1): its
    /// ratio if it has one (`__intrinsicratio` > 0), else nothing.
    private func stampedRatioOnly(_ node: HNode) -> CSSReplacedNaturalSize {
        let r = Self.positiveAttributeLength(node, Self.naturalRatioAttribute)
        return CSSReplacedNaturalSize(width: nil, height: nil, ratio: r)
    }

    /// WebKit `RenderImage::setImageSizeForAltText`: a failed image is the
    /// broken-image box — the 16x16 icon + 4 px = 20x20 — expanded to hold its
    /// alt text: `max(20, ceil(text width) + 4)` x `max(20, font height + 4)`,
    /// the font height being the primary font's ascent + descent (not
    /// `line-height`). Without an image request (no source) only the text box
    /// counts. Its ratio is that box's (probe: `alt="aa"; width:30px` is 30x30,
    /// a long alt 173x20, `alt="aa"` at 20px Courier 29x25, no-src `alt="foo"`
    /// 23x15).
    private func brokenImageNaturalSize(_ node: HNode, alt: String?, showsIcon: Bool) -> CSSReplacedNaturalSize {
        var w: CGFloat = showsIcon ? 20 : 0, h: CGFloat = showsIcon ? 20 : 0
        if let alt, !alt.isEmpty, let boxed = styleMap[node.id], let measurer = textMeasurer {
            let text = measurer.measureText(alt, boxedStyle: boxed, maxWidth: .greatestFiniteMagnitude)
            let st = boxed.style
            let font = CoreTextMeasurer.resolvedFace(st, size: max(0.01, st.fontSize ?? 16)).font as CTFont
            let fontHeight = FontMetrics.contentAscent(font) + FontMetrics.contentDescent(font)
            w = max(w, ceil(min(text.width, 1024)) + 4)
            h = max(h, min(fontHeight, 256) + 4)
        }
        guard w > 0, h > 0 else { return CSSReplacedNaturalSize(width: 0, height: 0, ratio: nil) }
        return CSSReplacedNaturalSize(width: w, height: h, ratio: w / h)
    }

    /// An `<img>` that never makes a request (HTML §4.8.4.3 "update the image
    /// data": no `srcset` candidate, and `src` absent or empty — also inside a
    /// `<picture>` whose sources have no `srcset`).
    static func imgHasNoSource(_ node: HNode) -> Bool {
        func blank(_ v: String?) -> Bool { (v ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard blank(node.attributes["src"]), blank(node.attributes["srcset"]) else { return false }
        if let parent = node.parent, parent.tagName == "picture" {
            for sibling in parent.flatTreeChildren where sibling.tagName == "source" {
                if !blank(sibling.attributes["srcset"]) { return false }
            }
        }
        return true
    }

    /// HTML §15.4.2: an inline-level img whose load failed with `alt=""`
    /// represents nothing and is not expected to change.
    func imgRepresentsNothingInline(_ node: HNode, style: ResolvedStyle) -> Bool {
        guard node.tagName == "img", node.attributes[Self.imageErrorAttribute] != nil,
              node.attributes["alt"] == "", style.display == .inline || style.display == .inlineBlock,
              !style.isFloatingBox,
              style.position != .absolute, style.position != .fixed else { return false }
        guard let parent = node.parent, let ps = styleMap[parent.id] else { return true }
        switch ps.style.display {
        case .flex, .inlineFlex, .grid, .inlineGrid: return false   // blockified item
        default: return true
        }
    }

    /// CSS Sizing 4 §5.1: the preferred aspect ratio (width / height) and
    /// whether it is a ratio of the border box (`box-sizing: border-box` with
    /// an explicit `<ratio>`; a natural ratio is always of the content box).
    func replacedPreferredRatio(_ node: HNode, style: ResolvedStyle,
                                natural: CSSReplacedNaturalSize) -> (ratio: CGFloat, borderBox: Bool)? {
        if let ar = style.aspectRatio, ar > 0, !style.aspectRatioAuto {
            return (ar, style.boxSizing == .borderBox)
        }
        // A failed image's broken-image box is not a natural ratio of the resource (there is none): the
        // `width`/`height` attribute ratio (HTML §15.4.3) wins over it —, WebKit 250x77 for `width=250 height=77;
        // height:auto`, not the box's square.
        if node.tagName == "img", node.attributes[Self.imageErrorAttribute] != nil,
           style.aspectRatio == nil,
           let w = Self.positiveAttributeLength(node, "width"),
           let h = Self.positiveAttributeLength(node, "height") {
            return (w / h, false)
        }
        if let r = natural.ratio, r > 0 { return (r, false) }
        if let ar = style.aspectRatio, ar > 0 { return (ar, style.boxSizing == .borderBox) }
        // HTML §15.4.3: `width`/`height` attributes map to `aspect-ratio: auto
        // w / h` on img and video (n04: a broken img with both keeps 6/1).
        if let tag = node.tagName, tag == "img" || tag == "video",
           let w = Self.positiveAttributeLength(node, "width"),
           let h = Self.positiveAttributeLength(node, "height") {
            return (w / h, false)
        }
        return nil
    }

    /// The used content-box size of a replaced element: CSS 2.2 §10.3.2 (width),
    /// §10.6.2 (height) and §10.4/§10.7 (min/max, the constraint table when
    /// both sizes are auto), with Sizing 4's `aspect-ratio`.
    /// - `cbWidth`: the containing block width, or nil while measuring an
    ///   intrinsic contribution (percentage widths and min/max widths then
    ///   behave as `auto` / `none`).
    /// - `cbHeight`: the containing block's definite height for percentage
    ///   heights (nil: they behave as `auto`).
    /// - `ignoringSpecifiedWidth`: size as if `width` were `auto` (the
    ///   element's own shrink-to-fit / content size suggestion).
    func replacedUsedContentSize(_ node: HNode, style: ResolvedStyle, box: BoxModel,
                                 cbWidth: CGFloat?, cbHeight: CGFloat?,
                                 ignoringSpecifiedWidth: Bool = false,
                                 usedWidth: CGFloat? = nil) -> CGSize {
        // HTML §15.4.2: an img that represents nothing and is not expected to change (its load failed and `alt=""`) is
        // an empty inline element, so `width`/`height` do not apply: 0x0. Only an inline-level img: a block-level one
        // keeps its box.
        if imgRepresentsNothingInline(node, style: style) {
            return .zero
        }
        let eH = box.borderLeft + box.paddingLeft + box.paddingRight + box.borderRight
        let eV = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        let bb = style.boxSizing == .borderBox
        let cbW = cbWidth ?? 0
        let widthPct = style.widthPercent != nil || style.widthCalcExpr != nil
        let heightPct = style.heightPercent != nil || style.heightCalcExpr != nil

        var cssW: CGFloat? = usedWidth
        if usedWidth == nil, !ignoringSpecifiedWidth, !(cbWidth == nil && widthPct),
           let w = resolveWidth(style: style, availableWidth: cbW) {
            cssW = bb ? max(0, w - eH) : max(0, w)
        }
        var cssH: CGFloat?
        if heightPct {
            if let base = cbHeight, let h = resolveHeight(style: style, availableHeight: base) {
                cssH = bb ? max(0, h - eV) : max(0, h)
            }
        } else if let h = style.height {
            cssH = bb ? max(0, h - eV) : max(0, h)
        }

        // min/max in content-box terms (§10.4 / §10.7).
        let minWPct = style.minWidthPercent != nil || style.minWidthCalcExpr != nil
        let maxWPct = style.maxWidthPercent != nil || style.maxWidthCalcExpr != nil
        var minW = (cbWidth == nil && minWPct) ? 0 : resolveMinWidth(style: style, availableWidth: cbW)
        var maxW = (cbWidth == nil && maxWPct) ? .greatestFiniteMagnitude
            : resolveMaxWidth(style: style, availableWidth: cbW)
        var minH: CGFloat = 0
        var maxH: CGFloat = .greatestFiniteMagnitude
        if style.minHeightPercent != nil || style.minHeightCalcExpr != nil {
            if let base = cbHeight { minH = resolveMinHeight(style: style, availableHeight: base) }
        } else {
            minH = style.minHeight ?? 0
        }
        if style.maxHeightPercent != nil || style.maxHeightCalcExpr != nil {
            if let base = cbHeight { maxH = resolveMaxHeight(style: style, availableHeight: base) }
        } else {
            maxH = style.maxHeight ?? .greatestFiniteMagnitude
        }
        if bb {
            if minW > 0 { minW = max(0, minW - eH) }
            if maxW < .greatestFiniteMagnitude { maxW = max(0, maxW - eH) }
            if minH > 0 { minH = max(0, minH - eV) }
            if maxH < .greatestFiniteMagnitude { maxH = max(0, maxH - eV) }
        }
        // §10.4: max-width below min-width → min wins (the same for heights).
        maxW = max(maxW, minW)
        maxH = max(maxH, minH)
        func clampW(_ v: CGFloat) -> CGFloat { min(max(v, minW), maxW) }
        func clampH(_ v: CGFloat) -> CGFloat { min(max(v, minH), maxH) }

        let natural = replacedNaturalSize(node)
        let preferred = replacedPreferredRatio(node, style: style, natural: natural)
        func heightFrom(_ w: CGFloat) -> CGFloat? {
            guard let p = preferred else { return nil }
            return p.borderBox ? max(0, (w + eH) / p.ratio - eV) : w / p.ratio
        }
        func widthFrom(_ h: CGFloat) -> CGFloat? {
            guard let p = preferred else { return nil }
            return p.borderBox ? max(0, (h + eV) * p.ratio - eH) : h * p.ratio
        }

        switch (cssW, cssH) {
        case let (w?, h?):
            return CGSize(width: clampW(w), height: clampH(h))
        case let (w?, nil):
            // §10.6.2: height from the ratio, else the natural height, else 150.
            let W = clampW(w)
            let H = heightFrom(W) ?? natural.height ?? 150
            return CGSize(width: W, height: clampH(H))
        case let (nil, h?):
            // §10.3.2: width from the ratio, else the natural width, else 300.
            let H = clampH(h)
            let W = widthFrom(H) ?? natural.width ?? 300
            return CGSize(width: clampW(W), height: H)
        case (nil, nil):
            var W: CGFloat
            var H: CGFloat
            if let nw = natural.width {
                W = nw
                H = heightFrom(nw) ?? natural.height ?? 150
            } else if let nh = natural.height {
                H = nh
                W = widthFrom(nh) ?? 300
            } else if let p = preferred {
                // A ratio but no natural size (a viewBox-only SVG): CSS 2.2
                // leaves it undefined; CSS Sizing / WebKit use the stretch-fit
                // width of the containing block (s02 100x25). While measuring,
                // Images 3 §5.2's default sizing: contain within 300x150.
                if let cbWidth {
                    W = max(0, cbWidth - box.marginLeft - box.marginRight - eH)
                } else {
                    W = min(300, 150 * p.ratio)
                }
                H = heightFrom(W) ?? 150
            } else {
                // Images 3 §5.2: the default object size.
                W = 300
                H = 150
            }
            guard preferred != nil, W > 0, H > 0 else {
                return CGSize(width: clampW(W), height: clampH(H))
            }
            // §10.4's constraint table (both `auto`, a ratio).
            let w = W, h = H
            if w > maxW && h > maxH {
                if maxW / w <= maxH / h { W = maxW; H = max(minH, maxW * h / w) }
                else { W = max(minW, maxH * w / h); H = maxH }
            } else if w < minW && h < minH {
                if minW / w <= minH / h { W = min(maxW, minH * w / h); H = minH }
                else { W = minW; H = min(maxH, minW * h / w) }
            } else if w < minW && h > maxH {
                W = minW; H = maxH
            } else if w > maxW && h < minH {
                W = maxW; H = minH
            } else if w > maxW {
                W = maxW; H = max(maxW * h / w, minH)
            } else if w < minW {
                W = minW; H = min(minW * h / w, maxH)
            } else if h > maxH {
                W = max(maxH * w / h, minW); H = maxH
            } else if h < minH {
                W = min(minH * w / h, maxW); H = minH
            }
            return CGSize(width: W, height: H)
        }
    }

    /// `HYDRADOM_COMPRESSIBLE_MIN_WIDTH_LEGACY=1`: a compressible replaced element's min-content contribution ignores its
    /// fixed `min-width` (old: 0 + padding / border). `HYDRADOM_COMPRESSIBLE_MIN_WIDTH_DEBUG=1` logs each floor.
    nonisolated static let compressibleMinWidthLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_COMPRESSIBLE_MIN_WIDTH_LEGACY"] == "1"
        if on { print("[Layout] compressible replaced min-content ignores min-width (HYDRADOM_COMPRESSIBLE_MIN_WIDTH_LEGACY=1)") }
        return on
    }()
    nonisolated static let compressibleMinWidthDebug = ProcessInfo.processInfo.environment["HYDRADOM_COMPRESSIBLE_MIN_WIDTH_DEBUG"] == "1"

    /// Sizing 3 §5.2: a replaced element's min-/max-content contribution,
    /// border box (no margins). A *compressible* replaced element (percentage
    /// `width` or `max-width`, §5.2.2) contributes 0 to min-content; a
    /// percentage width otherwise behaves as `auto` (§5.2.1), so a float around
    /// `<img style="width:100%">` is the image's natural width (c04).
    @inline(never)
    func replacedContentContribution(_ node: HNode, style: ResolvedStyle, minContent: Bool,
                                     ignoringSpecifiedWidth: Bool) -> CGFloat {
        let box = resolveBoxModel(style: style, availableWidth: 0)
        let eH = box.borderLeft + box.paddingLeft + box.paddingRight + box.borderRight
        if minContent, node.tagName != "svg",
           style.widthPercent != nil || style.widthCalcExpr != nil
            || style.maxWidthPercent != nil || style.maxWidthCalcExpr != nil {
            // Sizing 3 §5.2.2 / §5.1: the zero contribution is still floored by a fixed `min-width` (a media site's
            // card images: `width: 100%; min-inline-size: 152px` in a shrinkable flex item: the item's automatic
            // minimum was 16 px, so a row of cards squashed to 20 px images; WebKit keeps 152).
            if !Self.compressibleMinWidthLegacy, let mw = style.minWidth, mw > 0 {
                let floor = style.boxSizing == .borderBox ? max(mw, eH) : mw + eH
                if Self.compressibleMinWidthDebug { print("[ReplacedSizing] compressible <\(node.tagName ?? "?")> min-content floored at \(floor)") }
                return floor
            }
            return eH
        }
        let size = replacedUsedContentSize(node, style: style, box: box, cbWidth: nil,
                                           cbHeight: percentHeightBase,
                                           ignoringSpecifiedWidth: ignoringSpecifiedWidth)
        return size.width + eH
    }

    /// True when a replaced box's DOM children are not laid out (every
    /// replaced box this file sizes except inline `<svg>`, whose children the
    /// SVG painter reads and the element walker reports).
    func replacedSkipsChildren(_ node: HNode) -> Bool {
        guard let tag = node.tagName, tag != "svg" else { return false }
        // A textarea's text is its default value, painted by the control (`rows` sizes it): never child boxes.
        if tag == "textarea", !Self.textareaChildrenLegacy { return true }
        return usesReplacedSizing(node)
    }

    /// The in-flow used content size of a replaced box whose containing block
    /// is `availableWidth` wide (block-level or atomic inline). Out of line:
    /// the block and inline-block paths are on the layout recursion path.
    @inline(never)
    func replacedBlockContentSize(_ node: HNode, boxed: BoxedStyle?, availableWidth: CGFloat) -> CGSize {
        let style = boxed?.style ?? ResolvedStyle()
        return replacedBlockContentSize(node, style: style, availableWidth: availableWidth)
    }

    @inline(never)
    func replacedBlockContentSize(_ node: HNode, style: ResolvedStyle, availableWidth: CGFloat) -> CGSize {
        let box = resolveBoxModel(style: style, availableWidth: availableWidth)
        // A row flex item is laid out (phase 5) with its used main size as the
        // available width: that is its definite width, and its height follows
        // through the ratio (Flexbox §9.4 step 7; c02 100x50).
        var usedWidth: CGFloat?
        if let parent = node.parent, let ps = styleMap[parent.id]?.style,
           ps.display == .flex || ps.display == .inlineFlex,
           ps.flexDirection == .row || ps.flexDirection == .rowReverse,
           style.position != .absolute, style.position != .fixed {
            let eH = box.borderLeft + box.paddingLeft + box.paddingRight + box.borderRight
            usedWidth = max(0, availableWidth - box.marginLeft - box.marginRight - eH)
        }
        return replacedUsedContentSize(node, style: style, box: box,
                                       cbWidth: availableWidth, cbHeight: percentHeightBase,
                                       usedWidth: usedWidth)
    }

    /// `measureIntrinsicSize` for a replaced box: its margin box.
    @inline(never)
    func replacedMeasuredOuterSize(_ node: HNode, style: ResolvedStyle, availableWidth: CGFloat) -> CGSize {
        let box = resolveBoxModel(style: style, availableWidth: availableWidth)
        let size = replacedUsedContentSize(node, style: style, box: box,
                                           cbWidth: availableWidth, cbHeight: percentHeightBase)
        return CGSize(
            width: size.width + box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight
                + box.marginLeft + box.marginRight,
            height: size.height + box.paddingTop + box.paddingBottom + box.borderTop + box.borderBottom
                + box.marginTop + box.marginBottom)
    }

    // MARK: `aspect-ratio` on non-replaced boxes (Sizing 4 §5.1)

    /// The content height a non-replaced box's `aspect-ratio` gives its
    /// content width: the ratio is of the `box-sizing` box (a07: border-box
    /// 60 wide, padding 5, ratio 2 → border box 60x30, content 20).
    func aspectRatioContentHeight(style: ResolvedStyle, box: BoxModel, contentWidth: CGFloat) -> CGFloat {
        guard let ar = style.aspectRatio, ar > 0 else { return 0 }
        if style.boxSizing == .borderBox {
            let eH = box.borderLeft + box.paddingLeft + box.paddingRight + box.borderRight
            let eV = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
            return max(0, (contentWidth + eH) / ar - eV)
        }
        return contentWidth / ar
    }

    /// Sizing 4 §5.1: a box with `width: auto`, a preferred aspect ratio and a
    /// definite height takes its width from the height (a02: height 20,
    /// ratio 3 → 60), clamped by min/max-width. nil when the height is not
    /// definite.
    @inline(never)
    func aspectRatioTransferredWidth(boxed: BoxedStyle?, box: BoxModel, availableWidth: CGFloat) -> CGFloat? {
        guard let style = boxed?.style, let ar = style.aspectRatio, ar > 0,
              let h = resolveHeightAgainstCB(style: style) else { return nil }
        let eH = box.borderLeft + box.paddingLeft + box.paddingRight + box.borderRight
        let w: CGFloat
        if style.boxSizing == .borderBox {
            w = max(0, h * ar - eH)
        } else {
            w = h * ar
        }
        // `box.minContentWidth` is the used min-width (content box); max-width
        // is re-resolved here the same way `resolveBoxModel` does.
        var maxW = resolveMaxWidth(style: style, availableWidth: availableWidth)
        if style.boxSizing == .borderBox, maxW < .greatestFiniteMagnitude { maxW = max(0, maxW - eH) }
        return clampDimension(w, min: box.minContentWidth, max: maxW)
    }

    // MARK: Positioned-layout rules found through a product site hero

    /// CSS 2.2 §10.3.7: the static position of an inline-level out-of-flow box
    /// on a line with nothing else on it is where that empty line box puts it:
    /// the `text-align` offset of a zero-width line (centre → half the width).
    @inline(never)
    func emptyLineStaticOffset(_ boxed: BoxedStyle?, contentWidth: CGFloat) -> CGFloat {
        guard let style = boxed?.style, contentWidth > 0 else { return 0 }
        let align = Self.physicalLineAlign(textAlign: style.textAlign, logical: style.textAlignLogical,
                                           last: nil, isLastLine: false, rtl: style.direction == .rtl)
        switch align {
        case .center: return contentWidth / 2
        case .right: return contentWidth
        default: return 0
        }
    }

    /// The definite content height an absolutely positioned box gives its
    /// children's percentages (CSS 2.2 §10.5 / Sizing 3 §4.1): its `height`
    /// resolved against the containing block, or — `height: auto` with both
    /// `top` and `bottom` — the stretch height; nil otherwise.
    @inline(never)
    func absoluteDefiniteContentHeight(style: ResolvedStyle, box: BoxModel, containingSize: CGSize) -> CGFloat? {
        let cbH = containingSize.height
        let edges = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        var content: CGFloat
        if let h = resolveHeight(style: style, availableHeight: cbH) {
            content = style.boxSizing == .borderBox ? max(0, h - edges) : h
        } else if let top = style.usedInset(.top, base: cbH), let bottom = style.usedInset(.bottom, base: cbH) {
            content = max(0, cbH - top - bottom - box.marginTop - box.marginBottom - edges)
        } else {
            return nil
        }
        var minH = resolveMinHeight(style: style, availableHeight: cbH)
        var maxH = resolveMaxHeight(style: style, availableHeight: cbH)
        if style.boxSizing == .borderBox {
            if minH > 0 { minH = max(0, minH - edges) }
            if maxH < .greatestFiniteMagnitude { maxH = max(0, maxH - edges) }
        }
        content = clampDimension(content, min: minH, max: maxH)
        return content
    }
}
