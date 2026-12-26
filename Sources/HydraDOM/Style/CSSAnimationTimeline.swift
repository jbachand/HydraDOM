import Foundation
import CoreGraphics
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - CSS Animations timeline (style layer)
//
// CSS Animations 1 §3-§5 on the Web Animations 1 timing model, as an origin of the cascade (Cascade 4 §6.1): animated
// values override every normal declaration and lose to `!important` ones.
//
// * `StyleResolver.computeResolvedStyle` calls `animatedDeclarations(for:…)`
//   after the author cascade. The timeline keeps one `Record` per running
//   `animation-name` of each element (its start time, or its hold time while
//   paused), samples it at the current time and hands back the interpolated
//   values as declarations, which the resolver applies like any other.
//   Layout, paint and `getComputedStyle` therefore all see the animated value.
// * `PageEngine` ticks the timeline (`nextWake` / `takeEvents` /
//   `nodesNeedingRestyle`): it dispatches `animationstart` / `animationiteration`
//   / `animationend` / `animationcancel` from phase changes (CSS Animations 2
//   §4.2) and restyles the animated elements — every frame while an animation
//   moves a property the layer cannot animate, at phase boundaries otherwise.
// * `CSSAnimationDriver` adds a Core Animation layer animation for running
//   `opacity` / `transform` / `background-color` tracks (`layerTracks`), timed
//   off the same records, so paint stays smooth between two style samples.
//
// The clock is `ProcessInfo.systemUptime` (the host time base of
// `CACurrentMediaTime` and of the JeffJS `requestAnimationFrame` frame tick).
nonisolated public final class CSSAnimationTimeline: @unchecked Sendable {
    public static let shared = CSSAnimationTimeline()

    /// `HYDRADOM_CSS_ANIMATION_TIMELINE=0` switches the style-layer timeline off (the
    /// renderer's layer animations then play `@keyframes` alone, as before).
    public static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_CSS_ANIMATION_TIMELINE"] != "0"

    /// Timeline time in seconds.
    public static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    /// One display frame (the JeffJS rAF tick is aligned to the same 60 Hz grid).
    public static let frameInterval: Double = 1.0 / 60.0

    /// Properties the renderer's layer animation can play between two samples.
    static let layerProperties: Set<String> = ["opacity", "transform", "background-color"]

    enum Phase: Int { case idle, before, active, after }

    /// A computed keyframe of one property. `value == nil` is an implicit
    /// `from`/`to` keyframe whose base value could not be serialised: it keeps
    /// the underlying (unanimated) value.
    public struct Frame: Sendable {
        public let offset: Double
        public let value: String?
        public let easing: CSSTimingFunction
    }

    /// A running animation track the renderer may play on the layer.
    public struct LayerTrack: Sendable {
        public let property: String
        public let frames: [Frame]
        public let duration: Double
        public let iterations: Double
        public let direction: CSSAnimationDirection
        public let fillMode: CSSAnimationFillMode
        /// Timeline time at which the first iteration starts (start time + delay).
        public let activeStart: Double
    }

    public struct Event: @unchecked Sendable {
        public let node: HNode
        public let type: String
        public let name: String
        public let elapsedTime: Double
    }

    final class Record {
        let key: String
        let name: String
        @HWeakRef var node: HNode?
        var spec: CSSAnimation
        /// Timeline time at which the animation's current time was 0 (running).
        var startTime: Double?
        /// Current time held while paused.
        var holdTime: Double?
        var reportedPhase: Phase = .idle
        var reportedIteration: Double = 0
        var sampledPhase: Phase = .idle
        var sampledIteration: Double = 0
        var sampledEffective = false
        var frames: [String: [Frame]] = [:]
        var layerOnly = false
        /// Timeline time of the last event evaluation (`takeEvents`).
        var eventTime: Double?

        init(key: String, name: String, node: HNode, spec: CSSAnimation, now: Double) {
            self.key = key
            self.name = name
            self.node = node
            self.spec = spec
            if spec.paused { holdTime = 0 } else { startTime = now }
        }

        func currentTime(_ now: Double) -> Double {
            if let holdTime { return holdTime }
            return now - (startTime ?? now)
        }

        var isRunning: Bool { holdTime == nil && startTime != nil }
    }

    private let lock = NSLock()
    private var records: [UUID: [Record]] = [:]
    private var pendingEvents: [Event] = []

    private init() {}

    /// Page teardown.
    public func reset() {
        lock.lock(); defer { lock.unlock() }
        records.removeAll()
        pendingEvents.removeAll()
    }

    // MARK: - Timing (Web Animations 1 §4.8-4.10)

    struct Timing {
        var phase: Phase
        /// Directed progress of the current iteration; nil = the animation has no effect.
        var progress: Double?
        var iteration: Double
        var activeTime: Double?
        var activeDuration: Double
    }

    static func iterationCount(_ a: CSSAnimation) -> Double {
        switch a.iterationCount {
        case .infinite: return .infinity
        case .finite(let n): return max(0, n)
        }
    }

    static func activeDuration(_ a: CSSAnimation) -> Double {
        let dur = max(0, a.duration), iters = iterationCount(a)
        return (dur == 0 || iters == 0) ? 0 : dur * iters
    }

    static func timing(of a: CSSAnimation, currentTime t: Double) -> Timing {
        let dur = max(0, a.duration)
        let iters = iterationCount(a)
        let activeDur = activeDuration(a)
        let delay = a.delay
        let endTime = max(delay + activeDur, 0)
        let beforeActive = max(min(delay, endTime), 0)
        let activeAfter = max(min(delay + activeDur, endTime), 0)
        let phase: Phase = t < beforeActive ? .before : (t >= activeAfter ? .after : .active)

        let fillsBackwards = a.fillMode == .backwards || a.fillMode == .both
        let fillsForwards = a.fillMode == .forwards || a.fillMode == .both
        var activeTime: Double?
        switch phase {
        case .before: activeTime = fillsBackwards ? max(t - delay, 0) : nil
        case .active: activeTime = t - delay
        case .after: activeTime = fillsForwards ? max(min(t - delay, activeDur), 0) : nil
        case .idle: activeTime = nil
        }
        // The iteration index is wanted for events even without a fill.
        let eventActiveTime = activeTime ?? (phase == .after ? activeDur : 0)

        func progress(for at: Double) -> (overall: Double, simple: Double, iteration: Double) {
            let overall: Double = dur == 0 ? (phase == .before ? 0 : iters) : at / dur
            var simple = overall.isInfinite ? 0 : overall.truncatingRemainder(dividingBy: 1)
            if simple == 0, phase == .active || phase == .after, at == activeDur, iters != 0 { simple = 1 }
            var iteration: Double
            if phase == .after && iters.isInfinite { iteration = .infinity }
            else if simple == 1 { iteration = max(0, floor(overall) - 1) }
            else { iteration = floor(overall) }
            if iteration.isNaN { iteration = 0 }
            return (overall, simple, iteration)
        }

        guard let at = activeTime else {
            let p = progress(for: eventActiveTime)
            return Timing(phase: phase, progress: nil, iteration: p.iteration, activeTime: nil, activeDuration: activeDur)
        }
        let p = progress(for: at)
        var forwards = true
        switch a.direction {
        case .normal: forwards = true
        case .reverse: forwards = false
        case .alternate, .alternateReverse:
            if p.iteration.isInfinite {
                forwards = true
            } else {
                let d = p.iteration + (a.direction == .alternateReverse ? 1 : 0)
                forwards = d.truncatingRemainder(dividingBy: 2) == 0
            }
        }
        return Timing(phase: phase, progress: forwards ? p.simple : 1 - p.simple,
                      iteration: p.iteration, activeTime: at, activeDuration: activeDur)
    }

    // MARK: - Easing (Easing 1 §2-§3)

    public static func ease(_ fn: CSSTimingFunction, _ x: Double) -> Double {
        switch fn {
        case .linear: return x
        case .ease: return cubicBezier(0.25, 0.1, 0.25, 1, x)
        case .easeIn: return cubicBezier(0.42, 0, 1, 1, x)
        case .easeOut: return cubicBezier(0, 0, 0.58, 1, x)
        case .easeInOut: return cubicBezier(0.42, 0, 0.58, 1, x)
        case .cubicBezier(let x1, let y1, let x2, let y2): return cubicBezier(x1, y1, x2, y2, x)
        case .steps(let n, let position):
            // §3.2.1 (the before flag only matters in the before phase with
            // jump-start, which a fill-backwards sample never reaches mid-step).
            let steps = Double(max(1, n))
            var current = floor(x * steps)
            if position == .jumpStart || position == .jumpBoth { current += 1 }
            if x >= 0 && current < 0 { current = 0 }
            let jumps: Double
            switch position {
            case .jumpStart, .jumpEnd: jumps = steps
            case .jumpNone: jumps = max(1, steps - 1)
            case .jumpBoth: jumps = steps + 1
            }
            if x <= 1 && current > jumps { current = jumps }
            return current / jumps
        }
    }

    static func cubicBezier(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ x: Double) -> Double {
        if x <= 0 {
            // Linear extrapolation along the start tangent.
            if x1 > 0 { return y1 / x1 * x }
            if y1 == 0 && x2 > 0 { return y2 / x2 * x }
            return 0
        }
        if x >= 1 {
            if x2 < 1 { return 1 + (y2 - 1) / (x2 - 1) * (x - 1) }
            if y2 == 1 && x1 < 1 { return 1 + (y1 - 1) / (x1 - 1) * (x - 1) }
            return 1
        }
        func bx(_ t: Double) -> Double { ((1 - 3 * x2 + 3 * x1) * t + (3 * x2 - 6 * x1)) * t * t + 3 * x1 * t }
        func by(_ t: Double) -> Double { ((1 - 3 * y2 + 3 * y1) * t + (3 * y2 - 6 * y1)) * t * t + 3 * y1 * t }
        func dbx(_ t: Double) -> Double { 3 * (1 - 3 * x2 + 3 * x1) * t * t + 2 * (3 * x2 - 6 * x1) * t + 3 * x1 }
        var t = x
        for _ in 0..<8 {
            let err = bx(t) - x
            if abs(err) < 1e-9 { return by(t) }
            let d = dbx(t)
            if abs(d) < 1e-9 { break }
            t -= err / d
        }
        var lo = 0.0, hi = 1.0
        t = x
        for _ in 0..<60 {
            let v = bx(t)
            if abs(v - x) < 1e-9 { break }
            if v < x { lo = t } else { hi = t }
            t = (lo + hi) / 2
        }
        return by(t)
    }

    // MARK: - Style-layer sampling (called by StyleResolver)

    /// Keyframe declarations that are not animatable or are ignored in a keyframe
    /// (CSS Animations 1 §2: `!important` in a keyframe is ignored, and so are
    /// the `animation-*` properties except `animation-timing-function`).
    private static func isAnimatable(_ property: String) -> Bool {
        if property.hasPrefix("--") { return false }
        if property.hasPrefix("animation") || property.hasPrefix("-webkit-animation") { return false }
        if property.hasPrefix("transition") || property.hasPrefix("-webkit-transition") { return false }
        switch property {
        case "display", "content", "will-change", "position", "float": return false
        default: return true
        }
    }

    private static func canonicalProperty(_ property: String) -> String {
        let p = property.lowercased()
        switch p {
        case "-webkit-transform": return "transform"
        case "-webkit-filter": return "filter"
        case "-webkit-transform-origin": return "transform-origin"
        default: return p
        }
    }

    /// Shorthands whose `!important` declaration also covers `longhand`.
    private static func shorthands(of longhand: String) -> [String] {
        if longhand.hasPrefix("margin-") { return ["margin"] }
        if longhand.hasPrefix("padding-") { return ["padding"] }
        switch longhand {
        case "top", "right", "bottom", "left": return ["inset"]
        case "background-color": return ["background"]
        case "border-top-color", "border-right-color", "border-bottom-color", "border-left-color":
            let side = longhand.dropFirst("border-".count).dropLast("-color".count)
            return ["border", "border-color", "border-\(side)"]
        case "border-top-width", "border-right-width", "border-bottom-width", "border-left-width":
            let side = longhand.dropFirst("border-".count).dropLast("-width".count)
            return ["border", "border-width", "border-\(side)"]
        case "flex-grow", "flex-shrink", "flex-basis": return ["flex"]
        case "row-gap", "column-gap": return ["gap"]
        case "outline-color", "outline-width": return ["outline"]
        default: return []
        }
    }

    /// The animation origin of one element: the interpolated value of every
    /// property its animations currently set, in composite order (a later
    /// animation in `animation-name` wins), minus the properties an
    /// `!important` author declaration holds (Cascade 4 §6.1).
    ///
    /// `cascaded` is the element's author declarations in cascade order (used
    /// for `!important` and as the base value of an implicit keyframe);
    /// `substitute` resolves `var()` against the element's custom properties.
    func animatedDeclarations(for node: HNode, style: ResolvedStyle, cascaded: [CSSDeclaration],
                              substitute: (String) -> String?) -> [CSSDeclaration] {
        let now = Self.now()
        lock.lock(); defer { lock.unlock() }

        // CSS Animations 1 §3: an element with `display: none` runs no animation, nor does one under a `display: none`
        // ancestor (search results page perf fix).
        let list = style.display == .none || style.inDisplayNoneSubtree ? [] : style.animations
        let current = syncRecords(node: node, animations: list, now: now)
        guard !current.isEmpty else { return [] }

        var order: [String] = []
        var values: [String: String] = [:]
        for (record, keyframes) in current {
            let spec = record.spec
            let timing = Self.timing(of: spec, currentTime: record.currentTime(now))
            record.sampledPhase = timing.phase
            record.sampledIteration = timing.iteration
            record.sampledEffective = timing.progress != nil
            record.frames = Self.propertyFrames(keyframes, spec: spec, style: style,
                                                cascaded: cascaded, substitute: substitute)
            record.layerOnly = record.frames.allSatisfy { property, frames in
                Self.layerProperties.contains(property)
                    && frames.allSatisfy { f in
                        if f.value == nil { return false }
                        if case .steps = f.easing { return false }
                        return true
                    }
            }
            guard let p = timing.progress else { continue }
            for property in record.frames.keys.sorted() {
                guard let frames = record.frames[property] else { continue }
                guard let value = Self.sample(frames, property: property, progress: p) else { continue }
                if values[property] == nil { order.append(property) }
                values[property] = value
            }
        }
        guard !values.isEmpty else { return [] }

        var important = Set<String>()
        for d in cascaded where d.isImportant { important.insert(Self.canonicalProperty(d.property)) }
        var out: [CSSDeclaration] = []
        for property in order {
            guard let value = values[property] else { continue }
            if important.contains(property) { continue }
            if Self.shorthands(of: property).contains(where: { important.contains($0) }) { continue }
            out.append(CSSDeclaration(property: property, value: value, isImportant: false))
        }
        return out
    }

    /// Matches the element's `animation-name` list against its records: an
    /// unchanged name keeps running (its other `animation-*` values update in
    /// place), a new one starts now, a removed one is cancelled (CSS Animations 1
    /// §3). Names that match no `@keyframes` rule run nothing and fire nothing.
    private func syncRecords(node: HNode, animations: [CSSAnimation], now: Double)
        -> [(Record, CSSKeyframes)] {
        let old = records[node.id] ?? []
        var byKey: [String: Record] = [:]
        for r in old { byKey[r.key] = r }
        var seen: [String: Int] = [:]
        var result: [(Record, CSSKeyframes)] = []
        var kept: [Record] = []
        for spec in animations {
            let name = spec.name
            guard name.lowercased() != "none",
                  let keyframes = CSSAtRuleRegistry.shared.keyframes(named: name) else { continue }
            let n = seen[name, default: 0]
            seen[name] = n + 1
            let key = "\(name)#\(n)"
            let record: Record
            if let existing = byKey.removeValue(forKey: key) {
                record = existing
                if spec.paused, record.holdTime == nil {
                    record.holdTime = record.currentTime(now)
                    record.startTime = nil
                } else if !spec.paused, let hold = record.holdTime {
                    record.startTime = now - hold
                    record.holdTime = nil
                }
                record.spec = spec
            } else {
                record = Record(key: key, name: name, node: node, spec: spec, now: now)
            }
            kept.append(record)
            result.append((record, keyframes))
        }
        for gone in byKey.values { cancel(gone, now: now) }
        records[node.id] = kept.isEmpty ? nil : kept
        return result
    }

    /// `animationcancel` for an animation removed while it was in its before or
    /// active phase (CSS Animations 2 §4.2).
    private func cancel(_ record: Record, now: Double) {
        guard let node = record.node,
              record.reportedPhase == .before || record.reportedPhase == .active else { return }
        let timing = Self.timing(of: record.spec, currentTime: record.currentTime(now))
        pendingEvents.append(Event(node: node, type: "animationcancel", name: record.name,
                                   elapsedTime: timing.activeTime ?? 0))
    }

    /// Per property: its keyframes in offset order, with the implicit 0 % / 100 %
    /// keyframes (CSS Animations 1 §2) built from the element's base value.
    private static func propertyFrames(_ keyframes: CSSKeyframes, spec: CSSAnimation, style: ResolvedStyle,
                                       cascaded: [CSSDeclaration],
                                       substitute: (String) -> String?) -> [String: [Frame]] {
        var explicit: [String: [(offset: Double, value: String, easing: CSSTimingFunction)]] = [:]
        let parser = CSSValueParser()
        for frame in keyframes.frames {
            var easing = spec.timingFunction
            if let tf = frame.declarations.last(where: {
                $0.property.lowercased() == "animation-timing-function"
                    || $0.property.lowercased() == "-webkit-animation-timing-function"
            }) {
                easing = parser.parseTimingFunction(tf.value)
            }
            for decl in frame.declarations where !decl.isImportant {
                let property = canonicalProperty(decl.property)
                guard isAnimatable(property) else { continue }
                var value = decl.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if value.contains("var(") {
                    guard let v = substitute(value) else { continue }
                    value = v
                }
                var list = explicit[property] ?? []
                // A later block at the same offset wins for this property.
                if let i = list.firstIndex(where: { $0.offset == frame.offset }) {
                    list[i] = (frame.offset, value, easing)
                } else {
                    list.append((frame.offset, value, easing))
                }
                explicit[property] = list
            }
        }
        var out: [String: [Frame]] = [:]
        for (property, list) in explicit {
            let sorted = list.sorted { $0.offset < $1.offset }
            var frames: [Frame] = []
            let hasFrom = sorted.first?.offset == 0
            let hasTo = sorted.last?.offset == 1
            let base = (hasFrom && hasTo) ? nil : baseValue(property, style: style, cascaded: cascaded, substitute: substitute)
            if !hasFrom { frames.append(Frame(offset: 0, value: base, easing: spec.timingFunction)) }
            frames += sorted.map { Frame(offset: $0.offset, value: $0.value, easing: $0.easing) }
            if !hasTo { frames.append(Frame(offset: 1, value: base, easing: spec.timingFunction)) }
            out[property] = frames
        }
        return out
    }

    /// Web Animations 1 §5.3.4 "the effect value of a keyframe effect" for one property.
    static func sample(_ frames: [Frame], property: String, progress p: Double) -> String? {
        guard frames.count >= 2 else { return frames.first?.value }
        var start: Int
        if let i = frames.lastIndex(where: { $0.offset <= p && $0.offset < 1 }) {
            start = i
        } else {
            start = frames.lastIndex(where: { $0.offset == 0 }) ?? 0
        }
        start = min(start, frames.count - 2)
        let a = frames[start], b = frames[start + 1]
        let span = b.offset - a.offset
        let local = span > 0 ? (p - a.offset) / span : 1
        let eased = ease(a.easing, local)
        if eased == 0 { return a.value }
        if eased == 1 { return b.value }
        guard let va = a.value, let vb = b.value else { return eased < 0.5 ? a.value : b.value }
        if let v = CSSAnimationInterpolation.interpolate(property: property, from: va, to: vb, t: eased) {
            return v
        }
        return eased < 0.5 ? va : vb   // discrete
    }

    /// The element's own value of `property` as CSS text, for an implicit keyframe.
    static func baseValue(_ property: String, style: ResolvedStyle, cascaded: [CSSDeclaration],
                          substitute: (String) -> String?) -> String? {
        func num(_ v: Double) -> String { CSSAnimationInterpolation.format(v) }
        func length(_ v: CGFloat?, _ pct: CGFloat?, _ calc: String?, auto: String) -> String? {
            if calc != nil { return nil }
            if let pct { return num(Double(pct) * 100) + "%" }
            if let v { return num(Double(v)) + "px" }
            return auto
        }
        switch property {
        case "opacity": return num(style.opacity)
        case "width": return style.widthSizing == nil ? length(style.width, style.widthPercent, style.widthCalcExpr, auto: "auto") : nil
        case "height": return style.heightSizing == nil ? length(style.height, style.heightPercent, style.heightCalcExpr, auto: "auto") : nil
        case "min-width": return length(style.minWidth, style.minWidthPercent, style.minWidthCalcExpr, auto: "auto")
        case "min-height": return length(style.minHeight, style.minHeightPercent, style.minHeightCalcExpr, auto: "auto")
        case "max-width": return length(style.maxWidth, style.maxWidthPercent, style.maxWidthCalcExpr, auto: "none")
        case "max-height": return length(style.maxHeight, style.maxHeightPercent, style.maxHeightCalcExpr, auto: "none")
        case "top": return length(style.top, style.topPercent, nil, auto: "auto")
        case "right": return length(style.right, style.rightPercent, nil, auto: "auto")
        case "bottom": return length(style.bottom, style.bottomPercent, nil, auto: "auto")
        case "left": return length(style.left, style.leftPercent, nil, auto: "auto")
        case "margin-top": return style.marginAutoTop ? "auto" : length(style.margin.top, style.marginPercent.top, nil, auto: "0px")
        case "margin-right": return style.marginAutoRight ? "auto" : length(style.margin.right, style.marginPercent.right, nil, auto: "0px")
        case "margin-bottom": return style.marginAutoBottom ? "auto" : length(style.margin.bottom, style.marginPercent.bottom, nil, auto: "0px")
        case "margin-left": return style.marginAutoLeft ? "auto" : length(style.margin.left, style.marginPercent.left, nil, auto: "0px")
        case "padding-top": return length(style.padding.top, style.paddingPercent.top, nil, auto: "0px")
        case "padding-right": return length(style.padding.right, style.paddingPercent.right, nil, auto: "0px")
        case "padding-bottom": return length(style.padding.bottom, style.paddingPercent.bottom, nil, auto: "0px")
        case "padding-left": return length(style.padding.left, style.paddingPercent.left, nil, auto: "0px")
        case "z-index": return style.zIndex.map { String($0) } ?? "auto"
        case "visibility":
            switch style.visibility {
            case .visible: return "visible"
            case .hidden: return "hidden"
            case .collapse: return "collapse"
            }
        case "color": return CSSAnimationInterpolation.colorString(style.color)
        case "background-color": return CSSAnimationInterpolation.colorString(style.backgroundColor) ?? "transparent"
        default: break
        }
        // Otherwise the winning author declaration of exactly this property.
        if let decl = cascaded.last(where: { canonicalProperty($0.property) == property }) {
            let v = decl.value.trimmingCharacters(in: .whitespacesAndNewlines)
            return v.contains("var(") ? substitute(v) : v
        }
        if property == "transform" { return style.hasTransform ? nil : "none" }
        return nil
    }

    // MARK: - Ticks and events (called by PageEngine on the main actor)

    /// Absolute timeline time at which `takeEvents` has something to dispatch
    /// (a phase or iteration boundary), or nil. Independent of restyles, so a
    /// slow restyle never delays an event past the next boundary.
    public func nextEventWake(now: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        let nextFrame = Self.nextFrameTime(after: now)
        var wake = pendingEvents.isEmpty ? Double.infinity : nextFrame
        for list in records.values {
            for r in list {
                let timing = Self.timing(of: r.spec, currentTime: r.currentTime(now))
                if timing.phase != r.reportedPhase
                    || (timing.phase == .active && timing.iteration != r.reportedIteration) {
                    wake = min(wake, nextFrame)
                }
                guard r.isRunning, let start = r.startTime,
                      let boundary = Self.nextBoundary(r.spec, timing: timing) else { continue }
                wake = min(wake, max(start + boundary, nextFrame))
            }
        }
        return wake.isFinite ? wake : nil
    }

    /// Absolute timeline time at which some element's sampled values go stale
    /// (every frame while a running animation moves a property the layer cannot
    /// play, else at its next phase boundary), or nil.
    public func nextRestyleWake(now: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        let nextFrame = Self.nextFrameTime(after: now)
        var wake = Double.infinity
        for list in records.values {
            for r in list {
                let timing = Self.timing(of: r.spec, currentTime: r.currentTime(now))
                if timing.phase != r.sampledPhase { wake = min(wake, nextFrame) }
                guard r.isRunning, let start = r.startTime else { continue }
                if timing.phase == .active && !r.layerOnly {
                    wake = min(wake, nextFrame)
                    continue
                }
                if timing.phase == .before || timing.phase == .active {
                    let end = r.spec.delay + timing.activeDuration
                    let boundary = timing.phase == .before ? max(min(r.spec.delay, max(end, 0)), 0) : end
                    if boundary.isFinite { wake = min(wake, max(start + boundary, nextFrame)) }
                }
            }
        }
        return wake.isFinite ? wake : nil
    }

    nonisolated static let pruneFramesLegacy = ProcessInfo.processInfo.environment["HYDRADOM_ANIM_PRUNE_FRAMES_LEGACY"] == "1"

    /// `nextRestyleWake` for the records of `nodeIDs` only (a frame document's elements).
    public func nextRestyleWake(now: Double, nodeIDs: Set<UUID>) -> Double? {
        lock.lock(); defer { lock.unlock() }
        let nextFrame = Self.nextFrameTime(after: now)
        var wake = Double.infinity
        for id in nodeIDs {
            for r in records[id] ?? [] {
                let timing = Self.timing(of: r.spec, currentTime: r.currentTime(now))
                if timing.phase != r.sampledPhase { wake = min(wake, nextFrame) }
                guard r.isRunning, let start = r.startTime else { continue }
                if timing.phase == .active { wake = min(wake, nextFrame); continue }
                if timing.phase == .before {
                    let boundary = max(min(r.spec.delay, max(r.spec.delay + timing.activeDuration, 0)), 0)
                    if boundary.isFinite { wake = min(wake, max(start + boundary, nextFrame)) }
                }
            }
        }
        return wake.isFinite ? wake : nil
    }

    /// Current time (relative to the start time) of the next phase or iteration change.
    private static func nextBoundary(_ a: CSSAnimation, timing: Timing) -> Double? {
        let activeDur = timing.activeDuration
        let endTime = max(a.delay + activeDur, 0)
        switch timing.phase {
        case .before: return max(min(a.delay, endTime), 0)
        case .active:
            let dur = max(0, a.duration)
            let end = a.delay + activeDur
            guard dur > 0, !timing.iteration.isInfinite else { return end.isFinite ? end : nil }
            let next = a.delay + (timing.iteration + 1) * dur
            return min(next, end)
        case .after, .idle: return nil
        }
    }

    static func nextFrameTime(after now: Double) -> Double {
        let interval = frameInterval
        var t = (floor(now / interval) + 1) * interval
        if t - now < 0.001 { t += interval }
        return t
    }

    /// Elements whose sampled animation values are stale at `now`.
    public func nodesNeedingRestyle(now: Double, document: HNode?) -> Set<UUID> {
        lock.lock(); defer { lock.unlock() }
        pruneDetached(document: document)
        var ids = Set<UUID>()
        for (id, list) in records {
            for r in list {
                let timing = Self.timing(of: r.spec, currentTime: r.currentTime(now))
                if timing.phase != r.sampledPhase
                    || (r.isRunning && timing.phase == .active && !r.layerOnly) {
                    ids.insert(id)
                }
            }
        }
        return ids
    }

    /// A painter with no Core Animation layer tracks (HydraDOM stream pages, HydraStreamAnimations.swift): the
    /// elements whose sampled values are stale at `now`, with their nodes. Running layer-only records (opacity /
    /// transform / background-color fades, which `CSSAnimationDriver` plays on the layer between samples in the
    /// UIKit renderer) count as stale every frame too, so the painter sees them move.
    public func staleNodesForRepaint(now: Double, document: HNode?) -> [HNode] {
        lock.lock(); defer { lock.unlock() }
        pruneDetached(document: document)
        var out: [HNode] = []
        for (_, list) in records {
            guard let node = list.first?.node else { continue }
            if list.contains(where: { r in
                let timing = Self.timing(of: r.spec, currentTime: r.currentTime(now))
                return timing.phase != r.sampledPhase || (r.isRunning && timing.phase == .active)
            }) { out.append(node) }
        }
        return out
    }

    /// `nextRestyleWake` for such a painter: a running active record wants the next frame even when layer-only.
    public func nextRepaintWake(now: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        let nextFrame = Self.nextFrameTime(after: now)
        var wake = Double.infinity
        for list in records.values {
            for r in list {
                let timing = Self.timing(of: r.spec, currentTime: r.currentTime(now))
                if timing.phase != r.sampledPhase { wake = min(wake, nextFrame) }
                guard r.isRunning, let start = r.startTime else { continue }
                if timing.phase == .active { wake = min(wake, nextFrame); continue }
                if timing.phase == .before {
                    let boundary = max(min(r.spec.delay, max(r.spec.delay + timing.activeDuration, 0)), 0)
                    if boundary.isFinite { wake = min(wake, max(start + boundary, nextFrame)) }
                }
            }
        }
        return wake.isFinite ? wake : nil
    }

    /// The animation events due at `now` (CSS Animations 2 §4.2), in record order.
    ///
    /// Events are what a display-rate sampler sees: a running animation is
    /// evaluated at the first 60 Hz frame at or after each of its phase and
    /// iteration boundaries since the last call (`eventSampleTimes`), then at
    /// `now`. So a main thread busy across a 30 ms iteration still reports the
    /// iteration a browser would, while two boundaries inside one frame give
    /// one sample, exactly as they would in a browser.
    public func takeEvents(now: Double, document: HNode?) -> [Event] {
        lock.lock(); defer { lock.unlock() }
        if Self.pruneEveryTakeLegacy {
            pruneDetached(document: document)
        } else if now - lastFullPrune >= Self.fullPruneInterval {
            // Search results page perf fix: the whole-table walk (every record's ancestor chain, 47 levels there) ran
            // at every event wake — ~18 % of the animation-event cost. It now runs every 2 s to bound the table; a
            // record that has events is checked on its own below.
            lastFullPrune = now
            pruneDetached(document: document)
        }
        var events = pendingEvents
        pendingEvents.removeAll()
        var detached: [UUID] = []
        for (id, list) in records {
            let before = events.count
            for r in list {
                guard let node = r.node else { continue }
                for t in eventSampleTimes(r, now: now) {
                    evaluateEvents(r, node: node, timing: Self.timing(of: r.spec, currentTime: r.currentTime(t)),
                                   into: &events)
                }
                r.eventTime = now
            }
            // Same rule as `pruneDetached`, for the records about to fire.
            if !Self.pruneEveryTakeLegacy, events.count > before, let document,
               let node = list.first?.node, !Self.isInside(node, document) {
                events.removeSubrange(before...)
                detached.append(id)
            }
        }
        for id in detached { records[id] = nil }
        return events
    }

    /// `HYDRADOM_ANIM_PRUNE_LEGACY=1`: every `takeEvents` walks every record's ancestors (A/B).
    nonisolated(unsafe) static var pruneEveryTakeLegacy = ProcessInfo.processInfo.environment["HYDRADOM_ANIM_PRUNE_LEGACY"] == "1"
    static let fullPruneInterval: Double = 2
    private var lastFullPrune: Double = -.infinity

    private static func isInside(_ node: HNode, _ document: HNode) -> Bool {
        var root = node
        var depth = 0
        while let p = root.parent, depth < 10_000 { root = p; depth += 1 }
        return root == document
    }

    /// Timeline times at which to evaluate `r` for events since its last evaluation.
    private func eventSampleTimes(_ r: Record, now: Double) -> [Double] {
        guard r.isRunning, let start = r.startTime else { return [now] }
        let from = r.eventTime ?? start
        guard now > from else { return [now] }
        let spec = r.spec
        let dur = max(0, spec.duration)
        let activeDur = Self.activeDuration(spec)
        let end = spec.delay + activeDur
        var boundaries: [Double] = [max(min(spec.delay, max(end, 0)), 0)]
        let lo = from - start, hi = now - start
        if dur > 0 {
            var n = max(1, floor((lo - spec.delay) / dur) + 1)
            while boundaries.count < 64 {
                let b = spec.delay + n * dur
                if b > hi || b >= end { break }
                boundaries.append(b)
                n += 1
            }
        }
        if end.isFinite { boundaries.append(max(end, 0)) }
        var times: [Double] = []
        for b in boundaries {
            let frame = Self.frameCeil(start + b)
            if frame > from && frame < now { times.append(frame) }
        }
        times.sort()
        var unique: [Double] = []
        for t in times where unique.last.map({ abs($0 - t) > 1e-9 }) ?? true { unique.append(t) }
        unique.append(now)
        return unique
    }

    /// The first 60 Hz frame time at or after `t`.
    static func frameCeil(_ t: Double) -> Double {
        let f = ceil(t / frameInterval - 1e-9) * frameInterval
        return max(f, t)
    }

    /// CSS Animations 2 §4.2: the events for `r` moving from its last reported
    /// phase/iteration to `timing`.
    private func evaluateEvents(_ r: Record, node: HNode, timing: Timing, into events: inout [Event]) {
        let spec = r.spec
        let activeDur = timing.activeDuration
        let intervalStart = max(min(-spec.delay, activeDur), 0)
        let intervalEnd = max(min(max(spec.delay + activeDur, 0) - spec.delay, activeDur), 0)
        func emit(_ type: String, _ elapsed: Double) {
            events.append(Event(node: node, type: type, name: r.name,
                                elapsedTime: elapsed.isFinite ? elapsed : 0))
        }
        let was = r.reportedPhase, phase = timing.phase
        switch (was, phase) {
        case (.idle, .active), (.before, .active):
            emit("animationstart", intervalStart)
        case (.idle, .after), (.before, .after):
            emit("animationstart", intervalStart)
            emit("animationend", intervalEnd)
        case (.active, .active) where timing.iteration != r.reportedIteration:
            emit("animationiteration", timing.iteration * max(0, spec.duration))
        case (.active, .after):
            emit("animationend", intervalEnd)
        case (.active, .before):
            emit("animationend", intervalStart)
        case (.after, .active):
            emit("animationstart", intervalEnd)
        case (.after, .before):
            emit("animationstart", intervalEnd)
            emit("animationend", intervalStart)
        default:
            break
        }
        r.reportedPhase = phase
        r.reportedIteration = timing.iteration
    }

    /// Drops the records of elements that left the document (no events: nothing
    /// can listen on a detached element through the document any more).
    private func pruneDetached(document: HNode?) {
        for (id, list) in records {
            guard let node = list.first?.node else { records[id] = nil; continue }
            guard let document else { continue }
            var root = node
            var depth = 0
            while let p = root.parent, depth < 10_000 { root = p; depth += 1 }
            // An element of another document (an iframe's, styled by the frame painter) keeps its records: only
            // detached elements lose them. The main page's prune used to restart every frame animation at 0 % (a
            // third-party widget's tick stayed at `scale(0)`). `HYDRADOM_ANIM_PRUNE_FRAMES_LEGACY=1` = old.
            if root != document && (Self.pruneFramesLegacy || root.nodeType != .document) { records[id] = nil }
        }
    }

    // MARK: - Queries for the renderer and the transition starter

    /// Running layer-animatable tracks of `nodeID` that have not finished yet.
    public func layerTracks(for nodeID: UUID, now: Double) -> [LayerTrack] {
        lock.lock(); defer { lock.unlock() }
        guard let list = records[nodeID] else { return [] }
        var out: [LayerTrack] = []
        for r in list where r.isRunning && r.layerOnly {
            guard let start = r.startTime else { continue }
            let timing = Self.timing(of: r.spec, currentTime: r.currentTime(now))
            if timing.phase == .after { continue }
            for (property, frames) in r.frames where Self.layerProperties.contains(property) {
                out.append(LayerTrack(property: property, frames: frames, duration: max(0, r.spec.duration),
                                      iterations: Self.iterationCount(r.spec), direction: r.spec.direction,
                                      fillMode: r.spec.fillMode, activeStart: start + r.spec.delay))
            }
        }
        return out
    }

    /// True when the timeline holds records for `nodeID`.
    public func hasRecords(for nodeID: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return records[nodeID] != nil
    }

    /// Any animation record at all (search results page perf fix, a subtree that becomes `display: none` is restyled
    /// only when something may be running).
    public var hasAnyRecords: Bool {
        lock.lock(); defer { lock.unlock() }
        return !records.isEmpty
    }

    /// Properties a CSS animation sets on `nodeID` at its last sample. A change
    /// of such a value is the animation's, not a style change, so it starts no
    /// transition (CSS Transitions 1 §3: both change styles carry the animation).
    public func animatedProperties(for nodeID: UUID) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        guard let list = records[nodeID] else { return [] }
        var out = Set<String>()
        for r in list where r.sampledEffective { out.formUnion(r.frames.keys) }
        return out
    }
}

