import Foundation

// MARK: - SVG paint servers, Mobile Safari rules
//
// `HydraDisplayListBuilder.paintSVG` resolved `url(#id)` only for `fill`, and only against the ids inside the same
// `<svg>`. WebKit resolves a paint server, `<use href>` and the other `url(#id)` references against the whole
// document (first element in tree order with that id), and a gradient paints strokes the same way it paints fills.
// So a sprite sheet or a `<defs>` block in a hidden `<svg width=0 height=0>` styles every other svg on the page.
//
// What changed (all in `paintSVG`):
//  * `stroke="url(#g)"` (attribute or `style`) paints the stroke with the gradient, its bounding box the shape's
//    geometry box as for fills (SVG 2 §13.2: objectBoundingBox excludes the stroke);
//  * `stroke-opacity` scales a stroke colour or gradient (it was dropped);
//  * a reference the svg's own ids do not answer falls back to the document's ids (one walk per display-list build,
//    only when a reference misses), for paint servers, `<use>` targets and a gradient's `href` stops.
//    `HYDRADOM_SVG_PAINT_LEGACY=1` = the old per-svg, fill-only behaviour. `HYDRADOM_SVG_PAINT_DEBUG=1` logs `[SVGPaint]` lines.
//    Patterns and markers: neither painter has a pattern paint nor marker placement (the browser app's UIKit renderer
//    skips both too), so a `fill="url(#pattern)"` keeps its fallback colour and markers do not draw (still open).
nonisolated enum HydraSVGPaintParity {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_SVG_PAINT_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_SVG_PAINT_DEBUG"] == "1"

    static func log(_ s: @autoclosure () -> String) {
        if debug { print("[SVGPaint] \(s())") }
    }

    /// Every element id in the document, first in tree order wins (`getElementById`'s answer). Explicit stack.
    static func indexIDs(_ document: HNode) -> [String: HNode] {
        var map: [String: HNode] = [:]
        var stack: [HNode] = [document]
        var visited = 0
        while let n = stack.popLast() {
            visited += 1
            if n.nodeType == .element, let id = n.attributes["id"], !id.isEmpty, map[id] == nil { map[id] = n }
            // Reverse so the pop order is tree order (first id wins).
            let kids = n.flatTreeChildren
            for c in kids.reversed() where c.nodeType == .element { stack.append(c) }
        }
        log("document id index: \(map.count) ids over \(visited) nodes")
        return map
    }
}
