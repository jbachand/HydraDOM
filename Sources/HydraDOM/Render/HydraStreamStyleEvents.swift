#if canImport(UIKit) && !os(watchOS)
import Foundation
import QuartzCore
import Just

// MARK: - CSS animation and transition events on stream pages
//
// Port of `PageEngine.dispatchDueAnimationEvents` and `updateTransitionEvents` (renderengine.swift) for the stream
// pipeline. sweep2 made stream pages resample CSS animations (HydraStreamAnimations.swift) but no event reached the
// page: `animationstart` / `animationiteration` / `animationend`, and nothing at all for transitions (`transitionrun` /
// `transitionstart` / `transitionend` / `transitioncancel`), so code that finishes a state change in such a listener
// (menus that close on `transitionend`, entrance sequences chained on `animationend`) stalled.
//
// - Animations: each display-link tick, when `CSSAnimationTimeline.nextEventWake` is due, its `takeEvents` (phase and
//   iteration boundaries since the last call, the browser app's sampling) are posted to the page thread as
//   `AnimationEvent`s
//   (`JustPageHost.dispatchStyleEvent`). The next event time keeps a paused link awake (the pipeline's animation wake).
// - Transitions: after each cascade, the restyled elements are compared with their previous style for every property
//   the after-change `transition` list covers (computed values, interpolable pairs only; a value a CSS animation holds
//   does not count), exactly as the browser app does; started ones post `transitionrun`, then `transitionstart` after
//   the delay and
//   `transitionend` after delay + duration; one replaced or no longer covered posts `transitioncancel`.
// `HYDRADOM_STREAM_STYLE_EVENTS_LEGACY=1` = no events (old); `HYDRADOM_STREAM_STYLE_EVENTS_DEBUG=1` logs each event.
nonisolated final class HydraStreamStyleEvents: @unchecked Sendable {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_STYLE_EVENTS_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_STYLE_EVENTS_DEBUG"] == "1"

    /// Posts one event to the page (`animation`: AnimationEvent, else TransitionEvent).
    typealias Post = (_ node: HNode, _ animation: Bool, _ type: String, _ name: String, _ elapsed: Double) -> Void
    private let post: Post
    private let lock = NSLock()
    /// The style map of the previous cascade (the before-change styles).
    private var base: [UUID: ResolvedStyle] = [:]
    /// Running transition per "nodeID|property": generation token, element, active-interval start, duration.
    private var running: [String: (token: Int, node: HNode, begin: Double, duration: Double)] = [:]
    private var generation = 0

    init(post: @escaping Post) { self.post = post }

    private func send(_ node: HNode, _ animation: Bool, _ type: String, _ name: String, _ elapsed: Double) {
        if Self.debug {
            print("[HydraStreamStyleEvents] \(type) \(name) elapsed=\(elapsed) <\(node.tagName ?? "?")\(node.attributes["class"].map { "." + $0.split(separator: " ").joined(separator: ".") } ?? "")>")
        }
        post(node, animation, type, name, elapsed)
    }

    // MARK: Animations (PageEngine.dispatchDueAnimationEvents)

    /// Posts the animation events due now. Returns the next event time worth waking for (nil = none).
    func tickAnimations(document: HNode) -> Double? {
        guard !Self.legacy, CSSAnimationTimeline.enabled, CSSAnimationTimeline.shared.hasAnyRecords else { return nil }
        let now = CSSAnimationTimeline.now()
        guard let wake = CSSAnimationTimeline.shared.nextEventWake(now: now) else { return nil }
        guard wake <= now + CSSAnimationTimeline.frameInterval + 0.001 else { return wake }
        for e in CSSAnimationTimeline.shared.takeEvents(now: now, document: document) {
            send(e.node, true, e.type, e.name, e.elapsedTime)
        }
        return CSSAnimationTimeline.shared.nextEventWake(now: CSSAnimationTimeline.now())
    }

    // MARK: Transitions (PageEngine.updateTransitionEvents)

    /// After a cascade: `candidates` = the elements it re-resolved (nil = every element). `fire` false (before the
    /// first frame) only records the base.
    func afterCascade(document: HNode, styles: [UUID: ResolvedStyle], candidates: [UUID: HNode]?, fire: Bool) {
        guard !Self.legacy else { return }
        lock.lock()
        let before = base
        base = styles
        let hasRunning = !running.isEmpty
        lock.unlock()
        guard fire, !before.isEmpty, candidates == nil || !candidates!.isEmpty || hasRunning else { return }
        var started: [(HNode, String, CSSTransition)] = []
        func check(_ node: HNode) {
            guard node.nodeType == .element, let style = styles[node.id] else { return }
            let list = style.transitions.isEmpty ? (style.transition.map { [$0] } ?? []) : style.transitions
            let live = list.filter { max($0.duration, 0) + $0.delay > 0 }
            guard !live.isEmpty, style.display != .none, let old = before[node.id], old.display != .none else { return }
            // Unchanged style (the common case on a restyle): nothing can have started.
            if old.sharesStorage(with: style) || ResolvedStyle.sameContent(old, style) { return }
            var oldSerialized: [String: String]?
            var newSerialized: [String: String]?
            var entryFor: [String: CSSTransition] = [:]
            for t in live { for prop in Self.longhands(t.property) { entryFor[prop] = t } }
            let animated = style.animationsSampled ? CSSAnimationTimeline.shared.animatedProperties(for: node.id) : []
            for (prop, t) in entryFor where !animated.contains(prop) {
                let a = Self.value(prop, style: old, serialized: &oldSerialized)
                let b = Self.value(prop, style: style, serialized: &newSerialized)
                if let a, let b, a != b, Self.interpolable(prop, a, b) { started.append((node, prop, t)) }
            }
        }
        if let candidates {
            for node in candidates.values { check(node) }
        } else {
            var stack: [HNode] = [document]
            var visited = 0
            while let node = stack.popLast(), visited < 50_000 {
                visited += 1
                for child in node.children where child.nodeType == .element { stack.append(child) }
                check(node)
            }
        }
        let now = CACurrentMediaTime()
        lock.lock()
        var cancels: [(HNode, String, Double)] = []
        let startedKeys = Set(started.map { "\($0.0.id)|\($0.1)" })
        for (key, info) in running where !startedKeys.contains(key) {
            let prop = String(key.split(separator: "|").last ?? "")
            var covered = false
            if let style = styles[info.node.id], style.display != .none {
                let list = style.transitions.isEmpty ? (style.transition.map { [$0] } ?? []) : style.transitions
                covered = list.contains { max($0.duration, 0) + $0.delay > 0 && Self.longhands($0.property).contains(prop) }
            }
            guard !covered else { continue }
            running[key] = nil
            if styles[info.node.id] != nil { cancels.append((info.node, prop, min(max(now - info.begin, 0), info.duration))) }
        }
        var starts: [(HNode, String, CSSTransition, Int)] = []
        for (node, prop, t) in started {
            let key = "\(node.id)|\(prop)"
            if let info = running[key] { cancels.append((node, prop, min(max(now - info.begin, 0), info.duration))) }
            generation += 1
            running[key] = (generation, node, now + t.delay, max(0, t.duration))
            starts.append((node, prop, t, generation))
        }
        lock.unlock()
        for (node, prop, elapsed) in cancels { send(node, false, "transitioncancel", prop, elapsed) }
        for (node, prop, t, token) in starts {
            let key = "\(node.id)|\(prop)"
            let delay = max(0, t.delay)
            let duration = max(0, t.duration + min(0, t.delay))   // a negative delay starts part-way through
            send(node, false, "transitionrun", prop, max(0, -t.delay))
            nonisolated(unsafe) let n = node
            // One chain per transition so `transitionstart` always precedes `transitionend`.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.isCurrent(key, token) else { return }
                self.send(n, false, "transitionstart", prop, max(0, -t.delay))
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + duration) { [weak self] in
                    guard let self, self.finish(key, token) else { return }
                    self.send(n, false, "transitionend", prop, max(0, t.duration))
                }
            }
        }
    }

    private func isCurrent(_ key: String, _ token: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running[key]?.token == token
    }

    private func finish(_ key: String, _ token: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard running[key]?.token == token else { return false }
        running[key] = nil
        return true
    }

    // MARK: PageEngine's helpers (same rules)

    static func longhands(_ property: String) -> [String] {
        let p = property.hasPrefix("-webkit-") ? String(property.dropFirst(8)) : property
        switch p {
        case "all": return ["opacity", "transform", "width", "height", "min-height", "max-height",
                            "min-width", "max-width", "top", "right", "bottom", "left",
                            "background-color", "color", "visibility",
                            "margin-top", "margin-right", "margin-bottom", "margin-left",
                            "padding-top", "padding-right", "padding-bottom", "padding-left"]
        case "background": return ["background-color"]
        case "margin": return ["margin-top", "margin-right", "margin-bottom", "margin-left"]
        case "padding": return ["padding-top", "padding-right", "padding-bottom", "padding-left"]
        case "inset": return ["top", "right", "bottom", "left"]
        case "border-color": return ["border-top-color", "border-right-color", "border-bottom-color", "border-left-color"]
        default: return [p]
        }
    }

    /// The computed value of a transitionable property (never the used value).
    static func value(_ property: String, style: ResolvedStyle, serialized: inout [String: String]?) -> String? {
        func size(_ v: CGFloat?, _ pct: CGFloat?, _ calc: String?) -> String {
            "\(v.map { "\($0)" } ?? "-")|\(pct.map { "\($0)" } ?? "-")|\(calc ?? "-")"
        }
        switch property {
        case "width": return size(style.width, style.widthPercent, style.widthCalcExpr)
        case "height": return size(style.height, style.heightPercent, style.heightCalcExpr)
        case "min-width": return size(style.minWidth, style.minWidthPercent, style.minWidthCalcExpr)
        case "max-width": return size(style.maxWidth, style.maxWidthPercent, style.maxWidthCalcExpr)
        case "min-height": return size(style.minHeight, style.minHeightPercent, style.minHeightCalcExpr)
        case "max-height": return size(style.maxHeight, style.maxHeightPercent, style.maxHeightCalcExpr)
        default:
            if serialized == nil {
                serialized = ComputedStyleSerializer.values(for: style, box: ComputedStyleSerializer.BoxContext())
            }
            return serialized?[property]
        }
    }

    static func interpolable(_ property: String, _ a: String, _ b: String) -> Bool {
        switch property {
        case "width", "height", "min-width", "max-width", "min-height", "max-height":
            return a != "-|-|-" && b != "-|-|-"
        default:
            return CSSAnimationInterpolation.isInterpolable(property: property, from: a, to: b)
        }
    }
}

nonisolated extension HydraScriptCore {
    /// Posts a CSS animation / transition event to the page thread (HydraStreamStyleEvents).
    func postStyleEvent(_ node: HNode, animation: Bool, type: String, name: String, elapsed: Double) {
        nonisolated(unsafe) let n = node
        HostHop.toHost { [self] in
            guard let page, page.isOpen, !abort.isRetired else { return }
            page.dispatchStyleEvent(animation ? .animation : .transition, type: type, name: name, elapsed: elapsed, at: n)
        }
    }
}
#endif
