import Foundation
import CoreGraphics
#if canImport(UIKit)
import UIKit
import SwiftUI
#endif

// MARK: - SVG Path Data Scanner

/// Efficient character-by-character parser for SVG path data strings.
final class SVGPathScanner {
    private let chars: [Character]
    private var index: Int = 0
    private(set) var pointsConsumedForCurrentCommand: Int = 0

    init(_ string: String) {
        self.chars = Array(string)
    }

    func nextCommand() -> Character? {
        skipWhitespaceAndCommas()
        pointsConsumedForCurrentCommand = 0
        while index < chars.count {
            let c = chars[index]
            if c.isLetter {
                index += 1
                return c
            }
            // If we encounter a number or sign without a command, it's an implicit repeat
            if c == "-" || c == "+" || c == "." || c.isNumber {
                return nil
            }
            index += 1
        }
        return nil
    }

    func nextNumber() -> Double? {
        skipWhitespaceAndCommas()
        guard index < chars.count else { return nil }

        // Don't consume if we hit a new command letter (except 'e'/'E' for exponents)
        let c = chars[index]
        if c.isLetter && c != "e" && c != "E" { return nil }

        var numStr = ""
        var hasDecimal = false
        var hasExponent = false

        // Sign
        if index < chars.count && (chars[index] == "-" || chars[index] == "+") {
            numStr.append(chars[index])
            index += 1
        }

        while index < chars.count {
            let ch = chars[index]
            if ch.isNumber {
                numStr.append(ch)
                index += 1
            } else if ch == "." && !hasDecimal && !hasExponent {
                hasDecimal = true
                numStr.append(ch)
                index += 1
            } else if (ch == "e" || ch == "E") && !hasExponent && !numStr.isEmpty {
                hasExponent = true
                numStr.append(ch)
                index += 1
                // Exponent sign
                if index < chars.count && (chars[index] == "-" || chars[index] == "+") {
                    numStr.append(chars[index])
                    index += 1
                }
            } else {
                break
            }
        }

        return Double(numStr)
    }

    func nextPoint() -> CGPoint? {
        guard let x = nextNumber(), let y = nextNumber() else { return nil }
        pointsConsumedForCurrentCommand += 1
        return CGPoint(x: x, y: y)
    }

    struct ArcParams {
        let rx: Double
        let ry: Double
        let xRotation: Double
        let largeArc: Bool
        let sweep: Bool
        let end: CGPoint
    }

    func nextArcParams() -> ArcParams? {
        guard let rx = nextNumber(),
              let ry = nextNumber(),
              let xRot = nextNumber() else { return nil }

        // large-arc-flag and sweep-flag can be 0/1 with no separator
        skipWhitespaceAndCommas()
        guard let largeArcVal = nextFlag(),
              let sweepVal = nextFlag(),
              let end = nextPoint() else { return nil }

        return ArcParams(
            rx: rx,
            ry: ry,
            xRotation: xRot,
            largeArc: largeArcVal,
            sweep: sweepVal,
            end: end
        )
    }

    private func nextFlag() -> Bool? {
        skipWhitespaceAndCommas()
        guard index < chars.count else { return nil }
        let c = chars[index]
        if c == "0" || c == "1" {
            index += 1
            return c == "1"
        }
        return nil
    }

    private func skipWhitespaceAndCommas() {
        while index < chars.count {
            let c = chars[index]
            if c == " " || c == "\t" || c == "\n" || c == "\r" || c == "," {
                index += 1
            } else {
                break
            }
        }
    }
}

// MARK: - SVG Path Parsing

