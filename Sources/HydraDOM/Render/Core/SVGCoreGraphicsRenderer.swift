import Foundation
import CoreGraphics
import CoreText

/// Renders an SVG HNode tree into a CGImage using Core Graphics.
/// No UIKit/AppKit/WebKit dependency — works on all Apple platforms including watchOS.
enum SVGCoreGraphicsRenderer {
    static let aspectLegacy = ProcessInfo.processInfo.environment["HYDRADOM_SVG_IMAGE_ASPECT_LEGACY"] == "1"

    /// Render the given `<svg>` HNode to a CGImage.
    /// - Parameters:
    ///   - svgNode: The `<svg>` HNode (with children).
    ///   - size: The output image size in points.
    ///   - scale: The display scale factor (e.g. 2.0 for Retina).
    ///   - fillColorOverride: Optional CSS fill color override (from ResolvedStyle.fill).
    /// - Returns: A rendered CGImage, or nil on failure.
    static func render(
        svgNode: HNode,
        size: CGSize,
        scale: CGFloat = 2.0,
        fillColorOverride: CGColor? = nil
    ) -> CGImage? {
        let pixelWidth = Int(size.width * scale)
        let pixelHeight = Int(size.height * scale)
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        // Scale for Retina
        ctx.scaleBy(x: scale, y: scale)

        // CGContext has origin at bottom-left; SVG has origin at top-left. Flip.
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)

        // Parse viewBox
        let viewBox = parseViewBox(from: svgNode, fallbackSize: size)
        var scaleX = size.width / viewBox.width
        var scaleY = size.height / viewBox.height
        // `preserveAspectRatio` (SVG 2 §8.2, default `xMidYMid meet`): a view box drawn into a box of another ratio
        // is scaled uniformly and aligned, as the inline painters do (`UIKitRenderView.installSVGContent`). It was
        // stretched: a 2:1 icon in a square `<img>` / `background-size: contain` box drew squashed.
        // `HYDRADOM_SVG_IMAGE_ASPECT_LEGACY=1` = stretch.
        var alignX: CGFloat = 0, alignY: CGFloat = 0
        let par = (svgNode.attributes["preserveAspectRatio"] ?? svgNode.attributes["preserveaspectratio"] ?? "")
            .trimmingCharacters(in: .whitespaces)
        if !aspectLegacy, svgNode.attributes["viewBox"] ?? svgNode.attributes["viewbox"] != nil, !par.hasPrefix("none"),
           abs(scaleX - scaleY) > 0.0001 {
            let s = par.contains("slice") ? max(scaleX, scaleY) : min(scaleX, scaleY)
            scaleX = s; scaleY = s
            let freeX = size.width - viewBox.width * s, freeY = size.height - viewBox.height * s
            alignX = par.contains("xMin") ? 0 : (par.contains("xMax") ? freeX : freeX / 2)
            alignY = par.contains("YMin") ? 0 : (par.contains("YMax") ? freeY : freeY / 2)
        }
        let rootTransform = CGAffineTransform(translationX: alignX - viewBox.origin.x * scaleX,
                                              y: alignY - viewBox.origin.y * scaleY)
            .scaledBy(x: scaleX, y: scaleY)

        // Determine inherited fill
        let defaultBlack = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        var inheritedFill: CGColor? = fillColorOverride
            ?? svgColorFromString(svgNode.attributes["fill"])
            ?? defaultBlack

        var inheritedStroke = svgColorFromString(svgNode.attributes["stroke"])
        var inheritedStrokeWidth = parseSVGFloat(svgNode.attributes["stroke-width"]) ?? 1
        if !SVGRootPaint.legacy {
            // `fill="none"` on the root is none, not black; the root's `style` paint counts (SVGRootPaint).
            if fillColorOverride == nil,
               let own = SVGRootPaint.declared("fill", styleValue: extractSVGStyleProperty("fill", from: svgNode),
                                               attribute: svgNode.attributes["fill"], currentColor: nil) {
                inheritedFill = own
            }
            if let own = SVGRootPaint.declared("stroke", styleValue: extractSVGStyleProperty("stroke", from: svgNode),
                                               attribute: svgNode.attributes["stroke"], currentColor: nil) {
                inheritedStroke = own
            }
            if svgNode.attributes["stroke-width"] == nil,
               let w = parseSVGFloat(extractSVGStyleProperty("stroke-width", from: svgNode)) {
                inheritedStrokeWidth = w
            }
            if SVGRootPaint.debug {
                print("[SVGRootPaint] image fill=\(inheritedFill.map { "\($0.components ?? [])" } ?? "none") stroke=\(inheritedStroke.map { "\($0.components ?? [])" } ?? "none")")
            }
        }

