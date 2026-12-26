import Foundation
import CoreGraphics

// MARK: - Gradient paint servers in SVG resources
//
// `SVGCoreGraphicsRenderer` (the rasteriser of `<img src=*.svg>` and CSS `url(*.svg)` images, both apps) had no
// paint servers: `fill="url(#g)"` resolved to the inherited fill, black before the root-paint fix and nothing
// after it (the usual exported icon has `fill="none"` on the root). developer.mozilla.org's Baseline browser logos
// (Edge, Firefox, Safari: linear + radial gradients with `gradientTransform`, `userSpaceOnUse`) drew as nothing.
// This draws `linearGradient` / `radialGradient` fills (SVG 2 §14.2 / §14.3): stops with `stop-color` /
// `stop-opacity` (attribute or style), `href` stop inheritance, `gradientUnits`, `gradientTransform`, pad spread.
// The inline-SVG painters already had theirs (`UIKitRenderView.makeSVGGradientLayer`, the builder's `svgGradient`).
// `HYDRADOM_SVG_IMAGE_GRADIENTS_LEGACY=1` = no gradients (old behaviour); `HYDRADOM_SVG_IMAGE_GRADIENTS_DEBUG=1` logs each one.
extension SVGCoreGraphicsRenderer {
    static let gradientsLegacy = ProcessInfo.processInfo.environment["HYDRADOM_SVG_IMAGE_GRADIENTS_LEGACY"] == "1"
    static let gradientsDebug = ProcessInfo.processInfo.environment["HYDRADOM_SVG_IMAGE_GRADIENTS_DEBUG"] == "1"

    /// The gradient `node`'s own `fill` names, if any.
    static func fillGradient(for node: HNode) -> HNode? {
        guard !gradientsLegacy else { return nil }
        let raw = extractSVGStyleProperty("fill", from: node) ?? node.attributes["fill"]
        guard let id = RenderRules.svgPaintReference(raw) else { return nil }
        guard let def = element(withID: id, near: node) else { return nil }
        let tag = def.tagName?.lowercased() ?? ""
        return tag == "lineargradient" || tag == "radialgradient" ? def : nil
    }

    /// Fills `path` (element user space; `transform` maps it to the context) with gradient `def`.
    /// Returns false when the gradient cannot be drawn (fewer than one stop).
    @discardableResult
    static func drawGradientFill(_ def: HNode, path: CGPath, transform: CGAffineTransform, in ctx: CGContext,
                                 fillRule: CGPathFillRule, opacity: CGFloat) -> Bool {
        // Stops: the gradient's own, else those of the gradient its `href` names (one hop is the common case;
        // follow up to 4).
        var stopHost = def
        var hops = 0
        while !stopHost.flatTreeChildren.contains(where: { $0.tagName?.lowercased() == "stop" }), hops < 4,
              let href = stopHost.attributes["href"] ?? stopHost.attributes["xlink:href"], href.hasPrefix("#"),
              let next = element(withID: String(href.dropFirst()), near: def) {
            stopHost = next
            hops += 1
        }
        var colors: [CGColor] = []
        var locations: [CGFloat] = []
        for stop in stopHost.flatTreeChildren where stop.tagName?.lowercased() == "stop" {
            let rawOffset = stop.attributes["offset"] ?? extractSVGStyleProperty("offset", from: stop) ?? "0"
            var offset: CGFloat = rawOffset.hasSuffix("%")
                ? CGFloat((Double(rawOffset.dropLast()) ?? 0) / 100) : (parseSVGFloat(rawOffset) ?? 0)
            offset = min(max(offset, locations.last ?? 0), 1)   // offsets never go backwards (§14.4)
            var color = svgColorFromString(stop.attributes["stop-color"] ?? extractSVGStyleProperty("stop-color", from: stop))
                ?? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            let so = parseSVGFloat(stop.attributes["stop-opacity"] ?? extractSVGStyleProperty("stop-opacity", from: stop)) ?? 1
            let a = color.alpha * min(max(so, 0), 1) * opacity
            if a != color.alpha { color = color.copy(alpha: a) ?? color }
            colors.append(color)
            locations.append(offset)
        }
        guard let first = colors.first else { return false }
        if colors.count == 1 { colors.append(first); locations = [0, 1] }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations) else { return false }

        // Attributes not set here come from the `href` chain too (SVG 2 §14.2.1), one level is enough in practice.
        func attr(_ name: String) -> String? {
            def.attributes[name] ?? (stopHost.id != def.id ? stopHost.attributes[name] : nil)
        }
        let userSpace = (attr("gradientUnits") ?? attr("gradientunits")) == "userSpaceOnUse"
        let bbox = path.boundingBoxOfPath
        if !userSpace, bbox.width <= 0 || bbox.height <= 0 { return false }
        func number(_ raw: String?, _ fallback: CGFloat) -> CGFloat {
            guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return fallback }
            if raw.hasSuffix("%"), let v = Double(raw.dropLast()) { return CGFloat(v / 100) }
            return parseSVGFloat(raw) ?? fallback
        }

        ctx.saveGState()
        defer { ctx.restoreGState() }
        var t = transform
        guard let devicePath = path.copy(using: &t) else { return false }
        ctx.addPath(devicePath)
        ctx.clip(using: fillRule)
        ctx.concatenate(transform)
        if !userSpace {
            ctx.translateBy(x: bbox.minX, y: bbox.minY)
            ctx.scaleBy(x: bbox.width, y: bbox.height)
        }
        if let gt = attr("gradientTransform") ?? attr("gradienttransform") {
            ctx.concatenate(parseSVGTransform(gt))
        }
        let options: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        let tag = def.tagName?.lowercased() ?? ""
        if tag == "lineargradient" {
            let p0 = CGPoint(x: number(attr("x1"), 0), y: number(attr("y1"), 0))
            let p1 = CGPoint(x: number(attr("x2"), 1), y: number(attr("y2"), 0))
            ctx.drawLinearGradient(gradient, start: p0, end: p1, options: options)
        } else {
            let c = CGPoint(x: number(attr("cx"), 0.5), y: number(attr("cy"), 0.5))
            let r = number(attr("r"), 0.5)
            let f = CGPoint(x: number(attr("fx"), c.x), y: number(attr("fy"), c.y))
            let fr = number(attr("fr"), 0)
            ctx.drawRadialGradient(gradient, startCenter: f, startRadius: fr, endCenter: c, endRadius: r, options: options)
        }
        if gradientsDebug {
            print("[SVGImageGradients] \(tag) #\(def.attributes["id"] ?? "") stops=\(colors.count) userSpace=\(userSpace)")
        }
        return true
    }

    /// The element with `id` in the SVG document holding `node` (resources are small: a walk from the root).
    private static func element(withID id: String, near node: HNode) -> HNode? {
        var root = node
        var hops = 0
        while let p = root.parent, p.nodeType == .element, hops < 256 { root = p; hops += 1 }
        var stack = [root]
        var seen = 0
        while let n = stack.popLast(), seen < 20_000 {
            seen += 1
            if n.attributes["id"] == id { return n }
            stack.append(contentsOf: n.flatTreeChildren.filter { $0.nodeType == .element })
        }
        return nil
    }
}