/// Parses an SVG path data string (`d` attribute) into a CGPath.
/// Supports all SVG path commands: M, L, H, V, C, S, Q, T, A, Z (absolute and relative).
func parseSVGPathD(_ d: String) -> CGPath {
    let path = CGMutablePath()
    let scanner = SVGPathScanner(d)

    var currentPoint = CGPoint.zero
    var subpathStart = CGPoint.zero
    var lastControl = CGPoint.zero

    while let cmd = scanner.nextCommand() {
        let isRelative = cmd.isLowercase
        let absCmd = Character(cmd.uppercased())

        switch absCmd {
        case "M":
            while let pt = scanner.nextPoint() {
                let p = isRelative ? CGPoint(x: currentPoint.x + pt.x, y: currentPoint.y + pt.y) : pt
                if path.isEmpty || scanner.pointsConsumedForCurrentCommand == 1 {
                    path.move(to: p)
                    subpathStart = p
                } else {
                    path.addLine(to: p)
                }
                currentPoint = p
            }

        case "L":
            while let pt = scanner.nextPoint() {
                let p = isRelative ? CGPoint(x: currentPoint.x + pt.x, y: currentPoint.y + pt.y) : pt
                path.addLine(to: p)
                currentPoint = p
            }

        case "H":
            while let val = scanner.nextNumber() {
                let x = isRelative ? currentPoint.x + CGFloat(val) : CGFloat(val)
                let p = CGPoint(x: x, y: currentPoint.y)
                path.addLine(to: p)
                currentPoint = p
            }

        case "V":
            while let val = scanner.nextNumber() {
                let y = isRelative ? currentPoint.y + CGFloat(val) : CGFloat(val)
                let p = CGPoint(x: currentPoint.x, y: y)
                path.addLine(to: p)
                currentPoint = p
            }

        case "C":
            while let c1 = scanner.nextPoint(),
                  let c2 = scanner.nextPoint(),
                  let end = scanner.nextPoint() {
                let p1 = isRelative ? CGPoint(x: currentPoint.x + c1.x, y: currentPoint.y + c1.y) : c1
                let p2 = isRelative ? CGPoint(x: currentPoint.x + c2.x, y: currentPoint.y + c2.y) : c2
                let pe = isRelative ? CGPoint(x: currentPoint.x + end.x, y: currentPoint.y + end.y) : end
                path.addCurve(to: pe, control1: p1, control2: p2)
                lastControl = p2
                currentPoint = pe
            }

        case "S":
            while let c2 = scanner.nextPoint(),
                  let end = scanner.nextPoint() {
                // Reflect last control point
                let c1 = CGPoint(
                    x: 2 * currentPoint.x - lastControl.x,
                    y: 2 * currentPoint.y - lastControl.y
                )
                let p2 = isRelative ? CGPoint(x: currentPoint.x + c2.x, y: currentPoint.y + c2.y) : c2
                let pe = isRelative ? CGPoint(x: currentPoint.x + end.x, y: currentPoint.y + end.y) : end
                path.addCurve(to: pe, control1: c1, control2: p2)
                lastControl = p2
                currentPoint = pe
            }

        case "Q":
            while let ctrl = scanner.nextPoint(),
                  let end = scanner.nextPoint() {
                let pc = isRelative ? CGPoint(x: currentPoint.x + ctrl.x, y: currentPoint.y + ctrl.y) : ctrl
                let pe = isRelative ? CGPoint(x: currentPoint.x + end.x, y: currentPoint.y + end.y) : end
                path.addQuadCurve(to: pe, control: pc)
                lastControl = pc
                currentPoint = pe
            }

        case "T":
            while let end = scanner.nextPoint() {
                let ctrl = CGPoint(
                    x: 2 * currentPoint.x - lastControl.x,
                    y: 2 * currentPoint.y - lastControl.y
                )
                let pe = isRelative ? CGPoint(x: currentPoint.x + end.x, y: currentPoint.y + end.y) : end
                path.addQuadCurve(to: pe, control: ctrl)
                lastControl = ctrl
                currentPoint = pe
            }

        case "A":
            while let arcParams = scanner.nextArcParams() {
                let endPoint = isRelative
                    ? CGPoint(x: currentPoint.x + arcParams.end.x, y: currentPoint.y + arcParams.end.y)
                    : arcParams.end
                addSVGArc(
                    to: path,
                    from: currentPoint,
                    to: endPoint,
                    rx: CGFloat(arcParams.rx),
                    ry: CGFloat(arcParams.ry),
                    xRotation: CGFloat(arcParams.xRotation),
                    largeArc: arcParams.largeArc,
                    sweep: arcParams.sweep
                )
                currentPoint = endPoint
            }

        case "Z":
            path.closeSubpath()
            currentPoint = subpathStart

        default:
            break
        }

        if absCmd != "C" && absCmd != "S" && absCmd != "Q" && absCmd != "T" {
            lastControl = currentPoint
        }
    }

    return path
}

