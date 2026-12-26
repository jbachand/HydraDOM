//
//  CSSScrollSnap.swift
//
//  CSS Scroll Snap 1 for the viewport (scroll snapping). The root element's `scroll-snap-type` makes the viewport a
//  snap container (§3: the root's value applies to the viewport, `body`'s does not). Its snap areas are the boxes with
//  `scroll-snap-align` whose nearest scroll container is the viewport (no element scroller in between; fixed boxes
//  count, at their scroll-0 position, as in WebKit). Each area gives one snap position per axis from its (transformed)
//  border box grown by `scroll-margin`, aligned in the snapport (the viewport shrunk by the root's `scroll-padding`).
//
//  Choosing a position is WebKit's `ScrollSnapOffsetsInfo::closestSnapOffset`:
//  1. a `scroll-snap-stop: always` position strictly between where the scroll started (for a fling:
//     the snap position it last rested on, `flingOriginY`) and where it would end stops it;
//  2. an area larger than the snapport that holds the whole destination viewport is free
//     scrolling (no snap);
//  3. otherwise the positions before and after the destination; `proximity` drops those farther
//     than 0.3 of the snapport; with velocity the one in its direction, without the closer one.
//
//  Users: the page `ScrollView`'s fling (`PageScrollSnapBehavior`, phone; the watch's crown/drag), script scrolls of
//  the viewport (`CSSOMViewGeometry.setRootScroll`) and the re-snap after a layout (`PageEngine` / watch model). Data
//  is plain values so every thread can read it: `RootScrollSnap.current` is the published page's, behind a lock.
//

import Foundation
import CoreGraphics

/// Snap positions of the viewport for one layout.
nonisolated struct ScrollSnapInfo: Sendable, Equatable {
    struct Position: Sendable, Equatable {
        /// Scroll offset (CSS px, unclamped) that aligns the area.
        var offset: CGFloat
        var stopAlways: Bool
        /// The area grown by `scroll-margin`, on this axis (document CSS px).
        var areaStart: CGFloat
        var areaEnd: CGFloat
        var nodeID: UUID
    }
    var vertical: Bool
    var horizontal: Bool
    var mandatory: Bool
    var positionsY: [Position] = []
    var positionsX: [Position] = []
    /// The snapport (viewport minus `scroll-padding`) size, CSS px.
    var snapport: CGSize
}

