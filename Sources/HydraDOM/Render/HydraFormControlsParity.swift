import Foundation
import CoreGraphics
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Form controls Mobile Safari paints that the Hydra painter left blank
//
// The browser app's UIKit renderer draws `range`, `color`, `file` and the date/time types as plain text fields
// (`renderInput` → `renderTextField`) and the Hydra builder drew nothing for range / color / file, the raw ISO value
// for the date types and no edge for `<textarea>`. The layout already sizes each control as WebKit does
// (`formControlIntrinsicContentSize`: range 129x16, color 28x28, file 38 x "0"); this file is the paint, measured off
// Mobile Safari on the iPhone Air simulator (iOS 26.2, 3x):
//  * range: a 4 pt track centred in the box, accent-filled up to the thumb, rgb(228,228,229) after it; a white
//    24x16 capsule thumb with a faint edge and shadow. Value default = midpoint, clamped to min / max.
//  * color: a 3 pt hue ring (conic, hue = 75° − angle clockwise from the top, full saturation), a 2 pt white gap
//    and an 18 pt swatch of the value (default #000000) in the 28 pt circle.
//  * file: a "Choose File" / "Choose Files" pill (the control fill rgb(233,233,234)) and "no file selected" /
//    "no files selected" (or the chosen names / "N files") after it.
//  * date, time, month, week, datetime-local: the value formatted for the locale — "Dec 26, 2026", "9:30 AM",
//    "December 2026", "Week 52, 2026", "Dec 26, 2026 at 9:30 AM" — in the existing pill; empty stays empty.
//  * textarea: the text field's 0.5 pt rounded edge (`ThemedFieldChromeView`, which the browser app's `renderTextarea`
//  adds). `HYDRADOM_FORM_CONTROLS_PAINT_LEGACY=1` = paint as before. `HYDRADOM_FORM_CONTROLS_DEBUG=1` logs `[FormControls]` lines.
//  The native pickers these controls open on tap are in HydraFormControlPickers.swift.
nonisolated enum HydraFormControlsParity {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_FORM_CONTROLS_PAINT_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_FORM_CONTROLS_DEBUG"] == "1"

    static func log(_ s: @autoclosure () -> String) {
        if debug { print("[FormControls] \(s())") }
    }

    static let controlFill = UIColor(red: 233.0 / 255, green: 233.0 / 255, blue: 234.0 / 255, alpha: 1)

    // MARK: range

    static func number(_ node: HNode, _ name: String) -> Double? {
        node.attributes[name].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// The range's value as a fraction of min…max (HTML §4.10.5.1.13: default min 0, max 100, value the midpoint).
    static func rangeFraction(_ node: HNode) -> CGFloat {
        let lo = number(node, "min") ?? 0
        var hi = number(node, "max") ?? 100
        if hi < lo { hi = lo }
        guard hi > lo else { return 0 }
        var v = number(node, "value") ?? (lo + (hi - lo) / 2)
        v = min(max(v, lo), hi)
        if let step = number(node, "step"), step > 0 { v = min(hi, lo + ((v - lo) / step).rounded() * step) }
        return CGFloat((v - lo) / (hi - lo))
    }

    static func rangeItems(_ node: HNode, content: CGRect, accent: UIColor) -> [HydraVectorItem] {
        guard content.width > 0, content.height > 0 else { return [] }
        let f = rangeFraction(node)
        let thumbW: CGFloat = min(24, content.width), thumbH: CGFloat = min(16, max(content.height, 8))
        let trackH: CGFloat = 4
        let midY = content.midY
        let track = CGRect(x: content.minX, y: midY - trackH / 2, width: content.width, height: trackH)
        let cx = content.minX + thumbW / 2 + f * (content.width - thumbW)
        var items: [HydraVectorItem] = []
        var t = HydraVectorItem(path: HydraPath(CGPath(roundedRect: track, cornerWidth: trackH / 2, cornerHeight: trackH / 2, transform: nil)))
        t.fill = .color(HydraColor(FormControlTheme.track))
        items.append(t)
        let filled = CGRect(x: track.minX, y: track.minY, width: max(0, cx - track.minX), height: trackH)
        if filled.width > 0 {
            var b = HydraVectorItem(path: HydraPath(CGPath(roundedRect: filled, cornerWidth: min(trackH / 2, filled.width / 2),
                                                           cornerHeight: trackH / 2, transform: nil)))
            b.fill = .color(HydraColor(accent))
            items.append(b)
        }
        let thumb = CGRect(x: cx - thumbW / 2, y: midY - thumbH / 2, width: thumbW, height: thumbH)
        // Soft shadow under the capsule (two translucent rings), then the white capsule with a hairline edge.
        for (grow, alpha) in [(CGFloat(1.5), CGFloat(0.05)), (CGFloat(0.75), CGFloat(0.08))] {
            let r = thumb.insetBy(dx: -grow, dy: -grow).offsetBy(dx: 0, dy: 0.75)
            var s = HydraVectorItem(path: HydraPath(CGPath(roundedRect: r, cornerWidth: r.height / 2, cornerHeight: r.height / 2, transform: nil)))
            s.fill = .color(HydraColor(UIColor(white: 0, alpha: alpha)))
            items.append(s)
        }
        var th = HydraVectorItem(path: HydraPath(CGPath(roundedRect: thumb, cornerWidth: thumbH / 2, cornerHeight: thumbH / 2, transform: nil)))
        th.fill = .color(.white)
        th.stroke = .color(HydraColor(UIColor(white: 0, alpha: 0.06)))
        th.strokeWidth = 0.5
        items.append(th)
        return items
    }

    // MARK: color

    static func colorValue(_ node: HNode) -> CGColor {
        let raw = (node.attributes["value"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        // HTML: a valid simple colour (#rrggbb) or black.
        if raw.count == 7, raw.hasPrefix("#"), raw.dropFirst().allSatisfy({ $0.isHexDigit }),
           let c = svgColorFromString(raw) { return c }
        return CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    }

    static func colorItems(_ node: HNode, rect: CGRect) -> [HydraVectorItem] {
        let side = min(rect.width, rect.height)
        guard side > 0 else { return [] }
        let k = side / 28
        let c = CGPoint(x: rect.midX, y: rect.midY)
        func circle(_ r: CGFloat) -> CGPath { CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil) }
        let outer = side / 2, ringW = 3 * k, gap = 2 * k
        let ring = CGMutablePath()
        ring.addPath(circle(outer))
        ring.addPath(circle(outer - ringW))
        var stops: [HydraGradient.Stop] = []
        for i in 0...12 {
            let t = CGFloat(i) / 12
            var hue = (75 - 360 * t).truncatingRemainder(dividingBy: 360)
            if hue < 0 { hue += 360 }
            stops.append(.init(offset: Float(t), color: HydraColor(UIColor(hue: hue / 360, saturation: 1, brightness: 1, alpha: 1))))
        }
        var r = HydraVectorItem(path: HydraPath(ring))
        r.fill = .gradient(HydraGradient(kind: .conic, stops: stops, start: HydraPoint(c), startAngle: 0))
        r.fillEvenOdd = true
        var swatch = HydraVectorItem(path: HydraPath(circle(max(0, outer - ringW - gap))))
        swatch.fill = .color(HydraColor(cg: colorValue(node)))
        return [r, swatch]
    }

    // MARK: file

    /// Names chosen through the file picker (HydraFormControlPickers), by node id. Read by the builder off main.
    private static let fileLock = NSLock()
    nonisolated(unsafe) private static var chosenFiles: [UUID: [String]] = [:]

    static func setChosenFiles(_ names: [String], for node: HNode) {
        fileLock.lock(); chosenFiles[node.id] = names; fileLock.unlock()
    }

    static func fileLabels(_ node: HNode) -> (button: String, status: String) {
        let multiple = node.attributes["multiple"] != nil
        fileLock.lock(); let names = chosenFiles[node.id] ?? []; fileLock.unlock()
        let status: String
        switch names.count {
        case 0: status = multiple ? "no files selected" : "no file selected"
        case 1: status = names[0]
        default: status = "\(names.count) files"
        }
        return (multiple ? "Choose Files" : "Choose File", status)
    }

    static func filePill(_ rect: CGRect) -> HydraVectorItem {
        var p = HydraVectorItem(path: HydraPath(CGPath(roundedRect: rect, cornerWidth: rect.height / 2, cornerHeight: rect.height / 2, transform: nil)))
        p.fill = .color(HydraColor(controlFill))
        return p
    }

    // MARK: date / time

    private static let utc = TimeZone(secondsFromGMT: 0)!

    private static func formatter(_ configure: (DateFormatter) -> Void) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale.autoupdatingCurrent
        f.timeZone = utc
        configure(f)
        return f
    }

    private static func parse(_ s: String, _ format: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = utc
        f.dateFormat = format
        return f.date(from: s)
    }

    /// The value Mobile Safari shows in a date / time field (`LocalizedDateCache` formats), nil = show nothing.
    static func formattedDateValue(type: String, value raw: String) -> String? {
        let v = raw.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty else { return nil }
        switch type {
        case "date":
            guard let d = parse(v, "yyyy-MM-dd") else { return nil }
            return formatter { $0.dateStyle = .medium; $0.timeStyle = .none }.string(from: d)
        case "time":
            guard let d = parse(v, v.count > 5 ? (v.contains(".") ? "HH:mm:ss.SSS" : "HH:mm:ss") : "HH:mm") else { return nil }
            return formatter { $0.dateStyle = .none; $0.timeStyle = .short }.string(from: d)
        case "datetime-local":
            let t = v.replacingOccurrences(of: " ", with: "T")
            let fmt = t.count > 16 ? (t.contains(".") ? "yyyy-MM-dd'T'HH:mm:ss.SSS" : "yyyy-MM-dd'T'HH:mm:ss") : "yyyy-MM-dd'T'HH:mm"
            guard let d = parse(t, fmt) else { return nil }
            return formatter { $0.dateStyle = .medium; $0.timeStyle = .short; $0.doesRelativeDateFormatting = false }.string(from: d)
        case "month":
            guard let d = parse(v, "yyyy-MM") else { return nil }
            return formatter { $0.setLocalizedDateFormatFromTemplate("MMMMyyyy") }.string(from: d)
        case "week":
            let parts = v.uppercased().split(separator: "-")
            guard parts.count == 2, let y = Int(parts[0]), parts[1].hasPrefix("W"), let w = Int(parts[1].dropFirst()),
                  (1...53).contains(w) else { return nil }
            return "Week \(w), \(y)"
        default:
            return nil
        }
    }
}