/// Converts an SVG arc command to CoreGraphics Bézier curves.
private func addSVGArc(
    to path: CGMutablePath,
    from p1: CGPoint,
    to p2: CGPoint,
    rx inputRx: CGFloat,
    ry inputRy: CGFloat,
    xRotation: CGFloat,
    largeArc: Bool,
    sweep: Bool
) {
    guard p1 != p2 else { return }
    var rx = abs(inputRx)
    var ry = abs(inputRy)
    guard rx > 0, ry > 0 else {
        path.addLine(to: p2)
        return
    }

    let phi = xRotation * .pi / 180
    let cosPhi = cos(phi)
    let sinPhi = sin(phi)

    let dx = (p1.x - p2.x) / 2
    let dy = (p1.y - p2.y) / 2
    let x1p = cosPhi * dx + sinPhi * dy
    let y1p = -sinPhi * dx + cosPhi * dy

    // Scale radii if needed
    let x1p2 = x1p * x1p
    let y1p2 = y1p * y1p
    var rx2 = rx * rx
    var ry2 = ry * ry
    let lambda = x1p2 / rx2 + y1p2 / ry2
    if lambda > 1 {
        let s = sqrt(lambda)
        rx *= s
        ry *= s
        rx2 = rx * rx
        ry2 = ry * ry
    }

    var sq = (rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2) / (rx2 * y1p2 + ry2 * x1p2)
    if sq < 0 { sq = 0 }
    var root = sqrt(sq)
    if largeArc == sweep { root = -root }

    let cxp = root * rx * y1p / ry
    let cyp = -root * ry * x1p / rx

    let cx = cosPhi * cxp - sinPhi * cyp + (p1.x + p2.x) / 2
    let cy = sinPhi * cxp + cosPhi * cyp + (p1.y + p2.y) / 2

    func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
        let dot = ux * vx + uy * vy
        let len = sqrt(ux * ux + uy * uy) * sqrt(vx * vx + vy * vy)
        var a = acos(max(-1, min(1, dot / len)))
        if ux * vy - uy * vx < 0 { a = -a }
        return a
    }

    let theta1 = angle(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry)
    var dTheta = angle((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)

    if !sweep && dTheta > 0 { dTheta -= 2 * .pi }
    if sweep && dTheta < 0 { dTheta += 2 * .pi }

    // Approximate the arc with cubic Bézier segments
    let segments = max(1, Int(ceil(abs(dTheta) / (.pi / 2))))
    let segAngle = dTheta / CGFloat(segments)

    for i in 0..<segments {
        let t1 = theta1 + CGFloat(i) * segAngle
        let t2 = t1 + segAngle

        let alpha = sin(segAngle) * (sqrt(4 + 3 * pow(tan(segAngle / 2), 2)) - 1) / 3

        let cos1 = cos(t1), sin1 = sin(t1)
        let cos2 = cos(t2), sin2 = sin(t2)

        let ep1x = cosPhi * rx * cos1 - sinPhi * ry * sin1 + cx
        let ep1y = sinPhi * rx * cos1 + cosPhi * ry * sin1 + cy
        let ep2x = cosPhi * rx * cos2 - sinPhi * ry * sin2 + cx
        let ep2y = sinPhi * rx * cos2 + cosPhi * ry * sin2 + cy

        let d1x = -cosPhi * rx * sin1 - sinPhi * ry * cos1
        let d1y = -sinPhi * rx * sin1 + cosPhi * ry * cos1
        let d2x = -cosPhi * rx * sin2 - sinPhi * ry * cos2
        let d2y = -sinPhi * rx * sin2 + cosPhi * ry * cos2

        if i == 0 {
            path.addLine(to: CGPoint(x: ep1x, y: ep1y))
        }
        path.addCurve(
            to: CGPoint(x: ep2x, y: ep2y),
            control1: CGPoint(x: ep1x + alpha * d1x, y: ep1y + alpha * d1y),
            control2: CGPoint(x: ep2x - alpha * d2x, y: ep2y - alpha * d2y)
        )
    }
}

