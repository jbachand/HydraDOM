import Foundation
import CoreGraphics
import CoreText
#if canImport(UIKit)
import UIKit
#endif

// MARK: - `::marker` boxes
//
// CSS Lists 3 §3: every `display: list-item` box generates a `::marker` box.
// The marker's *style* is cascaded with the item (`ResolvedStyle.markerPseudo`,
// `StyleResolver.resolvePseudoElementContent`); its *content* depends on the
// item's `list-item` counter, which `CSSGeneratedContentPass` computes in
// document order, so this pass runs after it at the end of every style
// resolution and turns each item's marker into a synthetic box in
// `PseudoElementStore` (a `-rn-pseudo` node, `data-rn-pseudo="marker"`):
//
//  * `list-style-position: inside` — the first inline box of the item
//    (`flowChildren` splices it in front of `::before`), laid out by the
//    inline formatter like any generated box;
//  * `outside` — out of flow; `CSSLayoutEngine.placeOutsideListMarker` puts it
//    next to the item's first line box (WebKit's `RenderListMarker` margins),
//    for paint only.
//
// What the box holds, per WebKit (`RenderListMarker::updateInlineMargins` /
// `computePreferredLogicalWidths`):
//  * a counter style — the text `<counter><suffix>` (`"1. "`, `"viii. "`),
//    `white-space: pre`, so its width is the text's;
//  * a `<string>` type — the string as is;
//  * `disc` / `circle` / `square` — no text: an `inline-block` of the bullet's
//    box width `W = ⌊(⌊2a/3⌋ + 1) / 2⌋ + 2` and height `a` (`a` = the marker
//    font's integer ascent), margins −1 / `a − W + 1` inside, so the advance
//    is exactly `a` (8 px at 10 px Courier). The renderer draws
//    the bullet in it (`data-rn-marker-shape`);
//  * `disclosure-open` / `-closed` — the text "▾ " / "▸ " (the `summary`);
//  * `list-style-image` — an anonymous inline `img` of the image's natural
//    size, then 7 px (`cMarkerPadding`) before the text. A `data:` raster is
//    sized here, any other image when the renderer decodes it; an image that
//    fails (an undecodable `data:` URL, or the renderer's `__imageerror` on the
//    `img`) gives the type's marker (Lists 3 §3.2). `::marker { content }` is ignored, as in WebKit.

