import Foundation
import CoreGraphics

// MARK: - CSS Grid 2 §11-§12: the grid sizing algorithm
//
// One implementation of §12.3 "Track Sizing Algorithm" serves both axes and the container's own intrinsic widths:
//
//   §12.4 initialize base sizes and growth limits,
//   §12.5 resolve intrinsic track sizes (step 2 single-span items, step 3
//         spanning items by span size with §12.5.1 "distribute extra space",
//         step 4 items crossing flexible tracks, step 5 infinite limits),
//   §12.6 maximize tracks,
//   §12.7 expand flexible tracks (§12.7.1 "find the size of an fr"),
//   §12.8 stretch `auto` tracks.
//
// The tracks are read straight from the `CSSGridTrackSize` values the grid
// plan holds (`GridAxisPlan.track(_:)`), so `min-content`, `max-content`,
// `fit-content()`, `minmax(<len>, max-content)` and `minmax(auto, 1fr)` are
// all distinct here (the legacy `CSSGridTrack` has one `.contentSized` case).
// Nothing in this file recurses into layout: item contributions come in
// through a closure.

extension CSSLayoutEngine {

    /// §12.3: the grid container is being sized under a min-content or
    /// max-content constraint (its own intrinsic size, or an indefinite axis).
    enum GridSizingConstraint { case none, minContent, maxContent }

    /// Which size contribution (§12.4 / Sizing 3 §5.2) of an item.
    enum GridContribution: Int { case minimum = 0, minContent = 1, maxContent = 2 }

    /// One grid track during sizing (§11.1 / §12.4).
    struct GridSizingTrack {
        enum MinFn: Equatable { case fixed(CGFloat), minContent, maxContent, auto }
        enum MaxFn: Equatable {
            case fixed(CGFloat), minContent, maxContent, auto, flex(CGFloat), fitContent(CGFloat)
        }
        var minFn: MinFn
        var maxFn: MaxFn
        var base: CGFloat
        var limit: CGFloat
        var infinitelyGrowable = false

        /// §12.4: a fixed min is the initial base size (else 0); a fixed max
        /// the initial growth limit (else infinity), never below the base.
        init(minFn: MinFn, maxFn: MaxFn) {
            self.minFn = minFn
            self.maxFn = maxFn
            if case .fixed(let v) = minFn { base = v } else { base = 0 }
            if case .fixed(let v) = maxFn { limit = Swift.max(v, base) } else { limit = .infinity }
        }

        var flexFactor: CGFloat? { if case .flex(let f) = maxFn { return f }; return nil }
        var isFlexible: Bool { flexFactor != nil }
        var hasIntrinsicMin: Bool { if case .fixed = minFn { return false }; return true }
        var hasIntrinsicMax: Bool {
            switch maxFn { case .fixed, .flex: return false; default: return true }
        }
        /// `max-content`, `auto` and `fit-content()` maxima (§12.5 step 3).
        var hasMaxContentMax: Bool {
            switch maxFn { case .maxContent, .auto, .fitContent: return true; default: return false }
        }
        var hasAutoMax: Bool { maxFn == .auto }
        var fitContentArg: CGFloat? { if case .fitContent(let a) = maxFn { return a }; return nil }
        /// The fixed (or `fit-content()`) maximum an item's contribution is
        /// limited by (§12.5 "limited contribution").
        var limitingMax: CGFloat? {
            switch maxFn {
            case .fixed(let v): return v
            case .fitContent(let a): return a
            default: return nil
            }
        }
    }

    /// An item's span in the axis being sized (final track indices).
    struct GridSizingItem {
        var start: Int
        var span: Int
    }

    /// §11.1: the sizing functions of one `<track-size>`, percentages against
    /// `base` (nil = indefinite: a percentage behaves as `auto`, §7.2.1).
    static func gridSizingTrack(_ t: CSSGridTrackSize, base: CGFloat?) -> GridSizingTrack {
        if let fc = t.fitContent {
            if let arg = fc.px(base: base) {
                return GridSizingTrack(minFn: .auto, maxFn: .fitContent(Swift.max(0, arg)))
            }
            return GridSizingTrack(minFn: .auto, maxFn: .maxContent)
        }
        let minFn: GridSizingTrack.MinFn
        switch t.min {
        case .length, .percent, .calc:
            minFn = t.min.px(base: base).map { .fixed(Swift.max(0, $0)) } ?? .auto
        case .minContent: minFn = .minContent
        case .maxContent: minFn = .maxContent
        case .auto, .flex: minFn = .auto
        }
        let maxFn: GridSizingTrack.MaxFn
        switch t.max {
        case .length, .percent, .calc:
            maxFn = t.max.px(base: base).map { .fixed(Swift.max(0, $0)) } ?? .auto
        case .flex(let f): maxFn = .flex(Swift.max(0, f))
        case .minContent: maxFn = .minContent
        case .maxContent: maxFn = .maxContent
        case .auto: maxFn = .auto
        }
        return GridSizingTrack(minFn: minFn, maxFn: maxFn)
    }

