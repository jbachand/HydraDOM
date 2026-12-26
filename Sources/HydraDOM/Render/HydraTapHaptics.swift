#if canImport(UIKit) && !os(watchOS)
import Foundation
import UIKit

// MARK: - Tap haptics on stream pages (port of the browser app's TapHaptics, 2026-12-25)
//
// The browser app's model fires `TapHaptics.tapped` from `handleRendererTap`: a light impact the moment a tap on an
// actionable element is recognised (TapActionability.swift has the rules). A stream page's tree belongs to the page
// thread, so the answer here comes from the shown list's tap snapshot (parents and the per-element test, recorded off
// main by `HydraTapSnapshot.make`) and the list's resolved styles, never from the live tree. With no snapshot (legacy
// taps) it reads the tree as the browser app does. `HYDRADOM_TAP_HAPTICS=0` = off (as the browser app),
// `HYDRADOM_TAP_HAPTICS_DEBUG=1` → `[TapHaptic] …`, `HYDRADOM_TAP_HAPTICS_LEGACY=1` = no haptic on stream pages (old).
@MainActor
enum HydraTapHaptics {
    nonisolated static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_TAP_HAPTICS_LEGACY"] == "1"
        if on { print("[TapHaptic] stream pages give no tap haptic (HYDRADOM_TAP_HAPTICS_LEGACY=1)") }
        return on
    }()

    private static let generator: UIImpactFeedbackGenerator = {
        let g = UIImpactFeedbackGenerator(style: .light)
        g.prepare()
        return g
    }()

    static func tapped(_ node: HNode, href: String?, snapshot: HydraTapSnapshot?, styles: [UUID: ResolvedStyle]?) {
        guard TapActionability.enabled else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        let actionable: Bool
        if let snapshot, snapshot.entry(node) != nil {
            actionable = isActionable(node, href: href, snapshot: snapshot, styles: styles ?? [:])
        } else {
            actionable = TapActionability.isActionable(node, href: href, style: { styles?[$0] })
        }
        if actionable {
            generator.impactOccurred()
            generator.prepare()
        }
        if TapActionability.debug {
            let us = Int((CFAbsoluteTimeGetCurrent() - t0) * 1_000_000)
            print("[TapHaptic] stream tap actionable=\(actionable) snapshot=\(snapshot != nil) \(us) µs")
        }
    }

    /// `TapActionability.isActionable` over the snapshot.
    private static func isActionable(_ node: HNode, href: String?, snapshot: HydraTapSnapshot,
                                     styles: [UUID: ResolvedStyle]) -> Bool {
        if let href, !href.isEmpty { return true }
        var cur: HNode? = node
        while let c = cur, let e = snapshot.entry(c), !e.isElement || e.isPseudo { cur = e.parent }
        guard let target = cur, snapshot.entry(target)?.isElement == true else { return false }
        if let s = styles[target.id] {
            if s.pointerEvents == .none { return false }
            if s.cursor == .pointer { return true }
        }
        var hops = 0
        cur = target
        while let c = cur, let e = snapshot.entry(c), hops < 40 {
            if e.isDocument { return false }
            // <html> (parent is the document) and <body> (grandparent is) end the walk, as in the browser app.
            guard let p = e.parent, let pe = snapshot.entry(p), !pe.isDocument else { return false }
            if let g = pe.parent, snapshot.entry(g)?.isDocument == true { return false }
            if snapshot.actionable.contains(c.id) { return true }
            cur = e.parent
            hops += 1
        }
        return false
    }
}
#endif