nonisolated enum CSSListMarkerPass {

    /// WebKit's `cMarkerPadding`.
    static let markerPadding: CGFloat = 7

    static func run(root: HNode, styleMap: inout [UUID: ResolvedStyle], edit: IncrementalStyleEdit? = nil) {
        let store = PseudoElementStore.shared
        guard store.hasListMarkers else { return }
        var seen = Set<UUID>()
        var stack: [HNode] = [root]
        var visited = 0
        while let node = stack.popLast() {
            visited += 1
            if visited > 500_000 { break }
            if node.nodeType == .element, let style = styleMap[node.id] {
                if style.display == .none { continue }
                // The renderer found the marker image broken: fall back from now on.
                if let url = style.listStyleImage, url != "none", let current = store.marker(of: node.id)?.node,
                   current.children.contains(where: { $0.tagName == "img" && $0.attributeValue("src") == url
                                                      && $0.attributeValue("__imageerror") != nil }) {
                    store.noteMarkerImageFailed(url)
                }
                if let pseudo = style.markerPseudo,
                   let marker = makeMarker(for: node, style: style, base: pseudo.style) {
                    let inside = style.listStylePosition == .inside
                    if let box = store.updateMarker(origin: node, pseudo: marker, inside: inside) {
                        edit?.recordPrevious(box.id, in: styleMap)
                        styleMap[box.id] = marker.style
                        // For the renderer: which bullet to draw in an empty
                        // bullet box, and where the box lives.
                        let type = style.listStyleType ?? "disc"
                        let shape = marker.parts.isEmpty ? type : ""
                        if box.attributeValue("data-rn-marker-shape") != shape {
                            box.setAttribute(name: "data-rn-marker-shape", value: shape)
                        }
                        let position = inside ? "inside" : "outside"
                        if box.attributeValue("data-rn-marker-position") != position {
                            box.setAttribute(name: "data-rn-marker-position", value: position)
                        }
                        if let imageStyle = marker.imageStyle {
                            for child in box.children where child.nodeType == .element {
                                edit?.recordPrevious(child.id, in: styleMap)
                                styleMap[child.id] = imageStyle
                            }
                        }
                        seen.insert(node.id)
                    }
                }
            }
            for child in node.children.reversed() where child.nodeType == .element {
                stack.append(child)
            }
        }
        store.pruneMarkers(keeping: seen)
    }

    /// The marker box of `item`, or nil when it has none (`list-style: none`).
    static func makeMarker(for item: HNode, style: ResolvedStyle, base: ResolvedStyle) -> PseudoElementStyle? {
        var marker = base
        marker.display = .inline
        marker.position = .static
        marker.cssFloat = .none
        let type = style.listStyleType ?? "disc"

        // list-style-image first (Lists 3 §3.2): it replaces the type's marker
        // unless the image fails. A `data:` raster is sized here; any other image
        // is an anonymous `img` the renderer loads like `content: url()` (0x0
        // until it decodes, then its natural size) — and when that load fails
        // (`markerImageFailed`) the `list-style-type` marker is used instead.
        if let url = style.listStyleImage, url != "none",
           !PseudoElementStore.shared.markerImageFailed(url) {
            marker.margin.right = markerPadding
            var imageStyle = base
            imageStyle.display = .inline
            imageStyle.margin = CSSEdgeInsets()
            if let size = CSSContentImage.naturalSize(of: url) {
                imageStyle.width = size.width
                imageStyle.height = size.height
            }
            return PseudoElementStyle(style: marker, content: "", items: [.image(url)],
                                      imageStyle: imageStyle, parts: [.image(url)])
        }

        switch type {
        case "none":
            return nil
        case "disc", "circle", "square":
            let a = integerAscent(of: base)
            let bullet = floor((floor(a * 2 / 3) + 1) / 2)
            let w = bullet + 2
            marker.display = .inlineBlock
            marker.width = w
            marker.height = a
            marker.margin.left = -1
            marker.margin.right = a - w + 1
            return PseudoElementStyle(style: marker, content: "", items: [], imageStyle: nil, parts: [])
        case "disclosure-open", "disclosure-closed":
            let text = CSSCounterStyle.format(0, style: type) + " "
            return PseudoElementStyle(style: marker, content: text, items: [], imageStyle: nil, parts: [.text(text)])
        default:
            break
        }
        let text: String
        if let first = type.first, first == "\"" || first == "'" {
            text = CSSContentParser.literalString(type) ?? ""
        } else {
            let ordinal = PseudoElementStore.shared.listItemOrdinal(of: item.id) ?? fallbackOrdinal(item)
            text = CSSCounterStyle.format(ordinal, style: type) + ". "
        }
        guard !text.isEmpty else { return nil }
        return PseudoElementStyle(style: marker, content: text, items: [], imageStyle: nil, parts: [.text(text)])
    }

    /// The item's position among its list-item siblings — only used when the
    /// content pass has not numbered it (it numbers every list item it sees).
    private static func fallbackOrdinal(_ item: HNode) -> Int {
        guard let parent = item.parent else { return 1 }
        var n = 0
        for sibling in parent.children where sibling.nodeType == .element {
            n += 1
            if sibling == item { break }
        }
        return max(1, n)
    }

    /// WebKit's `fontMetrics.intAscent()` of the marker's primary font.
    static func integerAscent(of style: ResolvedStyle) -> CGFloat {
        let size = style.fontSize ?? 16
        guard size > 0 else { return 0 }
        #if canImport(UIKit)
        let fontStyle = style.fontStyle
        let face = FontMetrics.resolveFace(
            familyList: style.fontFamily,
            cssWeight: ResolvedStyle.cssFontWeightNumber(style.fontWeight),
            italic: fontStyle == "italic" || fontStyle == "oblique", size: size)
        return (CTFontGetAscent(face as CTFont)).rounded() + FontMetrics.webKitAscentAdjustment(face as CTFont)
        #else
        return (size * 0.8).rounded()
        #endif
    }
}