    /// The same for the legacy flat track (subgridded axes hand their parent's
    /// sizes down as `.fixed` / `.auto`).
    static func gridSizingTrack(legacy t: CSSGridTrack) -> GridSizingTrack {
        switch t {
        case .fixed(let px): return GridSizingTrack(minFn: .fixed(px), maxFn: .fixed(px))
        case .fractional(let f): return GridSizingTrack(minFn: .auto, maxFn: .flex(f))
        case .auto: return GridSizingTrack(minFn: .auto, maxFn: .auto)
        case .contentSized: return GridSizingTrack(minFn: .maxContent, maxFn: .maxContent)
        case .minmax(let lo, let hi):
            switch hi {
            case .fixed(let v): return GridSizingTrack(minFn: .fixed(lo), maxFn: .fixed(v))
            case .fractional(let f): return GridSizingTrack(minFn: .fixed(lo), maxFn: .flex(f))
            case .auto: return GridSizingTrack(minFn: .fixed(lo), maxFn: .auto)
            }
        }
    }

    // MARK: §12.3 the track sizing algorithm

    /// Runs §12.4-§12.8 over `tracks` (their base sizes are the used sizes
    /// afterwards). `available` is the available grid space in this axis
    /// (nil = indefinite); `stretchBasis` is the space §12.8 stretches `auto`
    /// tracks into when `available` is nil (a definite min size, §12.8);
    /// `stretchAuto` is false unless the content-distribution property is
    /// `normal`/`stretch`.
    @inline(never)
    func gridSizeTracks(_ tracks: inout [GridSizingTrack], items: [GridSizingItem], gap: CGFloat,
                        available: CGFloat?, constraint: GridSizingConstraint,
                        stretchAuto: Bool, stretchBasis: CGFloat?,
                        contribution: (Int, GridContribution) -> CGFloat) {
        let n = tracks.count
        guard n > 0 else { return }
        let eps: CGFloat = 0.0001

        var cache = [CGFloat](repeating: .nan, count: items.count * 3)
        func contrib(_ i: Int, _ k: GridContribution) -> CGFloat {
            let slot = i * 3 + k.rawValue
            if cache[slot].isNaN { cache[slot] = Swift.max(0, contribution(i, k)) }
            return cache[slot]
        }
        func range(_ i: Int) -> Range<Int> {
            let s = Swift.min(Swift.max(0, items[i].start), n)
            return s..<Swift.min(n, s + Swift.max(1, items[i].span))
        }
        func crossesFlexible(_ i: Int) -> Bool { range(i).contains { tracks[$0].isFlexible } }
        func gapsIn(_ i: Int) -> CGFloat { gap * CGFloat(Swift.max(0, range(i).count - 1)) }
        /// §12.5: the min-/max-content contribution limited by the spanned
        /// tracks' fixed (or fit-content) maxima, floored by the minimum.
        func limited(_ i: Int, _ k: GridContribution) -> CGFloat {
            var c = contrib(i, k)
            var cap: CGFloat = gapsIn(i)
            var allFixed = true
            for t in range(i) {
                if let m = tracks[t].limitingMax { cap += m } else { allFixed = false; break }
            }
            if allFixed { c = Swift.min(c, cap) }
            return Swift.max(c, contrib(i, .minimum))
        }

        // ---- §12.5 step 2: single-span items in non-flexible tracks --------
        var limitAcc = [CGFloat](repeating: -1, count: n)
        for i in items.indices where range(i).count == 1 {
            let t = range(i).lowerBound
            guard !tracks[t].isFlexible else { continue }
            switch tracks[t].minFn {
            case .minContent: tracks[t].base = Swift.max(tracks[t].base, contrib(i, .minContent))
            case .maxContent: tracks[t].base = Swift.max(tracks[t].base, contrib(i, .maxContent))
            case .auto:
                let v = constraint == .none ? contrib(i, .minimum) : limited(i, .minContent)
                tracks[t].base = Swift.max(tracks[t].base, v)
            case .fixed: break
            }
            switch tracks[t].maxFn {
            case .minContent: limitAcc[t] = Swift.max(limitAcc[t], contrib(i, .minContent))
            case .maxContent, .auto, .fitContent:
                limitAcc[t] = Swift.max(limitAcc[t], contrib(i, .maxContent))
            case .fixed, .flex: break
            }
        }
        for t in 0..<n {
            if limitAcc[t] >= 0 {
                var v = limitAcc[t]
                if let arg = tracks[t].fitContentArg { v = Swift.min(v, arg) }
                tracks[t].limit = v
            }
            if tracks[t].limit < tracks[t].base { tracks[t].limit = tracks[t].base }
        }

        // ---- §12.5.1 distribute extra space -------------------------------
        func spread(_ space: CGFloat, caps: [CGFloat], weights: [CGFloat]?, into inc: inout [CGFloat]) -> CGFloat {
            var remaining = space
            var active = inc.indices.filter { caps[$0] - inc[$0] > eps }
            var guardCount = 0
            while remaining > eps, !active.isEmpty, guardCount < 64 {
                guardCount += 1
                let wsum = weights.map { w in active.reduce(CGFloat(0)) { $0 + w[$1] } } ?? CGFloat(active.count)
                guard wsum > eps else { break }
                var next: [Int] = []
                var taken: CGFloat = 0
                for k in active {
                    let share = remaining * (weights?[k] ?? 1) / wsum
                    let room = caps[k] - inc[k]
                    let take = Swift.min(share, room)
                    inc[k] += take
                    taken += take
                    if room - take > eps { next.append(k) }
                }
                remaining -= taken
                if next.count == active.count { break }
                active = next
            }
            return Swift.max(0, remaining)
        }

        func distribute(_ group: [Int], toLimits: Bool, markGrowable: Bool = false,
                        affected: (GridSizingTrack) -> Bool,
                        size: (Int) -> CGFloat,
                        beyond: (GridSizingTrack) -> Bool,
                        flexWeighted: Bool = false) {
            var planned = [CGFloat](repeating: 0, count: n)
            var touched = [Bool](repeating: false, count: n)
            for i in group {
                let r = range(i)
                let aff = r.filter { affected(tracks[$0]) }
                guard !aff.isEmpty else { continue }
                for t in aff { touched[t] = true }
                var used = gapsIn(i)
                for t in r {
                    let tr = tracks[t]
                    used += toLimits ? (tr.limit.isFinite ? tr.limit : tr.base) : tr.base
                }
                var space = size(i) - used
                guard space > eps else { continue }
                var inc = [CGFloat](repeating: 0, count: aff.count)
                if flexWeighted {
                    // §12.5 step 4: by the ratio of the flex factors (a sum
                    // below 1 hands that share out by ratio, the rest equally).
                    let f = aff.map { tracks[$0].flexFactor ?? 0 }
                    let sum = f.reduce(0, +)
                    let w = sum >= 1 ? f.map { $0 / sum } : f.map { $0 + (1 - sum) / CGFloat(aff.count) }
                    let caps = aff.map { t -> CGFloat in
                        let tr = tracks[t]
                        return tr.limit.isFinite ? Swift.max(0, tr.limit - tr.base) : .infinity
                    }
                    space = spread(space, caps: caps, weights: w, into: &inc)
                    if space > eps {
                        _ = spread(space, caps: [CGFloat](repeating: .infinity, count: aff.count),
                                   weights: w, into: &inc)
                    }
                } else {
                    // Up to the limits.
                    let caps = aff.map { t -> CGFloat in
                        let tr = tracks[t]
                        if toLimits {
                            let cur = tr.limit.isFinite ? tr.limit : tr.base
                            if tr.limit.isFinite && !tr.infinitelyGrowable { return 0 }
                            if let arg = tr.fitContentArg { return Swift.max(0, arg - cur) }
                            return .infinity
                        }
                        var lim = tr.limit
                        if let arg = tr.fitContentArg { lim = Swift.min(lim, arg) }
                        return lim.isFinite ? Swift.max(0, lim - tr.base) : .infinity
                    }
                    space = spread(space, caps: caps, weights: nil, into: &inc)
                    // Beyond the limits.
                    if space > eps {
                        var targets = aff.indices.filter { beyond(tracks[aff[$0]]) }
                        if targets.isEmpty { targets = Array(aff.indices) }
                        var sub = targets.map { inc[$0] }
                        var subCaps = targets.map { k -> CGFloat in
                            // A fit-content() track grows like max-content only
                            // up to its argument (§12.5.1).
                            guard !toLimits, let arg = tracks[aff[k]].fitContentArg else { return .infinity }
                            return Swift.max(sub[targets.firstIndex(of: k)!], arg - tracks[aff[k]].base)
                        }
                        space = spread(space, caps: subCaps, weights: nil, into: &sub)
                        if space > eps {
                            subCaps = [CGFloat](repeating: .infinity, count: targets.count)
                            _ = spread(space, caps: subCaps, weights: nil, into: &sub)
                        }
                        for (j, k) in targets.enumerated() { inc[k] = sub[j] }
                    }
                }
                for (k, t) in aff.enumerated() { planned[t] = Swift.max(planned[t], inc[k]) }
            }
            for t in 0..<n where touched[t] {
                if toLimits {
                    if tracks[t].limit.isFinite {
                        tracks[t].limit += planned[t]
                    } else {
                        tracks[t].limit = tracks[t].base + planned[t]
                        if markGrowable { tracks[t].infinitelyGrowable = true }
                    }
                } else {
                    tracks[t].base += planned[t]
                }
            }
        }

        func floorLimits() {
            for t in 0..<n where tracks[t].limit < tracks[t].base { tracks[t].limit = tracks[t].base }
        }

        // ---- §12.5 step 3: spanning items, by span size --------------------
        var bySpan: [Int: [Int]] = [:]
        var flexItems: [Int] = []
        for i in items.indices {
            let c = range(i).count
            if crossesFlexible(i) { flexItems.append(i); continue }
            if c > 1 { bySpan[c, default: []].append(i) }
        }
        for span in bySpan.keys.sorted() {
            let group = bySpan[span]!
            // 1. intrinsic minimums
            distribute(group, toLimits: false,
                       affected: { $0.hasIntrinsicMin },
                       size: { constraint == .none ? contrib($0, .minimum) : limited($0, .minContent) },
                       beyond: { $0.hasIntrinsicMax })
            // 2. content-based minimums
            distribute(group, toLimits: false,
                       affected: { $0.minFn == .minContent || $0.minFn == .maxContent },
                       size: { contrib($0, .minContent) },
                       beyond: { $0.hasIntrinsicMax })
            // 3. max-content minimums
            if constraint == .maxContent {
                distribute(group, toLimits: false,
                           affected: { $0.minFn == .auto || $0.minFn == .maxContent },
                           size: { limited($0, .maxContent) },
                           beyond: { $0.hasMaxContentMax })
            } else {
                distribute(group, toLimits: false,
                           affected: { $0.minFn == .maxContent },
                           size: { contrib($0, .maxContent) },
                           beyond: { $0.hasMaxContentMax })
            }
            // 4.
            floorLimits()
            // 5. intrinsic maximums
            distribute(group, toLimits: true, markGrowable: true,
                       affected: { $0.hasIntrinsicMax },
                       size: { contrib($0, .minContent) },
                       beyond: { _ in true })
            // 6. max-content maximums
            distribute(group, toLimits: true,
                       affected: { $0.hasMaxContentMax },
                       size: { contrib($0, .maxContent) },
                       beyond: { _ in true })
            for t in 0..<n { tracks[t].infinitelyGrowable = false }
        }

        // ---- §12.5 step 4: items crossing flexible tracks ------------------
        if !flexItems.isEmpty {
            distribute(flexItems, toLimits: false,
                       affected: { $0.isFlexible && $0.hasIntrinsicMin },
                       size: { constraint == .none ? contrib($0, .minimum) : limited($0, .minContent) },
                       beyond: { _ in true }, flexWeighted: true)
            distribute(flexItems, toLimits: false,
                       affected: { $0.isFlexible && ($0.minFn == .minContent || $0.minFn == .maxContent) },
                       size: { contrib($0, .minContent) },
                       beyond: { _ in true }, flexWeighted: true)
            if constraint == .maxContent {
                distribute(flexItems, toLimits: false,
                           affected: { $0.isFlexible && ($0.minFn == .auto || $0.minFn == .maxContent) },
                           size: { limited($0, .maxContent) },
                           beyond: { _ in true }, flexWeighted: true)
            } else {
                distribute(flexItems, toLimits: false,
                           affected: { $0.isFlexible && $0.minFn == .maxContent },
                           size: { contrib($0, .maxContent) },
                           beyond: { _ in true }, flexWeighted: true)
            }
            floorLimits()
        }

        // ---- §12.5 step 5 --------------------------------------------------
        for t in 0..<n where !tracks[t].limit.isFinite { tracks[t].limit = tracks[t].base }

        let gaps = gap * CGFloat(n - 1)
        func baseSum() -> CGFloat { tracks.reduce(0) { $0 + $1.base } + gaps }

        // ---- §12.6 maximize tracks -----------------------------------------
        if constraint == .maxContent || available == nil {
            if constraint != .minContent {
                for t in 0..<n { tracks[t].base = tracks[t].limit }
            }
        } else if constraint == .none, let avail = available {
            let free = avail - baseSum()
            if free > eps {
                var inc = [CGFloat](repeating: 0, count: n)
                let caps = tracks.map { Swift.max(0, $0.limit - $0.base) }
                _ = spread(free, caps: caps, weights: nil, into: &inc)
                for t in 0..<n { tracks[t].base += inc[t] }
            }
        }

        // ---- §12.7 expand flexible tracks ----------------------------------
        if constraint != .minContent, tracks.contains(where: { $0.isFlexible }) {
            var fr: CGFloat = 0
            if constraint == .none, let avail = available {
                if avail - baseSum() > eps {
                    fr = gridFindFrSize(tracks, indices: Array(0..<n), space: avail - gaps)
                }
            } else {
                // §12.7.2: an indefinite free space.
                for t in tracks {
                    guard let f = t.flexFactor else { continue }
                    fr = Swift.max(fr, f > 1 ? t.base / f : t.base)
                }
                for i in items.indices where crossesFlexible(i) {
                    fr = Swift.max(fr, gridFindFrSize(tracks, indices: Array(range(i)),
                                                      space: contrib(i, .maxContent) - gapsIn(i)))
                }
            }
            if fr > 0 {
                for t in 0..<n {
                    if let f = tracks[t].flexFactor, fr * f > tracks[t].base { tracks[t].base = fr * f }
                }
            }
        }

        // ---- §12.8 stretch auto tracks -------------------------------------
        if stretchAuto, constraint == .none {
            let space = available ?? stretchBasis
            if let space {
                let free = space - baseSum()
                let autos = (0..<n).filter { tracks[$0].hasAutoMax }
                if free > eps, !autos.isEmpty {
                    let share = free / CGFloat(autos.count)
                    for t in autos { tracks[t].base += share }
                }
            }
        }
    }

