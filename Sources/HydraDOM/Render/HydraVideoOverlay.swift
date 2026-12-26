//
//  HydraVideoOverlay.swift
//
//  `<video>` with HydraDOM on (a social site video thread). AVPlayer output never reaches the Metal/CG painters, so the
//  host lays one `MediaElementView` (the UIKit renderer's AVPlayerLayer view, bound to the element's
//  `MediaElementController`) per `.video` content box and moves it with the scroll. Metal backend: the player sits
//  *under* the Metal view, which draws each `.video` command as a transparent hole (`HydraEmitter.punch`,
//  destination-out) in paint order — so the page's own overlays (Reels controls, sticky headers, fixed bars) paint over
//  the video and every clip (scrollers, overflow, the viewport) clips it, exactly as the page paints; the Metal view is
//  non-opaque while holes exist. Other backends: the player sits over the page, minus the fixed boxes over it (masked).
//  The overlays take no touches (taps and pans reach the page). Phone only (the watch has no playback).
//  `HYDRADOM_VIDEO=0` = neither (the old empty box).
//
//  Gaps: the stationary Metal view draws a scroll a frame after the players move (edges can show the
//  page background for a frame while scrolling); transformed layers place the player at its
//  untransformed box; a hole inside an offscreen group (opacity, filters) does not reach the player;
//  `controls` (2026-12-25): the native bar shows and `HydraRenderView.performTap` hands it the taps
//  (`controlsTap`); the bar's scrubbing is a tap-to-seek (no drag).
//

import UIKit