nonisolated enum CSSScrollSnap {
    /// `HYDRADOM_SCROLL_SNAP_ROOT=0`: no viewport snapping (the old behaviour).
    static let rootEnabled = ProcessInfo.processInfo.environment["HYDRADOM_SCROLL_SNAP_ROOT"] != "0"
    /// `HYDRADOM_SCROLL_SNAP_DEBUG=1`: `[ScrollSnap] …` lines.
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_SCROLL_SNAP_DEBUG"] == "1"

    /// The viewport's snap info, or nil when the root has no `scroll-snap-type`.
    static func rootInfo(document: HNode, styles: [UUID: ResolvedStyle], rects: [UUID: CGRect],
                         visualRects: [UUID: CGRect], fixedNodeIDs: Set<UUID>, viewport: CGSize) -> ScrollSnapInfo? {
        guard rootEnabled,
              let html = document.children.first(where: { $0.nodeType == .element && ($0.tagName ?? "").lowercased() == "html" }),
              let rootStyle = styles[html.id] else { return nil }
        let vertical: Bool, horizontal: Bool, strictness: CSSScrollSnapStrictness
        switch rootStyle.scrollSnapType {
        case .none: return nil
        case .y(let s), .block(let s): (vertical, horizontal, strictness) = (true, false, s)
        case .x(let s), .inline(let s): (vertical, horizontal, strictness) = (false, true, s)
        case .both(let s): (vertical, horizontal, strictness) = (true, true, s)
        }
        let pad = rootStyle.scrollPadding.used(port: viewport)
        let port = CGSize(width: max(0, viewport.width - pad.left - pad.right), height: max(0, viewport.height - pad.top - pad.bottom))
        var info = ScrollSnapInfo(vertical: vertical, horizontal: horizontal, mandatory: strictness == .mandatory, snapport: port)
        // `body` is a scroll container of its own only when the root's overflow did not take its value (CSS Overflow 3 §3.3).
        let rootOverflowVisible = rootStyle.computedOverflowX == .visible && rootStyle.computedOverflowY == .visible
        var stack: [HNode] = html.flatTreeChildren.reversed()
        var visited = 0
        while let n = stack.popLast() {
            visited += 1
            if visited > 200_000 { break }
            guard n.nodeType == .element, let st = styles[n.id] else { continue }
            // `position: fixed` boxes are areas too, at their laid-out (scroll 0) position: WebKit's
            // `updateSnapOffsetsForScrollableArea` collects them (measured: a fixed box at viewport y 680 is a
            // snap position at 670 with a 10px scroll-padding).
            if st.display == .none { continue }
            if st.scrollSnapAlign != .none || st.scrollSnapAlignInline != .none, let r = visualRects[n.id] ?? rects[n.id] {
                let m = st.scrollMargin.used(port: .zero)
                let area = CGRect(x: r.minX - m.left, y: r.minY - m.top,
                                  width: r.width + m.left + m.right, height: r.height + m.top + m.bottom)
                func offset(_ align: CSSScrollSnapAlign, _ lo: CGFloat, _ hi: CGFloat, _ padLo: CGFloat, _ len: CGFloat) -> CGFloat {
                    switch align {
                    case .end: return hi - padLo - len
                    case .center: return (lo + hi) / 2 - padLo - len / 2
                    default: return lo - padLo
                    }
                }
                if vertical, st.scrollSnapAlign != .none {
                    info.positionsY.append(.init(offset: offset(st.scrollSnapAlign, area.minY, area.maxY, pad.top, port.height),
                                                 stopAlways: st.scrollSnapStopAlways, areaStart: area.minY, areaEnd: area.maxY, nodeID: n.id))
                }
                if horizontal, st.scrollSnapAlignInline != .none {
                    info.positionsX.append(.init(offset: offset(st.scrollSnapAlignInline, area.minX, area.maxX, pad.left, port.width),
                                                 stopAlways: st.scrollSnapStopAlways, areaStart: area.minX, areaEnd: area.maxX, nodeID: n.id))
                }
            }
            let isBody = n.parent == html && (n.tagName ?? "").lowercased() == "body"
            let scroller = st.isScrollContainer || (st.computedOverflowY != .visible && st.computedOverflowY != .clip)
            if scroller && !(isBody && rootOverflowVisible) { continue }   // its descendants snap in it, not in the viewport
            stack.append(contentsOf: n.flatTreeChildren.reversed())
        }
        info.positionsY.sort { $0.offset < $1.offset }
        info.positionsX.sort { $0.offset < $1.offset }
        return info
    }

    /// Where a scroll on one axis comes to rest. `destination` = where it would end without snapping,
    /// `origin` = where it started (nil: no direction, e.g. a re-snap), `velocity` = its direction (0 = none),
    /// `maxOffset` = the scrollable range's end. Returns the position's offset (clamped) and node, or
    /// (destination, nil) for no snap.
    static func closest(_ positions: [ScrollSnapInfo.Position], destination: CGFloat, origin: CGFloat?, velocity: CGFloat,
                        portLength: CGFloat, maxOffset: CGFloat, mandatory: Bool) -> (offset: CGFloat, nodeID: UUID?) {
        guard !positions.isEmpty else { return (destination, nil) }
        let clampedMax = max(0, maxOffset)
        func clamp(_ v: CGFloat) -> CGFloat { min(max(0, v), clampedMax) }
        // 1. scroll-snap-stop: always between the origin and the destination.
        if let origin {
            if destination > origin + 1 {
                if let p = positions.first(where: { $0.stopAlways && clamp($0.offset) > origin + 1 && clamp($0.offset) < destination - 0.5 }) {
                    return (clamp(p.offset), p.nodeID)
                }
            } else if destination < origin - 1 {
                if let p = positions.last(where: { $0.stopAlways && clamp($0.offset) < origin - 1 && clamp($0.offset) > destination + 0.5 }) {
                    return (clamp(p.offset), p.nodeID)
                }
            }
        }
        // 2. An area larger than the snapport that covers the destination viewport: scroll freely inside it.
        if positions.contains(where: { $0.areaEnd - $0.areaStart > portLength + 1
                                        && destination >= $0.areaStart - 0.5 && destination + portLength <= $0.areaEnd + 0.5 }) {
            return (destination, nil)
        }
        // 3. Before / after the destination.
        var previous: (CGFloat, UUID)?, next: (CGFloat, UUID)?
        for p in positions {
            let o = clamp(p.offset)
            if o <= destination + 0.5 { if previous == nil || o >= previous!.0 { previous = (o, p.nodeID) } }
            if o >= destination - 0.5 { if next == nil || o < next!.0 { next = (o, p.nodeID) } }
        }
        if !mandatory {
            let near = portLength * 0.3
            if let p = previous, abs(p.0 - destination) > near { previous = nil }
            if let n = next, abs(n.0 - destination) > near { next = nil }
        }
        switch (previous, next) {
        case (nil, nil): return (destination, nil)
        case (let p?, nil): return (p.0, p.1)
        case (nil, let n?): return (n.0, n.1)
        case (let p?, let n?):
            if abs(velocity) < 0.0001 { return abs(p.0 - destination) <= abs(n.0 - destination) ? (p.0, p.1) : (n.0, n.1) }
            return velocity < 0 ? (p.0, p.1) : (n.0, n.1)
        }
    }

    /// Where a fling "started" for the snap-stop rule: WebKit iOS (`RemoteScrollingCoordinatorProxyIOS::
    /// adjustTargetContentOffsetForSnapping`) measures from the snap position the viewport last came to rest on (its
    /// current snap index), not from the release point; without one, from where the finger let go.
    static func flingOriginY(_ info: ScrollSnapInfo, current: CGFloat, maxOffset: CGFloat) -> CGFloat {
        guard let last = RootScrollSnap.current.flingNodeID, let p = info.positionsY.first(where: { $0.nodeID == last }) else { return current }
        return min(max(0, p.offset), max(0, maxOffset))
    }

    /// The vertical rest position for the viewport (the only axis the page scroll view snaps).
    static func closestY(_ info: ScrollSnapInfo, destination: CGFloat, origin: CGFloat?, velocity: CGFloat, maxOffset: CGFloat) -> (offset: CGFloat, nodeID: UUID?) {
        guard info.vertical else { return (destination, nil) }
        return closest(info.positionsY, destination: destination, origin: origin, velocity: velocity,
                       portLength: info.snapport.height, maxOffset: maxOffset, mandatory: info.mandatory)
    }
}