// MARK: - SVG Transform Parsing

/// Parses an SVG `transform` attribute string into a CGAffineTransform.
/// Supports: translate, scale, rotate, skewX, skewY, matrix.
func parseSVGTransform(_ raw: String) -> CGAffineTransform {
    var result = CGAffineTransform.identity
    let pattern = #"(\w+)\s*\(([^)]+)\)"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return result }
    let nsRange = NSRange(raw.startIndex..., in: raw)
    let matches = regex.matches(in: raw, range: nsRange)

    for match in matches {
        guard let fnRange = Range(match.range(at: 1), in: raw),
              let argsRange = Range(match.range(at: 2), in: raw) else { continue }
        let fn = String(raw[fnRange]).lowercased()
        let args = raw[argsRange].split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap { Double($0) }

        switch fn {
        case "translate":
            let tx = args.count > 0 ? CGFloat(args[0]) : 0
            let ty = args.count > 1 ? CGFloat(args[1]) : 0
            result = result.translatedBy(x: tx, y: ty)
        case "scale":
            let sx = args.count > 0 ? CGFloat(args[0]) : 1
            let sy = args.count > 1 ? CGFloat(args[1]) : sx
            result = result.scaledBy(x: sx, y: sy)
        case "rotate":
            if let deg = args.first {
                let rad = CGFloat(deg) * .pi / 180
                if args.count == 3 {
                    let cx = CGFloat(args[1])
                    let cy = CGFloat(args[2])
                    result = result.translatedBy(x: cx, y: cy).rotated(by: rad).translatedBy(x: -cx, y: -cy)
                } else {
                    result = result.rotated(by: rad)
                }
            }
        case "skewx":
            if let deg = args.first {
                let rad = CGFloat(deg) * .pi / 180
                result = CGAffineTransform(a: 1, b: 0, c: tan(rad), d: 1, tx: 0, ty: 0).concatenating(result)
            }
        case "skewy":
            if let deg = args.first {
                let rad = CGFloat(deg) * .pi / 180
                result = CGAffineTransform(a: 1, b: tan(rad), c: 0, d: 1, tx: 0, ty: 0).concatenating(result)
            }
        case "matrix":
            if args.count == 6 {
                let m = CGAffineTransform(a: CGFloat(args[0]), b: CGFloat(args[1]), c: CGFloat(args[2]), d: CGFloat(args[3]), tx: CGFloat(args[4]), ty: CGFloat(args[5]))
                result = m.concatenating(result)
            }
        default:
            break
        }
    }
    return result
}

// MARK: - SVG Color Parsing

