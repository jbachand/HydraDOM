import Foundation
import Synchronization

// MARK: - SVG animated values (the SMIL "animVal" layer)
//
// SVG Animations §2 / SVG 2 §4.6 "the animated value": an animation element sets
// the *presentation* value of its target attribute, never the DOM attribute —
// `getAttribute` keeps returning the base value, no MutationObserver record is
// queued, and no selector sees a change. WebKit keeps these values in the
// element's animated properties (SVGAnimatedProperty::animVal) and repaints the
// renderer on the next frame without a style recalc.
//
// Here the JS SMIL timeline (`ScriptEngine.interactionPolyfill` section 13) writes each frame's value through the
// native `__rnAnim(el, name, value)`, which lands in this store. Everything that renders SVG from attributes reads
// through `HNode.svgAttribute(_:)` — the painter (`UIKitNodeRenderer` addSVGLayers / installSVGContent / svgHitTarget),
// the geometry pass (`CSSLayoutEngine.placeSVGContent`) and `getBBox`/`getCTM` (`SVGGeometry`) — so the animated value
// wins there, and only there.
//
// Thread safety: written on the main thread, read on the main thread and on the
// layout thread (the geometry pass runs there), so every access takes the lock.
// `isEmpty` is a lock-free fast path for the common "nothing animates" case.
nonisolated final class SVGAnimatedValues: @unchecked Sendable {
    static let shared = SVGAnimatedValues()

    private let lock = NSLock()
    /// node id → lowercased attribute name → animated value.
    private var values: [UUID: [String: String]] = [:]
    /// No animated value anywhere (read without the lock; a stale `false` only
    /// costs one locked lookup). An atomic (perf fix: async style/layout — the
    /// background layout's `placeSVGContent` reads it while `__rnAnim` writes).
    var isEmpty: Bool {
        get { emptyFlag.load(ordering: .acquiring) }
        set { emptyFlag.store(newValue, ordering: .releasing) }
    }
    private let emptyFlag = Atomic<Bool>(true)

    /// Sets (`value` non-nil) or clears the animated value of `name` on `node`.
    /// Returns true when what rendering sees changed.
    @discardableResult
    func set(_ node: HNode, _ name: String, _ value: String?) -> Bool {
        let key = name.lowercased()
        lock.lock()
        defer { lock.unlock() }
        let old = values[node.id]?[key]
        guard old != value else { return false }
        if let value {
            values[node.id, default: [:]][key] = value
        } else {
            values[node.id]?.removeValue(forKey: key)
            if values[node.id]?.isEmpty == true { values.removeValue(forKey: node.id) }
        }
        isEmpty = values.isEmpty
        return true
    }

    /// The animated value of `name` on `node`, if an animation holds one.
    func value(_ node: HNode, _ name: String) -> String? {
        if isEmpty { return nil }
        lock.lock()
        defer { lock.unlock() }
        return values[node.id]?[name.lowercased()]
    }

    /// Whether `node` has any animated value.
    func hasValues(_ node: HNode) -> Bool {
        if isEmpty { return false }
        lock.lock()
        defer { lock.unlock() }
        return values[node.id] != nil
    }

    /// Back/forward cache: a frozen document's animated values (BackForwardCache.swift).
    func exportState() -> [UUID: [String: String]] { lock.lock(); defer { lock.unlock() }; return values }
    func importState(_ s: [UUID: [String: String]]) {
        lock.lock(); values.merge(s) { _, new in new }; isEmpty = values.isEmpty; lock.unlock()
    }

    /// A new document: every animation of the old one is gone.
    func reset() {
        lock.lock()
        values.removeAll()
        isEmpty = true
        lock.unlock()
    }
}

extension HNode {
    /// An SVG attribute as rendering sees it: the SMIL animated value while an
    /// animation holds one (running, or frozen by `fill="freeze"`), else the DOM
    /// attribute (the base value). Use this — not `attributes[...]` — wherever SVG
    /// geometry or paint is computed from attributes.
    func svgAttribute(_ name: String) -> String? {
        if !SVGAnimatedValues.shared.isEmpty, let v = SVGAnimatedValues.shared.value(self, name) { return v }
        return attributes[name]
    }
}