/// The published page's viewport snap info, shared by the page thread (script scrolls) and main (flings,
/// re-snap). `activeNodeID` = the area the viewport last snapped to (WebKit re-snaps to it after a layout).
nonisolated final class RootScrollSnap: @unchecked Sendable {
    static let current = RootScrollSnap()
    private let lock = NSLock()
    private var _info: ScrollSnapInfo?
    private var _active: UUID?
    private var _generation = 0

    var info: ScrollSnapInfo? { lock.lock(); defer { lock.unlock() }; return _info }
    var activeNodeID: UUID? {
        get { lock.lock(); defer { lock.unlock() }; return _active }
        set { lock.lock(); _active = newValue; lock.unlock() }
    }
    /// The area the last *fling* snapped to (WebKit's current snap index: the snap-stop origin of the next
    /// fling, `CSSScrollSnap.flingOriginY`). A script scroll clears it (measured: a fling after script scrolls
    /// measures from its release point).
    private var _fling: UUID?
    var flingNodeID: UUID? {
        get { lock.lock(); defer { lock.unlock() }; return _fling }
        set { lock.lock(); _fling = newValue; lock.unlock() }
    }
    /// A fling came to rest on `id` (nil = unsnapped).
    func noteFling(_ id: UUID?) { lock.lock(); _active = id; _fling = id; lock.unlock() }
    /// A script scroll came to rest on `id` (nil = unsnapped).
    func noteScriptScroll(_ id: UUID?) { lock.lock(); _active = id; _fling = nil; lock.unlock() }
    /// Bumped by every `publish` that changed the info.
    var generation: Int { lock.lock(); defer { lock.unlock() }; return _generation }

    /// True when the info changed.
    @discardableResult
    func publish(_ info: ScrollSnapInfo?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard info != _info else { return false }
        if CSSScrollSnap.debug {
            print("[ScrollSnap] viewport snap " + (info.map { i in "\(i.mandatory ? "mandatory" : "proximity") port \(Int(i.snapport.height)) y=[" + i.positionsY.map { "\(Int($0.offset))\($0.stopAlways ? "!" : "")" }.joined(separator: " ") + "]" } ?? "off"))
        }
        _info = info
        if info == nil { _active = nil; _fling = nil }
        _generation &+= 1
        return true
    }

    func reset() {
        lock.lock(); _info = nil; _active = nil; _fling = nil; _generation &+= 1; lock.unlock()
    }
}