/// Parses an SVG color string to CGColor. Platform-independent (no UIKit/AppKit).
/// Supports hex (#RGB, #RRGGBB, #RRGGBBAA), rgb(), rgba(), named colors, and "currentColor".
/// - Parameters:
///   - raw: The color string to parse.
///   - currentColor: The color to return for "currentColor" keyword. Defaults to black.
/// - Returns: A CGColor, or nil for "none"/"transparent" or unrecognised values.
func svgColorFromString(_ raw: String?, currentColor: CGColor? = nil) -> CGColor? {
    guard let raw else { return nil }
    let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
    if s == "none" || s == "transparent" { return nil }
    if s == "currentcolor" {
        return currentColor ?? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    }

    // Hex
    if s.hasPrefix("#") {
        let hex = String(s.dropFirst())
        var rgb: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&rgb)
        if hex.count == 3 {
            let r = CGFloat((rgb >> 8) & 0xF) / 15.0
            let g = CGFloat((rgb >> 4) & 0xF) / 15.0
            let b = CGFloat(rgb & 0xF) / 15.0
            return CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
        } else if hex.count == 6 {
            let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
            let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
            let b = CGFloat(rgb & 0xFF) / 255.0
            return CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
        } else if hex.count == 8 {
            let r = CGFloat((rgb >> 24) & 0xFF) / 255.0
            let g = CGFloat((rgb >> 16) & 0xFF) / 255.0
            let b = CGFloat((rgb >> 8) & 0xFF) / 255.0
            let a = CGFloat(rgb & 0xFF) / 255.0
            return CGColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
    }

    // rgb() / rgba()
    if s.hasPrefix("rgb") {
        let inner = s.replacingOccurrences(of: "rgba(", with: "")
            .replacingOccurrences(of: "rgb(", with: "")
            .replacingOccurrences(of: ")", with: "")
        let parts = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count >= 3,
           let r = Double(parts[0]), let g = Double(parts[1]), let b = Double(parts[2]) {
            let a = parts.count >= 4 ? (Double(parts[3]) ?? 1.0) : 1.0
            return CGColor(srgbRed: CGFloat(r / 255), green: CGFloat(g / 255), blue: CGFloat(b / 255), alpha: CGFloat(a))
        }
    }

    // Named colors (static CGColor values — no UIKit dependency)
    switch s {
    case "black":   return CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    case "white":   return CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    case "red":     return CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
    case "green":   return CGColor(srgbRed: 0, green: 0.5, blue: 0, alpha: 1)
    case "blue":    return CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
    case "yellow":  return CGColor(srgbRed: 1, green: 1, blue: 0, alpha: 1)
    case "orange":  return CGColor(srgbRed: 1, green: 0.647, blue: 0, alpha: 1)
    case "purple":  return CGColor(srgbRed: 0.5, green: 0, blue: 0.5, alpha: 1)
    case "gray", "grey": return CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)
    default: break
    }

    return nil
}

// MARK: - SVG Utility Parsers

/// Parses an SVG points attribute (e.g. for polyline/polygon) into an array of CGPoints.
func parseSVGPoints(_ raw: String?) -> [CGPoint]? {
    guard let raw else { return nil }
    let numbers = raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap { Double($0) }
    guard numbers.count >= 2 else { return nil }
    var points: [CGPoint] = []
    var i = 0
    while i + 1 < numbers.count {
        points.append(CGPoint(x: numbers[i], y: numbers[i + 1]))
        i += 2
    }
    return points
}

/// Parses an SVG numeric value string, stripping optional "px" suffix.
func parseSVGFloat(_ raw: String?) -> CGFloat? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasSuffix("px") {
        return CGFloat(Double(trimmed.dropLast(2)) ?? 0)
    }
    return Double(trimmed).map { CGFloat($0) }
}

/// Parses an SVG dimension attribute (width, height), handling "px" suffix and case.
func parseSVGDimension(_ raw: String?) -> CGFloat? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else { return nil }
    if trimmed.hasSuffix("px") {
        return CGFloat(Double(trimmed.dropLast(2)) ?? 0)
    }
    if let value = Double(trimmed) {
        return CGFloat(value)
    }
    return nil
}

/// Extracts a CSS property value from a node's inline `style` attribute.
func extractSVGStyleProperty(_ property: String, from node: HNode) -> String? {
    guard let styleAttr = node.attributes["style"] else { return nil }
    for part in styleAttr.split(separator: ";") {
        let trimmed = part.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix(property + ":") {
            let value = trimmed.dropFirst(property.count + 1).trimmingCharacters(in: .whitespaces)
            return value
        }
    }
    return nil
}