@MainActor
final class HydraVideoOverlays {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_VIDEO"] != "0"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_VIDEO_DEBUG"] == "1"
    /// `HYDRADOM_VIDEO_CONTROLS_LEGACY=1`: `controls` shows nothing and taps go to the page (old).
    static let controlsLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_VIDEO_CONTROLS_LEGACY"] == "1"
        if on { print("[HydraVideo] no native controls (HYDRADOM_VIDEO_CONTROLS_LEGACY=1)") }
        return on
    }()

    struct Item {
        let node: HNode
        /// Content box in the container's coordinates (the clip view's superview).
        let rect: CGRect
        let style: ResolvedStyle?
        /// Fixed boxes over it, in the same coordinates (masked out).
        let covers: [CGRect]
    }

    /// Clips the overlays to the visible page area; no touches.
    private let clipView: UIView = {
        let v = UIView()
        v.clipsToBounds = true
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        // Over the page: above the Metal view (zPosition 1 000 001, inserted after it), below the text
        // editor (1 000 002); under it (holes): the Metal view's zPosition, inserted before it.
        v.layer.zPosition = 1_000_001
        return v
    }()
    private var views: [UUID: MediaElementView] = [:]
    private var debugBudget = 12

    var isEmpty: Bool { views.isEmpty }
    /// Where the overlays live now (nil = none).
    var container: UIView? { clipView.superview }

    /// Places one view per item in `container` (above `sibling` when given), clipped to `clip`
    /// (container coordinates); drops the views of videos no longer painted.
    /// `below`: under the Metal view, which cuts a transparent hole per video in paint order (z-order
    /// and clipping come from the page); else over the painted page (CG backend / no backend).
    func update(_ items: [Item], in container: UIView, sibling: UIView?, below: Bool, clip: CGRect, baseURL: URL?,
                document: HNode? = nil) {
        guard !items.isEmpty else { removeAll(); return }
        if let sibling, sibling.superview === container {
            let si = container.subviews.firstIndex(of: sibling) ?? 0
            let ci = clipView.superview === container ? container.subviews.firstIndex(of: clipView) : nil
            if below {
                clipView.layer.zPosition = sibling.layer.zPosition
                if ci == nil || ci! > si { container.insertSubview(clipView, belowSubview: sibling) }
            } else {
                clipView.layer.zPosition = 1_000_001
                if ci == nil || ci! < si { container.insertSubview(clipView, aboveSubview: sibling) }
            }
        } else if clipView.superview !== container {
            clipView.removeFromSuperview()
            clipView.layer.zPosition = 1_000_001
            container.addSubview(clipView)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        clipView.frame = clip
        let center = MediaElementCenter.shared
        if let baseURL, center.baseURL == nil { center.baseURL = baseURL }
        var seen = Set<UUID>()
        for item in items {
            seen.insert(item.node.id)
            // The controller knows the element's kind (read once, when it was made): `<audio controls>` gets the
            // audio view (compact bar, no video layer).
            let controller = center.controller(for: item.node, document: document)
            if let v = views[item.node.id], v.isVideo != controller.isVideo { v.removeFromSuperview(); views[item.node.id] = nil }
            let view: MediaElementView
            let created: Bool
            if let v = views[item.node.id] { view = v; created = false } else {
                view = MediaElementView(isVideo: controller.isVideo)
                view.isUserInteractionEnabled = false
                views[item.node.id] = view
                clipView.addSubview(view)
                created = true
            }
            if let st = item.style {
                view.objectFit = st.objectFit
                view.objectPosition = st.objectPosition
            }
            view.attach(controller)
            // `controls` (as the UIKit renderer's MediaElementView): the native bar; taps reach it through `controlsTap`.
            // The attributes come from the page thread when the tree is Just's (`attributesOffMain`).
            if let a = attributes(of: item.node) {
                if !Self.controlsLegacy { view.showsControls = a.controls }
                view.setPoster(a.poster.flatMap { center.resolve($0, document: view.controller?.documentID) })
                Self.applyPlaceholder(view, controls: a.controls)
            }
            // Resource selection for script-inserted videos: the UIKit renderer does this when it
            // builds the element's view; with HydraDOM nothing else would (idempotent).
            controller.noteConnected()
            let frame = item.rect.offsetBy(dx: -clip.minX, dy: -clip.minY)
            if view.frame != frame {
                if Self.debug, !created { print("[HydraVideo] move \(item.node.id.uuidString.prefix(6)) → \(frame) playing=\(!controller.paused)") }
                view.frame = frame
            }
            applyMask(view, covers: item.covers.map { $0.offsetBy(dx: -clip.minX - item.rect.minX, dy: -clip.minY - item.rect.minY) })
            if Self.debug, created || debugBudget > 0 {
                debugBudget -= 1
                let order = container.subviews.map { v -> String in
                    (v === clipView ? "CLIP" : v === sibling ? "METAL" : String(describing: type(of: v))) + "@\(v.layer.zPosition)\(v.isHidden ? "h" : "")"
                }.joined(separator: ",")
                print("[HydraVideo] overlay \(MediaElementCenter.label(item.node)) frame=\(frame) clip=\(clipView.frame) win=\(view.window != nil) player=\(controller.player != nil) below=\(below) container=\(type(of: container)) [\(order)] src=\(controller.currentSrc.prefix(120))")
            }
        }
        for (id, v) in views where !seen.contains(id) {
            v.removeFromSuperview()
            views[id] = nil
            knownAttributes[id] = nil
        }
        if attributesOffMain { refreshAttributes(items.map(\.node)) }
    }

    /// `<video controls>` before its first frame (no metadata, `preload="none"`, no poster): Mobile Safari shows a
    /// black box under its controls, not the page; the poster view and the player layer cover it once they draw.
    /// No controls: transparent, as before. `HYDRADOM_VIDEO_PLACEHOLDER_LEGACY=1`: always transparent (old).
    static let placeholderLegacy = ProcessInfo.processInfo.environment["HYDRADOM_VIDEO_PLACEHOLDER_LEGACY"] == "1"
    private static func applyPlaceholder(_ view: MediaElementView, controls: Bool) {
        guard !placeholderLegacy, view.isVideo else { return }
        let color: UIColor? = controls ? .black : nil
        if view.backgroundColor != color {
            view.backgroundColor = color
            if debug { print("[HydraVideo] placeholder \(controls ? "black (controls)" : "none")") }
        }
    }

    // MARK: Attributes without main-thread tree reads

    private struct Attributes: Equatable { var poster: String?; var controls: Bool }
    private var knownAttributes: [UUID: Attributes] = [:]
    private var attributeReadInFlight = false
    private var attributeReadAgain = false
    /// Just's tree with page JS on the page thread: `poster` / `controls` are read there after each new list (a read
    /// on main waits for the page thread's hold of the tree). `HYDRADOM_MEDIA_MAIN_TREE_READS_LEGACY=1`: on main (old).
    private var attributesOffMain: Bool {
        return !MediaElementCenter.mainTreeReadsLegacy && HostHop.threaded
    }

    private func attributes(of node: HNode) -> Attributes? {
        guard attributesOffMain else {
            return Attributes(poster: node.attributes["poster"], controls: node.attributes["controls"] != nil)
        }
        return knownAttributes[node.id]
    }

    private func refreshAttributes(_ nodes: [HNode]) {
        guard !nodes.isEmpty else { return }
        if attributeReadInFlight { attributeReadAgain = true; return }
        attributeReadInFlight = true
        nonisolated(unsafe) let list = nodes
        HostHop.toHost {
            var out: [UUID: Attributes] = [:]
            for n in list where n.isAlive {
                let a = n.attributes
                out[n.id] = Attributes(poster: a["poster"], controls: a["controls"] != nil)
            }
            nonisolated(unsafe) let answers = out
            HostHop.toMain { [weak self] in
                guard let self else { return }
                self.attributeReadInFlight = false
                let center = MediaElementCenter.shared
                for (id, a) in answers where self.knownAttributes[id] != a {
                    self.knownAttributes[id] = a
                    guard let view = self.views[id] else { continue }
                    if !Self.controlsLegacy { view.showsControls = a.controls }
                    view.setPoster(a.poster.flatMap { center.resolve($0, document: view.controller?.documentID) })
                    Self.applyPlaceholder(view, controls: a.controls)
                }
                if self.attributeReadAgain {
                    self.attributeReadAgain = false
                    let again = self.views.keys.compactMap { id in list.first { $0.id == id } }
                    self.refreshAttributes(again)
                }
            }
        }
    }

    /// Moves the existing overlays only (a scroll): same items, new rects.
    func move(_ items: [Item], clip: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        clipView.frame = clip
        for item in items {
            guard let view = views[item.node.id] else { continue }
            let frame = item.rect.offsetBy(dx: -clip.minX, dy: -clip.minY)
            if view.frame != frame { view.frame = frame }
            applyMask(view, covers: item.covers.map { $0.offsetBy(dx: -clip.minX - item.rect.minX, dy: -clip.minY - item.rect.minY) })
        }
    }

    /// A tap on the page view (`point` in `from`'s coordinates): a `<video controls>` bar under it takes it (play /
    /// pause, seek) and the page never sees it, as Mobile Safari's native controls. True when one did.
    func controlsTap(at point: CGPoint, from: UIView) -> Bool {
        guard !Self.controlsLegacy, !views.isEmpty, clipView.superview != nil else { return false }
        let p = from.convert(point, to: clipView)
        guard clipView.bounds.contains(p) else { return false }
        for view in views.values where view.showsControls && view.frame.contains(p) {
            if view.controlsTap(at: clipView.convert(p, to: view)) {
                if Self.debug { print("[HydraVideo] controls tap \(view.controller.map { MediaElementCenter.label($0.node) } ?? "?")") }
                return true
            }
        }
        return false
    }

    func removeAll() {
        for v in views.values { v.removeFromSuperview() }
        views.removeAll()
        knownAttributes.removeAll()
        clipView.removeFromSuperview()
    }

    /// The view minus the fixed boxes over it (even-odd mask); no mask when nothing covers it.
    private func applyMask(_ view: MediaElementView, covers: [CGRect]) {
        let bounds = CGRect(origin: .zero, size: view.frame.size)
        let hits = covers.map { $0.intersection(bounds) }.filter { !$0.isNull && $0.width > 0.5 && $0.height > 0.5 }
        guard !hits.isEmpty else {
            if view.layer.mask != nil { view.layer.mask = nil }
            return
        }
        let mask = (view.layer.mask as? CAShapeLayer) ?? CAShapeLayer()
        let path = CGMutablePath()
        path.addRect(bounds)
        for r in hits { path.addRect(r) }
        mask.frame = bounds
        mask.fillRule = .evenOdd
        mask.path = path
        if view.layer.mask !== mask { view.layer.mask = mask }
    }
}