// MARK: - Interpolation (CSS Values 4 §3 "combining values", Transforms 1 §9)

nonisolated enum CSSAnimationInterpolation {
    static let colorProperties: Set<String> = [
        "color", "background-color", "border-color", "border-top-color", "border-right-color",
        "border-bottom-color", "border-left-color", "outline-color", "text-decoration-color",
        "column-rule-color", "caret-color", "fill", "stroke", "stop-color", "flood-color",
        "lighting-color", "-webkit-text-fill-color", "-webkit-text-stroke-color", "accent-color",
        "text-emphasis-color", "background"
    ]
    static let integerProperties: Set<String> = ["z-index", "order", "column-count", "orphans", "widows"]

    /// `from` → `to` at `t`, as CSS text; nil when the pair is not interpolable
    /// (the caller then animates discretely, flipping at 50 %).
    static func interpolate(property: String, from a: String, to b: String, t: Double) -> String? {
        let a = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.lowercased() == b.lowercased() { return a }
        if colorProperties.contains(property),
           let ca = CSSValueParser.parseColorRGBA(a.lowercased()),
           let cb = CSSValueParser.parseColorRGBA(b.lowercased()) {
            return color(ca, cb, t)
        }
        if property == "visibility" {
            // CSS Transitions/Web Animations: visible for the whole interval if
            // either end is `visible`.
            let la = a.lowercased(), lb = b.lowercased()
            guard la == "visible" || lb == "visible" else { return nil }
            if t <= 0 { return a }
            if t >= 1 { return b }
            return "visible"
        }
        if property == "transform" { return transform(a, b, t) }
        return generic(a, b, t, integer: integerProperties.contains(property), allowCalc: true)
    }

    /// True when `from` → `to` interpolates (not a discrete flip).
    static func isInterpolable(property: String, from a: String, to b: String) -> Bool {
        interpolate(property: property, from: a, to: b, t: 0.5) != nil
    }

    // MARK: numbers

    static func format(_ v: Double) -> String {
        guard v.isFinite else { return "0" }
        if abs(v.rounded() - v) < 1e-9 { return String(Int(v.rounded())) }
        var s = String(format: "%.6f", v)
        while s.contains("."), s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s == "-0" ? "0" : s
    }

    enum Piece: Equatable {
        case text(String)
        case number(Double, String)
    }

    static func pieces(_ s: String) -> [Piece] {
        let chars = Array(s)
        var out: [Piece] = []
        var text = ""
        func flushText() {
            // Runs of white space compare as one space.
            var norm = ""
            var lastSpace = false
            for ch in text {
                if ch.isWhitespace {
                    if !lastSpace { norm.append(" ") }
                    lastSpace = true
                } else {
                    norm.append(ch)
                    lastSpace = false
                }
            }
            if !norm.isEmpty { out.append(.text(norm)) }
            text = ""
        }
        func isIdentChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" || c == "#" || c == "-" }
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let prev: Character? = text.last ?? (i > 0 ? chars[i - 1] : nil)
            let startsNumber: Bool = {
                if c.isNumber { return true }
                if c == ".", i + 1 < chars.count, chars[i + 1].isNumber { return true }
                if c == "+" || c == "-", i + 1 < chars.count {
                    if chars[i + 1].isNumber { return true }
                    if chars[i + 1] == ".", i + 2 < chars.count, chars[i + 2].isNumber { return true }
                }
                return false
            }()
            let prevBlocks: Bool = {
                guard let prev else { return false }
                if c == "-" || c == "+" { return prev.isLetter || prev.isNumber || prev == "_" || prev == "#" }
                return isIdentChar(prev) || prev == "."
            }()
            if startsNumber && !prevBlocks {
                var j = i
                var numText = ""
                if chars[j] == "+" || chars[j] == "-" { numText.append(chars[j]); j += 1 }
                while j < chars.count, chars[j].isNumber { numText.append(chars[j]); j += 1 }
                if j < chars.count, chars[j] == ".", j + 1 < chars.count, chars[j + 1].isNumber {
                    numText.append("."); j += 1
                    while j < chars.count, chars[j].isNumber { numText.append(chars[j]); j += 1 }
                }
                if j + 1 < chars.count, chars[j] == "e" || chars[j] == "E",
                   chars[j + 1].isNumber || ((chars[j + 1] == "-" || chars[j + 1] == "+") && j + 2 < chars.count && chars[j + 2].isNumber) {
                    numText.append("e"); j += 1
                    if chars[j] == "-" || chars[j] == "+" { numText.append(chars[j]); j += 1 }
                    while j < chars.count, chars[j].isNumber { numText.append(chars[j]); j += 1 }
                }
                var unit = ""
                while j < chars.count, chars[j].isLetter || chars[j] == "%" { unit.append(chars[j]); j += 1 }
                guard let value = Double(numText) else { text.append(c); i += 1; continue }
                flushText()
                out.append(.number(value, unit.lowercased()))
                i = j
            } else {
                text.append(c)
                i += 1
            }
        }
        flushText()
        return out
    }

    static let lengthUnits: Set<String> = ["px", "em", "rem", "%", "vw", "vh", "vmin", "vmax", "ch", "ex",
                                           "pt", "pc", "cm", "mm", "in", "q", "lh", "rlh", "svh", "lvh",
                                           "dvh", "svw", "lvw", "dvw", "cap", "ic"]
    static let angleToDegrees: [String: Double] = ["deg": 1, "rad": 180 / .pi, "grad": 0.9, "turn": 360]

    /// Token-wise interpolation: the same text between the numbers, the same
    /// unit on each pair of numbers (a unitless 0 takes the other side's unit,
    /// angles meet in `deg`). A lone length against a percentage becomes `calc()`.
    static func generic(_ a: String, _ b: String, _ t: Double, integer: Bool, allowCalc: Bool) -> String? {
        let pa = pieces(a), pb = pieces(b)
        guard pa.count == pb.count, !pa.isEmpty else { return nil }
        if allowCalc, pa.count == 1, pb.count == 1,
           case .number(let x, let ux) = pa[0], case .number(let y, let uy) = pb[0],
           ux != uy, !ux.isEmpty, !uy.isEmpty, lengthUnits.contains(ux), lengthUnits.contains(uy) {
            return "calc(\(format(x * (1 - t)))\(ux) + \(format(y * t))\(uy))"
        }
        var out = ""
        var sawNumber = false
        for (p, q) in zip(pa, pb) {
            switch (p, q) {
            case (.text(let x), .text(let y)):
                guard x.lowercased() == y.lowercased() else { return nil }
                out += x
            case (.number(var x, var ux), .number(var y, var uy)):
                if ux != uy {
                    if ux.isEmpty && x == 0 { ux = uy }
                    else if uy.isEmpty && y == 0 { uy = ux }
                    else if let fx = angleToDegrees[ux], let fy = angleToDegrees[uy] {
                        x *= fx; y *= fy; ux = "deg"; uy = "deg"
                    } else { return nil }
                }
                var v = x + (y - x) * t
                if integer { v = v.rounded() }
                out += format(v) + ux
                sawNumber = true
            default:
                return nil
            }
        }
        return sawNumber ? out : nil
    }

    // MARK: colours (Color 4 §12: legacy sRGB, premultiplied)

    static func color(_ a: CSSValueParser.RGBA, _ b: CSSValueParser.RGBA, _ t: Double) -> String {
        func clamp(_ x: Double) -> Double { max(0, min(1, x)) }
        let aa = clamp(a.a), ba = clamp(b.a)
        let alpha = aa + (ba - aa) * t
        guard alpha > 0 else { return "rgba(0, 0, 0, 0)" }
        func channel(_ x: Double, _ y: Double) -> Int {
            let v = (clamp(x) * aa + (clamp(y) * ba - clamp(x) * aa) * t) / alpha
            return Int((max(0, min(1, v)) * 255).rounded())
        }
        let r = channel(a.r, b.r), g = channel(a.g, b.g), bl = channel(a.b, b.b)
        if alpha >= 1 { return "rgb(\(r), \(g), \(bl))" }
        return "rgba(\(r), \(g), \(bl), \(format(alpha)))"
    }

    #if canImport(UIKit) && !os(watchOS)
    static func colorString(_ c: Color?) -> String? {
        guard let c else { return nil }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        let ui = UIColor(c).resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        guard ui.getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        return "rgba(\(format(Double(r) * 255)), \(format(Double(g) * 255)), \(format(Double(b) * 255)), \(format(Double(a))))"
    }
    #else
    static func colorString(_ c: Color?) -> String? { nil }
    #endif

    // MARK: transforms (Transforms 1 §9, Transforms 2 §12)

    struct TFunction {
        var name: String
        var args: [String]
        var css: String { "\(name)(\(args.joined(separator: ", ")))" }
    }

    static func transformList(_ value: String) -> [TFunction]? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if v == "none" || v.isEmpty { return [] }
        var out: [TFunction] = []
        for comp in CSSValueParser.splitTopLevelComponents(v) {
            guard let open = comp.firstIndex(of: "("), comp.hasSuffix(")") else { return nil }
            let name = String(comp[..<open])
            let inner = String(comp[comp.index(after: open)..<comp.index(before: comp.endIndex)])
            let args = CSSValueParser.splitTopLevelCommaList(inner).map { $0.trimmingCharacters(in: .whitespaces) }
            out.append(TFunction(name: name, args: args))
        }
        return out
    }

    static func identity(like f: TFunction) -> TFunction? {
        switch f.name {
        case "translate": return TFunction(name: f.name, args: Array(repeating: "0px", count: max(1, f.args.count)))
        case "translatex", "translatey", "translatez": return TFunction(name: f.name, args: ["0px"])
        case "translate3d": return TFunction(name: f.name, args: ["0px", "0px", "0px"])
        case "scale": return TFunction(name: f.name, args: Array(repeating: "1", count: max(1, f.args.count)))
        case "scalex", "scaley", "scalez": return TFunction(name: f.name, args: ["1"])
        case "scale3d": return TFunction(name: f.name, args: ["1", "1", "1"])
        case "rotate", "rotatex", "rotatey", "rotatez": return TFunction(name: f.name, args: ["0deg"])
        case "rotate3d" where f.args.count == 4: return TFunction(name: f.name, args: Array(f.args.prefix(3)) + ["0deg"])
        case "skew": return TFunction(name: f.name, args: Array(repeating: "0deg", count: max(1, f.args.count)))
        case "skewx", "skewy": return TFunction(name: f.name, args: ["0deg"])
        case "matrix": return TFunction(name: f.name, args: ["1", "0", "0", "1", "0", "0"])
        case "matrix3d":
            return TFunction(name: f.name, args: ["1", "0", "0", "0", "0", "1", "0", "0", "0", "0", "1", "0", "0", "0", "0", "1"])
        default: return nil
        }
    }

    /// The 2D primitive a function shares with its relatives (Transforms 1 §9).
    static func primitive(_ f: TFunction) -> TFunction? {
        switch f.name {
        case "translate": return TFunction(name: "translate", args: [f.args.first ?? "0px", f.args.count > 1 ? f.args[1] : "0px"])
        case "translatex": return TFunction(name: "translate", args: [f.args.first ?? "0px", "0px"])
        case "translatey": return TFunction(name: "translate", args: ["0px", f.args.first ?? "0px"])
        case "scale": return TFunction(name: "scale", args: [f.args.first ?? "1", f.args.count > 1 ? f.args[1] : (f.args.first ?? "1")])
        case "scalex": return TFunction(name: "scale", args: [f.args.first ?? "1", "1"])
        case "scaley": return TFunction(name: "scale", args: ["1", f.args.first ?? "1"])
        case "skew": return TFunction(name: "skew", args: [f.args.first ?? "0deg", f.args.count > 1 ? f.args[1] : "0deg"])
        case "skewx": return TFunction(name: "skew", args: [f.args.first ?? "0deg", "0deg"])
        case "skewy": return TFunction(name: "skew", args: ["0deg", f.args.first ?? "0deg"])
        case "rotate", "rotatez": return TFunction(name: "rotate", args: [f.args.first ?? "0deg"])
        default: return nil
        }
    }

    static func transform(_ a: String, _ b: String, _ t: Double) -> String? {
        guard var la = transformList(a), var lb = transformList(b) else { return nil }
        if la.isEmpty && lb.isEmpty { return "none" }
        // Pad the shorter list with identity functions of the other's types.
        if la.count < lb.count {
            for f in lb[la.count...] { guard let id = identity(like: f) else { return matrixFallback(la, lb, t) }; la.append(id) }
        } else if lb.count < la.count {
            for f in la[lb.count...] { guard let id = identity(like: f) else { return matrixFallback(la, lb, t) }; lb.append(id) }
        }
        var out: [String] = []
        for (fa, fb) in zip(la, lb) {
            var x = fa, y = fb
            if x.name != y.name || x.args.count != y.args.count {
                guard let px = primitive(x), let py = primitive(y), px.name == py.name else {
                    return matrixFallback(la, lb, t)
                }
                x = px; y = py
            }
            var args: [String] = []
            for (ax, ay) in zip(x.args, y.args) {
                guard let v = generic(ax, ay, t, integer: false, allowCalc: false) else {
                    return matrixFallback(la, lb, t)
                }
                args.append(v)
            }
            out.append(TFunction(name: x.name, args: args).css)
        }
        return out.joined(separator: " ")
    }

    // 2D matrix decomposition (CSS Transforms 1, "Interpolation of 2D matrices").

    typealias M2 = [Double]   // a, b, c, d, e, f

    static func multiply(_ m: M2, _ n: M2) -> M2 {
        [m[0] * n[0] + m[2] * n[1], m[1] * n[0] + m[3] * n[1],
         m[0] * n[2] + m[2] * n[3], m[1] * n[2] + m[3] * n[3],
         m[0] * n[4] + m[2] * n[5] + m[4], m[1] * n[4] + m[3] * n[5] + m[5]]
    }

    static func matrix(of list: [TFunction]) -> M2? {
        func len(_ s: String) -> Double? {
            guard case .number(let v, let u)? = pieces(s).first, pieces(s).count == 1 else { return nil }
            if u == "px" || (u.isEmpty && v == 0) { return v }
            return nil
        }
        func num(_ s: String) -> Double? {
            guard case .number(let v, let u)? = pieces(s).first, pieces(s).count == 1, u.isEmpty else { return nil }
            return v
        }
        func angle(_ s: String) -> Double? {
            guard case .number(let v, let u)? = pieces(s).first, pieces(s).count == 1 else { return nil }
            if u.isEmpty && v == 0 { return 0 }
            guard let f = angleToDegrees[u] else { return nil }
            return v * f * .pi / 180
        }
        var m: M2 = [1, 0, 0, 1, 0, 0]
        for f in list {
            let n: M2
            switch f.name {
            case "translate", "translatex", "translatey":
                guard let p = primitive(f), let x = len(p.args[0]), let y = len(p.args[1]) else { return nil }
                n = [1, 0, 0, 1, x, y]
            case "scale", "scalex", "scaley":
                guard let p = primitive(f), let x = num(p.args[0]), let y = num(p.args[1]) else { return nil }
                n = [x, 0, 0, y, 0, 0]
            case "rotate", "rotatez":
                guard let r = angle(f.args.first ?? "") else { return nil }
                n = [cos(r), sin(r), -sin(r), cos(r), 0, 0]
            case "skew", "skewx", "skewy":
                guard let p = primitive(f), let ax = angle(p.args[0]), let ay = angle(p.args[1]) else { return nil }
                n = [1, tan(ay), tan(ax), 1, 0, 0]
            case "matrix":
                let v = f.args.compactMap { a -> Double? in
                    guard case .number(let x, _)? = pieces(a).first else { return nil }
                    return x
                }
                guard v.count == 6 else { return nil }
                n = v
            default:
                return nil
            }
            m = multiply(m, n)
        }
        return m
    }

    struct Decomposed { var tx, ty, sx, sy, angle, m11, m12, m21, m22: Double }

    static func decompose(_ m: M2) -> Decomposed? {
        var row0x = m[0], row0y = m[1], row1x = m[2], row1y = m[3]
        var sx = (row0x * row0x + row0y * row0y).squareRoot()
        var sy = (row1x * row1x + row1y * row1y).squareRoot()
        let det = row0x * row1y - row0y * row1x
        if det < 0 {
            if row0x < row1y { sx = -sx } else { sy = -sy }
        }
        if sx != 0 { row0x /= sx; row0y /= sx }
        if sy != 0 { row1x /= sy; row1y /= sy }
        var angle = atan2(row0y, row0x)
        if angle != 0 {
            let sn = -row0y, cs = row0x
            let m11 = row0x, m12 = row0y, m21 = row1x, m22 = row1y
            row0x = cs * m11 + sn * m21
            row0y = cs * m12 + sn * m22
            row1x = -sn * m11 + cs * m21
            row1y = -sn * m12 + cs * m22
        }
        angle = angle * 180 / .pi
        return Decomposed(tx: m[4], ty: m[5], sx: sx, sy: sy, angle: angle,
                          m11: row0x, m12: row0y, m21: row1x, m22: row1y)
    }

    static func matrixFallback(_ la: [TFunction], _ lb: [TFunction], _ t: Double) -> String? {
        guard let ma = matrix(of: la), let mb = matrix(of: lb),
              var a = decompose(ma), var b = decompose(mb) else { return nil }
        if (a.sx < 0 && b.sy < 0) || (a.sy < 0 && b.sx < 0) {
            a.sx = -a.sx; a.sy = -a.sy
            a.angle += a.angle < 0 ? 180 : -180
        }
        if a.angle == 0 { a.angle = 360 }
        if b.angle == 0 { b.angle = 360 }
        if abs(a.angle - b.angle) > 180 {
            if a.angle > b.angle { a.angle -= 360 } else { b.angle -= 360 }
        }
        func l(_ x: Double, _ y: Double) -> Double { x + (y - x) * t }
        let d = Decomposed(tx: l(a.tx, b.tx), ty: l(a.ty, b.ty), sx: l(a.sx, b.sx), sy: l(a.sy, b.sy),
                           angle: l(a.angle, b.angle), m11: l(a.m11, b.m11), m12: l(a.m12, b.m12),
                           m21: l(a.m21, b.m21), m22: l(a.m22, b.m22))
        // Recompose (row-vector 4x4 form, 2D part).
        var m00 = d.m11, m01 = d.m12, m10 = d.m21, m11 = d.m22
        let m30 = d.tx * d.m11 + d.ty * d.m21
        let m31 = d.tx * d.m12 + d.ty * d.m22
        let r = d.angle * .pi / 180
        let cs = cos(r), sn = sin(r)
        let n00 = cs * m00 + sn * m10, n01 = cs * m01 + sn * m11
        let n10 = -sn * m00 + cs * m10, n11 = -sn * m01 + cs * m11
        m00 = n00 * d.sx; m01 = n01 * d.sx; m10 = n10 * d.sy; m11 = n11 * d.sy
        return "matrix(\([m00, m01, m10, m11, m30, m31].map { format($0) }.joined(separator: ", ")))"
    }
}