    /// §12.7.1 "find the size of an fr": leftover space over the flex factors
    /// (their sum floored at 1), restarting with every flexible track whose
    /// base size exceeds its share treated as inflexible.
    func gridFindFrSize(_ tracks: [GridSizingTrack], indices: [Int], space: CGFloat) -> CGFloat {
        var inflexible = Set<Int>()
        var hypothetical: CGFloat = 0
        for _ in 0...indices.count {
            var leftover = space
            var flexSum: CGFloat = 0
            for t in indices {
                if let f = tracks[t].flexFactor, !inflexible.contains(t) { flexSum += f }
                else { leftover -= tracks[t].base }
            }
            guard flexSum > 0 else { return hypothetical }
            hypothetical = leftover / Swift.max(1, flexSum)
            var changed = false
            for t in indices {
                if let f = tracks[t].flexFactor, !inflexible.contains(t), hypothetical * f < tracks[t].base {
                    inflexible.insert(t)
                    changed = true
                }
            }
            if !changed { return Swift.max(0, hypothetical) }
        }
        return Swift.max(0, hypothetical)
    }
}

// `CSSAlignSafety` and `StyleResolver.copyGridProperty` (the cascade's copy of the grid properties) live in Style/
// (Style/CSSAlignSafety.swift, Style/CSSGridCascade.swift): ResolvedStyle and StyleResolver use them and Style must not
// depend on Layout.