// MARK: - Root paint and inherited stroke attributes
//
// SVG 2 §13.2 / §13.5: `fill`, `stroke`, `stroke-linecap` and `stroke-linejoin` are inherited, and `none` is a
// value like any other. The three SVG painters (`UIKitRenderView.installSVGContent`, the HydraDOM builder's
// `paintSVG`, `SVGCoreGraphicsRenderer` for `<img src=*.svg>` / CSS images) read the root `<svg>`'s `fill` through
// `svgColorFromString`, which answers nil for `none`, so `fill="none"` fell through to black, and they ignored the
// root's `style="stroke: …"` and its line caps / joins. Every stroke icon set (Lucide, Feather, Tabler, Heroicons
// outline) drew as solid blobs: developer.mozilla.org's search / theme / sidebar icons, its breadcrumb chevrons.
// `HYDRADOM_SVG_ROOT_PAINT_LEGACY=1` = the old reading; `HYDRADOM_SVG_ROOT_PAINT_DEBUG=1` prints each root's resolved paint.
enum SVGRootPaint {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_SVG_ROOT_PAINT_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_SVG_ROOT_PAINT_DEBUG"] == "1"

    /// The root's own paint for `name` (`fill` / `stroke`): `.some(nil)` = `none`, `nil` = not declared here.
    /// The `style` attribute beats the presentation attribute (SVG 2 §6.6).
    static func declared(_ name: String, styleValue: String?, attribute: String?, currentColor: CGColor?) -> CGColor?? {
        for raw in [styleValue, attribute] {
            guard let raw else { continue }
            let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if s == "none" || s == "transparent" { return .some(nil) }
            if let c = svgColorFromString(raw, currentColor: currentColor) { return .some(c) }
        }
        return nil
    }

    /// `stroke-linecap` / `stroke-linejoin` of `node`, else of its nearest SVG ancestor that declares it (up to
    /// the nearest `<svg>`).
    static func inheritedAttribute(_ name: String, of node: HNode) -> String? {
        if let v = node.svgAttribute(name) ?? extractSVGStyleProperty(name, from: node) { return v }
        if legacy { return nil }
        var p = node.parent
        var hops = 0
        while let n = p, n.nodeType == .element, hops < 64 {
            if let v = n.svgAttribute(name) ?? extractSVGStyleProperty(name, from: n) { return v }
            if n.tagName?.lowercased() == "svg" { return nil }
            p = n.parent
            hops += 1
        }
        return nil
    }
}

// MARK: - CSS `stroke` / `stroke-width`
//
// SVG 2 §6.6 / §13.5: a CSS rule's `stroke` (`.icon path { stroke: purple }`) beats the presentation attribute and loses
// to the `style` attribute, and like `fill` it is inherited. `ResolvedStyle` had no stroke, so a class-set stroke drew
// nothing (or the attribute's colour). The cascade now keeps `stroke` / `stroke-width` (`ResolvedStyle.stroke`,
// `strokeCurrentColor`, `strokeWidthCSS`, own declarations only, like `fill`); the inline painters (HydraDOM builder,
// UIKit renderer) read them here. `HYDRADOM_SVG_CSS_STROKE_LEGACY=1` = ignored as before; `HYDRADOM_SVG_CSS_STROKE_DEBUG=1` logs.
nonisolated enum SVGCSSStroke {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_SVG_CSS_STROKE_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_SVG_CSS_STROKE_DEBUG"] == "1"

    /// The stroke `style` declares on its element (`.some(nil)` = `none`; nil = not declared there).
    static func declared(_ style: ResolvedStyle?, currentColor: CGColor?) -> CGColor?? {
        guard !legacy, let style else { return nil }
        if style.strokeCurrentColor { return .some(currentColor ?? CGColor(gray: 0, alpha: 1)) }
        guard let c = style.stroke else { return nil }
        let cg = UIColor(c).cgColor
        if cg.alpha == 0 { return .some(nil) }
        return .some(cg)
    }
}