        // Render children
        for child in svgNode.flatTreeChildren where child.nodeType == .element {
            renderSVGElement(
                child,
                into: ctx,
                transform: rootTransform,
                inheritedFill: inheritedFill,
                inheritedStroke: inheritedStroke,
                inheritedStrokeWidth: inheritedStrokeWidth
            )
        }

        return ctx.makeImage()
    }

    // MARK: - Recursive Element Rendering

    private static func renderSVGElement(
        _ node: HNode,
        into ctx: CGContext,
        transform: CGAffineTransform,
        inheritedFill: CGColor?,
        inheritedStroke: CGColor?,
        inheritedStrokeWidth: CGFloat
    ) {
        guard let tag = node.tagName else { return }

        // Apply element-level transform
        var localTransform = transform
        if let transformAttr = node.attributes["transform"] {
            let parsed = parseSVGTransform(transformAttr)
            localTransform = parsed.concatenating(localTransform)
        }

        // Resolve fill/stroke for this element (same cascade as UIKitNodeRenderer)
        let fillAttr = node.attributes["fill"]
        let strokeAttr = node.attributes["stroke"]
        let strokeWidthAttr = parseSVGFloat(node.attributes["stroke-width"])

        let currentFill: CGColor? = {
            if fillAttr == "none" || fillAttr == "transparent" { return nil }
            if let f = fillAttr, let c = svgColorFromString(f) { return c }
            return inheritedFill
        }()

        let currentStroke: CGColor? = {
            if strokeAttr == "none" || strokeAttr == "transparent" { return nil }
            if let s = strokeAttr, let c = svgColorFromString(s) { return c }
            return inheritedStroke
        }()

        let currentStrokeWidth = strokeWidthAttr ?? inheritedStrokeWidth

        // Check style attribute for fill/stroke overrides
        let styleFill = extractSVGStyleProperty("fill", from: node)
        let styleStroke = extractSVGStyleProperty("stroke", from: node)
        let effectiveFill: CGColor? = {
            if let sf = styleFill {
                if sf == "none" || sf == "transparent" { return nil }
                return svgColorFromString(sf) ?? currentFill
            }
            return currentFill
        }()
        let effectiveStroke: CGColor? = {
            if let ss = styleStroke {
                if ss == "none" || ss == "transparent" { return nil }
                return svgColorFromString(ss) ?? currentStroke
            }
            return currentStroke
        }()

        let opacity = parseSVGFloat(node.attributes["opacity"]) ?? 1.0
        let fillOpacity = parseSVGFloat(node.attributes["fill-opacity"]) ?? 1.0

        switch tag {
        case "g", "svg":
            for child in node.flatTreeChildren where child.nodeType == .element {
                renderSVGElement(child, into: ctx, transform: localTransform,
                    inheritedFill: effectiveFill, inheritedStroke: effectiveStroke,
                    inheritedStrokeWidth: currentStrokeWidth)
            }

        case "path":
            if let d = node.attributes["d"] {
                let path = parseSVGPathD(d)
                drawPath(path, in: ctx, transform: localTransform, fill: effectiveFill,
                    stroke: effectiveStroke, strokeWidth: currentStrokeWidth,
                    opacity: opacity, fillOpacity: fillOpacity, node: node)
            }

        case "rect":
            let x = parseSVGFloat(node.attributes["x"]) ?? 0
            let y = parseSVGFloat(node.attributes["y"]) ?? 0
            let w = parseSVGFloat(node.attributes["width"]) ?? 0
            let h = parseSVGFloat(node.attributes["height"]) ?? 0
            let rx = parseSVGFloat(node.attributes["rx"]) ?? 0
            let ry = parseSVGFloat(node.attributes["ry"]) ?? rx
            let rect = CGRect(x: x, y: y, width: w, height: h)
            let path: CGPath
            if rx > 0 || ry > 0 {
                path = CGPath(roundedRect: rect, cornerWidth: rx, cornerHeight: ry, transform: nil)
            } else {
                path = CGPath(rect: rect, transform: nil)
            }
            drawPath(path, in: ctx, transform: localTransform, fill: effectiveFill,
                stroke: effectiveStroke, strokeWidth: currentStrokeWidth,
                opacity: opacity, fillOpacity: fillOpacity, node: node)

        case "circle":
            let cx = parseSVGFloat(node.attributes["cx"]) ?? 0
            let cy = parseSVGFloat(node.attributes["cy"]) ?? 0
            let r = parseSVGFloat(node.attributes["r"]) ?? 0
            let rect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
            let path = CGPath(ellipseIn: rect, transform: nil)
            drawPath(path, in: ctx, transform: localTransform, fill: effectiveFill,
                stroke: effectiveStroke, strokeWidth: currentStrokeWidth,
                opacity: opacity, fillOpacity: fillOpacity, node: node)

        case "ellipse":
            let cx = parseSVGFloat(node.attributes["cx"]) ?? 0
            let cy = parseSVGFloat(node.attributes["cy"]) ?? 0
            let rx = parseSVGFloat(node.attributes["rx"]) ?? 0
            let ry = parseSVGFloat(node.attributes["ry"]) ?? 0
            let rect = CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2)
            let path = CGPath(ellipseIn: rect, transform: nil)
            drawPath(path, in: ctx, transform: localTransform, fill: effectiveFill,
                stroke: effectiveStroke, strokeWidth: currentStrokeWidth,
                opacity: opacity, fillOpacity: fillOpacity, node: node)

        case "line":
            let x1 = parseSVGFloat(node.attributes["x1"]) ?? 0
            let y1 = parseSVGFloat(node.attributes["y1"]) ?? 0
            let x2 = parseSVGFloat(node.attributes["x2"]) ?? 0
            let y2 = parseSVGFloat(node.attributes["y2"]) ?? 0
            let path = CGMutablePath()
            path.move(to: CGPoint(x: x1, y: y1))
            path.addLine(to: CGPoint(x: x2, y: y2))
            drawPath(path, in: ctx, transform: localTransform, fill: nil,
                stroke: effectiveStroke ?? effectiveFill, strokeWidth: currentStrokeWidth,
                opacity: opacity, fillOpacity: fillOpacity, node: node)

        case "polyline":
            if let points = parseSVGPoints(node.attributes["points"]) {
                let path = CGMutablePath()
                for (i, pt) in points.enumerated() {
                    if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                }
                let polyFill = fillAttr == nil ? nil : effectiveFill
                drawPath(path, in: ctx, transform: localTransform, fill: polyFill,
                    stroke: effectiveStroke ?? effectiveFill, strokeWidth: currentStrokeWidth,
                    opacity: opacity, fillOpacity: fillOpacity, node: node)
            }

        case "polygon":
            if let points = parseSVGPoints(node.attributes["points"]) {
                let path = CGMutablePath()
                for (i, pt) in points.enumerated() {
                    if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                }
                path.closeSubpath()
                drawPath(path, in: ctx, transform: localTransform, fill: effectiveFill,
                    stroke: effectiveStroke, strokeWidth: currentStrokeWidth,
                    opacity: opacity, fillOpacity: fillOpacity, node: node)
            }

        case "text":
            drawText(node, in: ctx, transform: localTransform, fill: effectiveFill, opacity: opacity)

        // The spec parser applies the foreign-content tag-name case-fixup table,
        // so these arrive camel-cased (`clipPath`, `linearGradient`, …). The
        // lowercase spellings stay matched for DOM built by other paths — missing
        // them sent a clip path to `default:`, which painted its geometry as if it
        // were ordinary artwork.
        case "defs", "clipPath", "clippath", "mask",
             "linearGradient", "lineargradient", "radialGradient", "radialgradient",
             "pattern", "symbol", "use", "title", "desc", "metadata",
             "style", "script", "foreignObject", "foreignobject":
            break

        default:
            // Unknown SVG element — try rendering children
            for child in node.flatTreeChildren where child.nodeType == .element {
                renderSVGElement(child, into: ctx, transform: localTransform,
                    inheritedFill: effectiveFill, inheritedStroke: effectiveStroke,
                    inheritedStrokeWidth: currentStrokeWidth)
            }
        }
    }

    // MARK: - Drawing Helpers

    /// Draw a CGPath with fill and stroke into a CGContext.
    private static func drawPath(
        _ path: CGPath,
        in ctx: CGContext,
        transform: CGAffineTransform,
        fill: CGColor?,
        stroke: CGColor?,
        strokeWidth: CGFloat,
        opacity: CGFloat,
        fillOpacity: CGFloat,
        node: HNode
    ) {
        // Paint server: `fill="url(#gradient)"` (SVGImageGradients.swift).
        let gradient = fillGradient(for: node)
        guard fill != nil || stroke != nil || gradient != nil else { return }

        ctx.saveGState()
        ctx.setAlpha(opacity)

        var t = transform
        guard let transformedPath = path.copy(using: &t) else {
            ctx.restoreGState()
            return
        }
        let fillRule: CGPathFillRule = (node.attributes["fill-rule"] == "evenodd") ? .evenOdd : .winding

        // Fill
        if let gradient, drawGradientFill(gradient, path: path, transform: transform, in: ctx,
                                          fillRule: fillRule, opacity: fillOpacity) {
            // drawn
        } else if let fill {
            let fillColor = fillOpacity < 1.0 ? (fill.copy(alpha: fillOpacity) ?? fill) : fill
            ctx.addPath(transformedPath)
            ctx.setFillColor(fillColor)
            ctx.fillPath(using: fillRule)
        }

        // Stroke
        if let stroke {
            ctx.addPath(transformedPath)
            ctx.setStrokeColor(stroke)
            ctx.setLineWidth(strokeWidth)

            if let linecap = SVGRootPaint.inheritedAttribute("stroke-linecap", of: node) {
                switch linecap {
                case "round": ctx.setLineCap(.round)
                case "square": ctx.setLineCap(.square)
                default: ctx.setLineCap(.butt)
                }
            }
            if let linejoin = SVGRootPaint.inheritedAttribute("stroke-linejoin", of: node) {
                switch linejoin {
                case "round": ctx.setLineJoin(.round)
                case "bevel": ctx.setLineJoin(.bevel)
                default: ctx.setLineJoin(.miter)
                }
            }

            ctx.strokePath()
        }

        ctx.restoreGState()
    }

    /// Draw SVG `<text>` using CoreText (no UIFont dependency).
    private static func drawText(
        _ node: HNode,
        in ctx: CGContext,
        transform: CGAffineTransform,
        fill: CGColor?,
        opacity: CGFloat
    ) {
        let x = parseSVGFloat(node.attributes["x"]) ?? 0
        let y = parseSVGFloat(node.attributes["y"]) ?? 0
        let fontSize = parseSVGFloat(node.attributes["font-size"])
            ?? parseSVGFloat(extractSVGStyleProperty("font-size", from: node))
            ?? 16
        let textContent = node.textDescendants.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !textContent.isEmpty else { return }

        let defaultBlack = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)

        ctx.saveGState()
        ctx.setAlpha(opacity)
        ctx.concatenate(transform)

        // Use CoreText for platform-independent text rendering
        let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: fill ?? defaultBlack
        ]
        let attrString = CFAttributedStringCreate(nil, textContent as CFString, attributes as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrString)

        // SVG text baseline is at (x, y). We're in a flipped coordinate system,
        // so we need to flip text locally to render right-side-up.
        ctx.saveGState()
        ctx.translateBy(x: x, y: y)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()

        ctx.restoreGState()
    }

    // MARK: - Helpers

    /// Camel-cased `viewBox` is what the spec parser's foreign-content case-fixup
    /// table produces; the lowercase fallback is kept for DOM built by other paths.
    private static func parseViewBox(from node: HNode, fallbackSize: CGSize) -> CGRect {
        if let viewBox = node.attributes["viewBox"] ?? node.attributes["viewbox"] {
            let parts = viewBox.split(separator: " ").flatMap { $0.split(separator: ",") }.compactMap { Double($0) }
            if parts.count == 4 {
                return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
            }
        }
        return CGRect(origin: .zero, size: fallbackSize)
    }
}
