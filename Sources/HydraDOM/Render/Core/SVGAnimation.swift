import CoreGraphics
import Foundation

/// SVG geometry for the script-facing SVG DOM: `SVGGraphicsElement.getBBox()` and `getCTM()` (SVG 2 §5.10 / §8.x). The
/// shapes are built exactly as `SVGCoreGraphicsRenderer` paints them (same parsers), so the box is the painted
/// geometry's tight bounds. The host installs `bboxProvider` / `ctmProvider` on `ScriptEngine` (the JS glue cannot
/// depend on Renderer/); the SMIL timing model (`beginElement()`, `<animate>`, `<animateTransform>`) lives in the JS
/// glue (`ScriptEngine.interactionPolyfill`, "SVG DOM").
enum SVGGeometry {
    private static let nonRendered: Set<String> = [
        "defs", "clipPath", "clippath", "mask", "linearGradient", "lineargradient", "radialGradient",
        "radialgradient", "pattern", "symbol", "title", "desc", "metadata", "style", "script",
        "animate", "animateTransform", "animatetransform", "animateMotion", "animatemotion", "set",
        "filter", "marker",
    ]

    private static func number(_ node: HNode, _ name: String) -> CGFloat {
        parseSVGFloat(node.svgAttribute(name)) ?? 0
    }

    /// The shape's geometry path in its own user space (before its `transform`).
    static func shapePath(of node: HNode) -> CGPath? {
        switch node.tagName {
        case "path":
            return node.svgAttribute("d").map { parseSVGPathD($0) }
        case "rect":
            let r = CGRect(x: number(node, "x"), y: number(node, "y"),
                           width: max(0, number(node, "width")), height: max(0, number(node, "height")))
            return CGPath(rect: r, transform: nil)
        case "circle":
            let r = max(0, number(node, "r"))
            return CGPath(ellipseIn: CGRect(x: number(node, "cx") - r, y: number(node, "cy") - r,
                                            width: 2 * r, height: 2 * r), transform: nil)
        case "ellipse":
            let rx = max(0, number(node, "rx")), ry = max(0, number(node, "ry"))
            return CGPath(ellipseIn: CGRect(x: number(node, "cx") - rx, y: number(node, "cy") - ry,
                                            width: 2 * rx, height: 2 * ry), transform: nil)
        case "line":
            let p = CGMutablePath()
            p.move(to: CGPoint(x: number(node, "x1"), y: number(node, "y1")))
            p.addLine(to: CGPoint(x: number(node, "x2"), y: number(node, "y2")))
            return p
        case "polyline", "polygon":
            guard let pts = parseSVGPoints(node.svgAttribute("points")), !pts.isEmpty else { return nil }
            let p = CGMutablePath()
            p.addLines(between: pts)
            if node.tagName == "polygon" { p.closeSubpath() }
            return p
        default:
            return nil
        }
    }

    /// Tight bounds of a path; a degenerate one (a horizontal line) keeps its extent.
    private static func bounds(_ path: CGPath) -> CGRect? {
        if path.isEmpty { return nil }
        let b = path.boundingBoxOfPath
        return b.isNull ? nil : b
    }

    /// `getBBox()`: the element's geometry bounds in its own user space. Containers union
    /// their rendered children, each mapped through the child's `transform`.
    static func bbox(of node: HNode) -> CGRect? {
        guard let tag = node.tagName else { return nil }
        if let path = shapePath(of: node) { return bounds(path) ?? .zero }
        if ["polyline", "polygon", "path"].contains(tag) { return .zero }
        var union: CGRect?
        for child in node.flatTreeChildren where child.nodeType == .element {
            guard let ct = child.tagName, !nonRendered.contains(ct),
                  child.svgAttribute("display") != "none",
                  let b = bbox(of: child) else { continue }
            var mapped = b
            if let t = child.svgAttribute("transform") { mapped = b.applying(parseSVGTransform(t)) }
            union = union.map { $0.union(mapped) } ?? mapped
        }
        return union ?? (["g", "svg", "a", "switch", "symbol", "text", "use"].contains(tag) ? .zero : nil)
    }

    /// The viewBox → viewport transform of an `<svg>` of the given viewport size
    /// (`preserveAspectRatio` xMidYMid meet, the initial value; `none` stretches).
    static func viewBoxTransform(of svg: HNode, viewport: CGSize) -> CGAffineTransform {
        guard let raw = svg.svgAttribute("viewBox") ?? svg.svgAttribute("viewbox") else { return .identity }
        let parts = raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap { Double($0) }
        guard parts.count == 4, parts[2] > 0, parts[3] > 0 else { return .identity }
        let vb = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
        var sx = viewport.width / vb.width, sy = viewport.height / vb.height
        var tx = -vb.minX * sx, ty = -vb.minY * sy
        let par = (svg.svgAttribute("preserveAspectRatio") ?? svg.svgAttribute("preserveaspectratio") ?? "").lowercased()
        if !par.hasPrefix("none") {
            let slice = par.contains("slice")
            let s = slice ? max(sx, sy) : min(sx, sy)
            sx = s; sy = s
            let align = par.split(separator: " ").first.map(String.init) ?? "xmidymid"
            let freeX = viewport.width - vb.width * s, freeY = viewport.height - vb.height * s
            let fx: CGFloat = align.contains("xmin") ? 0 : align.contains("xmax") ? 1 : 0.5
            let fy: CGFloat = align.contains("ymin") ? 0 : align.contains("ymax") ? 1 : 0.5
            tx = -vb.minX * s + freeX * fx
            ty = -vb.minY * s + freeY * fy
        }
        return CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: tx, ty: ty)
    }

    /// `getCTM()`: the element's user space → the nearest `<svg>` viewport, i.e. the
    /// element's own `transform`, its ancestors' up to that svg, and the svg's viewBox
    /// mapping. `viewportSize` is the nearest svg's used size (layout), when known.
    static func ctm(of node: HNode, viewportSize: (HNode) -> CGSize?) -> CGAffineTransform {
        var m = CGAffineTransform.identity
        var cur: HNode? = node
        while let n = cur, n.nodeType == .element {
            if n.tagName == "svg", n != node {
                let size = viewportSize(n) ?? CGSize(width: parseSVGDimension(n.svgAttribute("width")) ?? 300,
                                                    height: parseSVGDimension(n.svgAttribute("height")) ?? 150)
                m = m.concatenating(viewBoxTransform(of: n, viewport: size))
                return m
            }
            if n.tagName != "svg", let t = n.svgAttribute("transform") { m = m.concatenating(parseSVGTransform(t)) }
            cur = n.parent
        }
        return m
    }
}
