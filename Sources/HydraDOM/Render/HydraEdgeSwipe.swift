// MARK: - Edge swipes on HydraDOM browser pages (2026-12-25, port of the browser app's BackForwardSwipe.swift)
//
// The browser app's Safari back / forward edge swipes, copied with the class renamed (both files compile in the app): a
// pan from the left screen edge drags the page right over a snapshot of the previous entry (parallax), one from the
// right edge pulls the next entry's snapshot in. Past 35 % of the width (or a flick) it commits: the browser goes back
// / forward and the destination's snapshot stays up until the page under it has painted (at most `holdTimeout`).
// Snapshots: `HydraStreamBrowser` keeps one per entry it left (HydraStreamHistory.swift; the browser app's
// `BackForwardSnapshots`). Recognizers on the window, touches only inside the page area of the front controller.
// `HYDRADOM_EDGE_SWIPE=0` or `HYDRADOM_EDGE_SWIPE_LEGACY=1` = off (old: no edge swipe in a browser app);
// `HYDRADOM_EDGE_SWIPE_DEBUG=1` = also the should-begin / receive lines; `HYDRADOM_TEST_EDGE_SWIPE=back@6000,…` drives a swipe from
// a timer (the simulator cannot be swiped by a script).

#if canImport(UIKit) && !os(watchOS)
import SwiftUI
import UIKit

@MainActor
public final class HydraEdgeSwipeController: NSObject, UIGestureRecognizerDelegate {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_EDGE_SWIPE"] != "0"
        && ProcessInfo.processInfo.environment["HYDRADOM_EDGE_SWIPE_LEGACY"] != "1"
    static let commitFraction: CGFloat = 0.35
    static let holdTimeout: TimeInterval = 3

    /// The page area (a view behind the page content, same frame).
    weak var hostView: UIView?
    var canGo: (Int) -> Bool = { _ in false }
    var snapshot: (Int) -> UIImage? = { _ in nil }
    /// A swipe started: store what the current page looks like.
    var onBegin: () -> Void = {}
    /// The swipe committed: navigate by `delta`.
    var onCommit: (Int) -> Void = { _ in }

    private weak var installedWindow: UIWindow?
    /// The installed controller (`DeviceScript`'s back / forward steps).
    static weak var current: HydraEdgeSwipeController?
    private var recognizers: [UIScreenEdgePanGestureRecognizer] = []
    private var overlay: UIView?
    private var pageView: UIView?
    private var targetView: UIView?
    private var dimView: UIView?
    private var delta = 0
    private var holdToken = 0

    // MARK: Installing

    func hostMoved(_ view: UIView, to window: UIWindow?) {
        guard Self.enabled, view === hostView else { return }   // a replaced host view going away
        if window === installedWindow { return }
        uninstall()
        guard let window else { return }
        Self.current = self
        for edge in [UIRectEdge.left, .right] {
            let r = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handle(_:)))
            r.edges = edge
            r.delegate = self
            window.addGestureRecognizer(r)
            recognizers.append(r)
        }
        installedWindow = window
    }

    func uninstall() {
        for r in recognizers { r.view?.removeGestureRecognizer(r) }
        recognizers.removeAll()
        installedWindow = nil
        tearDownOverlay()
    }

    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_EDGE_SWIPE_DEBUG"] == "1"
    /// The browser app's `RenderPerfLog.sentinel` lines: always for begin / commit / cancel / release (as the browser
    /// app), the rest with debug.
    static func log(_ s: String) { HydraConsole.banner(debug, s) }   // HYDRADOM_VERBOSE=1 or the debug switch

    public func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let edge = g as? UIScreenEdgePanGestureRecognizer, let host = hostView, let window = host.window,
              overlay == nil else { return false }
        let d = edge.edges == .left ? -1 : 1
        let p = g.location(in: window)
        let ok = canGo(d) && HydraEdgeSwipeController.pageRect(of: host, in: window).insetBy(dx: -1, dy: 0).contains(p)
        if Self.debug { HydraEdgeSwipeController.log("[EdgeSwipe] should begin \(d < 0 ? "back" : "forward") at \(p): \(ok) (canGo \(canGo(d)))") }
        return ok
    }

    public func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Not while something is presented over the page (the settings drawer, a share sheet): the
        // page area must be inside the topmost presented controller's view.
        guard let host = hostView, let window = host.window, let root = window.rootViewController else { return false }
        var top = root
        while let p = top.presentedViewController, !p.isBeingDismissed { top = p }
        let ok = host.isDescendant(of: top.view)
        if Self.debug { HydraEdgeSwipeController.log("[EdgeSwipe] receive touch at \(touch.location(in: window)): \(ok)") }
        return ok
    }

    /// Every other drag in the window (the page's scroll view and inner scrollers, SwiftUI's drag
    /// gestures on the page and the bar, HydraDOM's touch forwarder) waits for an edge swipe to fail;
    /// an edge pan fails at once for a touch that does not start at the edge. Taps never wait.
    public func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard !(other is UIScreenEdgePanGestureRecognizer), !(other is UITapGestureRecognizer),
              !(other is UILongPressGestureRecognizer), let host = hostView, let view = other.view,
              let window = host.window, view.window === window else { return false }
        return true
    }

    public func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    // MARK: Gesture

    @objc private func handle(_ g: UIScreenEdgePanGestureRecognizer) {
        guard let host = hostView else { return }
        let width = max(1, host.bounds.width)
        switch g.state {
        case .began:
            begin(delta: g.edges == .left ? -1 : 1)
        case .changed:
            let dx = g.translation(in: host).x
            update(progress: delta < 0 ? dx / width : -dx / width)
        case .ended, .cancelled, .failed:
            let dx = g.translation(in: host).x
            let vx = g.velocity(in: host).x
            let progress = delta < 0 ? dx / width : -dx / width
            let flick = delta < 0 ? vx > 600 : vx < -600
            let commit = g.state == .ended && (progress > Self.commitFraction || (flick && progress > 0.05))
            finish(commit: commit, velocity: abs(vx))
        default: break
        }
    }

    /// Builds the overlay: the destination's snapshot and a live copy of the page on top.
    private func begin(delta d: Int) {
        guard let host = hostView, let window = host.window else {
            HydraEdgeSwipeController.log("[EdgeSwipe] no page area (host \(hostView == nil ? "gone" : "not in a window"))")
            return
        }
        tearDownOverlay()
        delta = d
        onBegin()
        let rect = HydraEdgeSwipeController.pageRect(of: host, in: window)
        let container = UIView(frame: rect)
        container.clipsToBounds = true
        container.backgroundColor = .systemBackground
        let page = window.resizableSnapshotView(from: rect, afterScreenUpdates: false, withCapInsets: .zero)
            ?? UIView(frame: CGRect(origin: .zero, size: rect.size))
        page.frame = CGRect(origin: .zero, size: rect.size)
        let target = Self.imageView(snapshot(d), size: rect.size)
        let dim = UIView(frame: CGRect(origin: .zero, size: rect.size))
        dim.backgroundColor = .black
        dim.isUserInteractionEnabled = false
        if d < 0 {
            // Back: the destination under the page, the page slides off to the right.
            container.addSubview(target)
            container.addSubview(dim)
            container.addSubview(page)
            Self.addEdgeShadow(to: page, leading: true)
        } else {
            // Forward: the destination slides in from the right over the page.
            container.addSubview(page)
            container.addSubview(dim)
            container.addSubview(target)
            Self.addEdgeShadow(to: target, leading: true)
        }
        window.addSubview(container)
        overlay = container
        pageView = page
        targetView = target
        dimView = dim
        update(progress: 0)
        HydraEdgeSwipeController.log("[EdgeSwipe] begin \(d < 0 ? "back" : "forward") (snapshot \(snapshot(d) == nil ? "none" : "yes"))")
    }

    private func update(progress raw: CGFloat) {
        guard let page = pageView, let target = targetView, let dim = dimView else { return }
        let w = page.bounds.width
        let p = min(1, max(0, raw))
        if delta < 0 {
            page.transform = CGAffineTransform(translationX: p * w, y: 0)
            target.transform = CGAffineTransform(translationX: -0.3 * w * (1 - p), y: 0)
            dim.alpha = 0.18 * (1 - p)
        } else {
            target.transform = CGAffineTransform(translationX: w * (1 - p), y: 0)
            page.transform = CGAffineTransform(translationX: -0.3 * w * p, y: 0)
            dim.alpha = 0.18 * p
        }
    }

    private func finish(commit: Bool, velocity: CGFloat) {
        guard overlay != nil else { return }
        let d = delta
        let duration = min(0.32, max(0.16, 0.3 - Double(velocity) / 8000))
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.update(progress: commit ? 1 : 0)
        } completion: { _ in
            guard commit else {
                HydraEdgeSwipeController.log("[EdgeSwipe] cancelled")
                self.tearDownOverlay()
                return
            }
            HydraEdgeSwipeController.log("[EdgeSwipe] commit \(d < 0 ? "back" : "forward")")
            // The destination's snapshot covers the page until it has painted.
            self.pageView?.removeFromSuperview()
            self.dimView?.removeFromSuperview()
            self.pageView = nil
            self.dimView = nil
            self.hold()
            self.onCommit(d)
        }
    }

    // MARK: Holding the destination's snapshot

    /// Shows `image` over the page area until `releaseHold` (a back/forward without a swipe).
    func holdSnapshot(_ image: UIImage?, timeout: TimeInterval = holdTimeout) {
        guard Self.enabled, let image, let host = hostView, let window = host.window else { return }
        if overlay == nil {
            let rect = HydraEdgeSwipeController.pageRect(of: host, in: window)
            let container = UIView(frame: rect)
            container.clipsToBounds = true
            container.isUserInteractionEnabled = false
            let target = Self.imageView(image, size: rect.size)
            container.addSubview(target)
            window.addSubview(container)
            overlay = container
            targetView = target
        }
        hold(timeout: timeout)
    }

    private func hold(timeout: TimeInterval = holdTimeout) {
        overlay?.isUserInteractionEnabled = false
        holdToken &+= 1
        let token = holdToken
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, self.holdToken == token else { return }
            self.releaseHold(reason: "timeout")
        }
    }

    var isHolding: Bool { overlay != nil && pageView == nil }

    /// The page under the held snapshot has painted: fade the snapshot out.
    func releaseHold(reason: String, after delay: TimeInterval = 0) {
        guard isHolding else { return }
        let token = holdToken
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.holdToken == token, let overlay = self.overlay, self.isHolding else { return }
            HydraEdgeSwipeController.log("[EdgeSwipe] snapshot released (\(reason))")
            self.holdToken &+= 1
            UIView.animate(withDuration: 0.18, animations: { overlay.alpha = 0 }) { _ in
                if self.overlay === overlay { self.tearDownOverlay() } else { overlay.removeFromSuperview() }
            }
        }
    }

    private func tearDownOverlay() {
        overlay?.removeFromSuperview()
        overlay = nil
        pageView = nil
        targetView = nil
        dimView = nil
    }

    // MARK: Scripted swipes (simulator)

    /// `HYDRADOM_TEST_EDGE_SWIPE=back@6000,forward@12000`: each entry animates a swipe from the edge to
    /// 60 % over 0.4 s and commits it, at that many ms after the page view appeared.
    func scheduleTestSwipes() {
        guard let spec = ProcessInfo.processInfo.environment["HYDRADOM_TEST_EDGE_SWIPE"], !spec.isEmpty, !testsScheduled else { return }
        testsScheduled = true
        for item in spec.split(separator: ",") {
            let parts = item.split(separator: "@")
            guard parts.count == 2, let ms = Double(parts[1]) else { continue }
            let d = parts[0] == "forward" ? 1 : -1
            DispatchQueue.main.asyncAfter(deadline: .now() + ms / 1000) { [weak self] in
                guard let self, self.canGo(d), self.overlay == nil else {
                    HydraEdgeSwipeController.log("[EdgeSwipe] test swipe \(d < 0 ? "back" : "forward") skipped (no history)")
                    return
                }
                self.begin(delta: d)
                var step = 0
                Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { t in
                    MainActor.assumeIsolated {
                        step += 1
                        self.update(progress: CGFloat(step) / 24 * 0.6)
                        if step >= 24 { t.invalidate(); self.finish(commit: true, velocity: 0) }
                    }
                }
            }
        }
    }
    private var testsScheduled = false

    /// One scripted swipe now (`DeviceScript`): from the edge to 60 % over 0.4 s, committed.
    func scriptedSwipe(delta d: Int) {
        guard canGo(d), overlay == nil else {
            HydraEdgeSwipeController.log("[EdgeSwipe] scripted swipe \(d < 0 ? "back" : "forward") skipped (no history)")
            return
        }
        begin(delta: d)
        var step = 0
        Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { t in
            MainActor.assumeIsolated {
                step += 1
                self.update(progress: CGFloat(step) / 24 * 0.6)
                if step >= 24 { t.invalidate(); self.finish(commit: true, velocity: 0) }
            }
        }
    }

    // MARK: Snapshots (the browser app's `BackForwardSnapshots.capture` / `pageRect`, BackForwardCache.swift)

    /// What is on glass inside `view`'s bounds (Metal included: the window draws from the render server).
    static func capture(_ view: UIView, scale: CGFloat = 1.5) -> UIImage? {
        guard let window = view.window, view.bounds.width > 1, view.bounds.height > 1 else { return nil }
        let rect = pageRect(of: view, in: window)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: rect.size, format: format).image { ctx in
            UIColor.systemBackground.setFill()
            ctx.fill(CGRect(origin: .zero, size: rect.size))
            window.drawHierarchy(in: CGRect(origin: CGPoint(x: -rect.minX, y: -rect.minY), size: window.bounds.size),
                                 afterScreenUpdates: false)
        }
    }

    /// The page area of `view` in window coordinates: its bounds minus the safe-area insets over it.
    static func pageRect(of view: UIView, in window: UIWindow) -> CGRect {
        let insets = UIEdgeInsets(top: view.safeAreaInsets.top, left: 0, bottom: view.safeAreaInsets.bottom, right: 0)
        let local = view.bounds.inset(by: insets)
        return view.convert(local.height > 1 ? local : view.bounds, to: window)
    }

    // MARK: Helpers

    private static func imageView(_ image: UIImage?, size: CGSize) -> UIView {
        let v = UIImageView(frame: CGRect(origin: .zero, size: size))
        v.backgroundColor = .systemBackground
        v.contentMode = .scaleAspectFill
        v.clipsToBounds = true
        v.image = image
        return v
    }

    private static func addEdgeShadow(to view: UIView, leading: Bool) {
        view.layer.shadowColor = UIColor.black.cgColor
        view.layer.shadowOpacity = 0.25
        view.layer.shadowRadius = 8
        view.layer.shadowOffset = CGSize(width: leading ? -3 : 3, height: 0)
        view.layer.shadowPath = UIBezierPath(rect: view.bounds).cgPath
        view.clipsToBounds = false
    }
}

/// A view behind the page content that tells the swipe controller where the page area is.
public struct HydraEdgeSwipeHost: UIViewRepresentable {
    let controller: HydraEdgeSwipeController
    public init(controller: HydraEdgeSwipeController) { self.controller = controller }

    public final class HostView: UIView {
        weak var controller: HydraEdgeSwipeController?
        override public func didMoveToWindow() {
            super.didMoveToWindow()
            controller?.hostMoved(self, to: window)
            if window != nil { controller?.scheduleTestSwipes() }
        }
    }

    public func makeUIView(context: Context) -> HostView {
        let v = HostView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.controller = controller
        controller.hostView = v
        HydraEdgeSwipeController.log("[EdgeSwipe] page area host created")
        return v
    }

    public func updateUIView(_ uiView: HostView, context: Context) {
        uiView.controller = controller
        if controller.hostView !== uiView {
            controller.hostView = uiView
            controller.hostMoved(uiView, to: uiView.window)
        }
    }

    public static func dismantleUIView(_ uiView: HostView, coordinator: ()) {
        HydraEdgeSwipeController.log("[EdgeSwipe] page area host dismantled (current \(uiView.controller?.hostView === uiView))")
        if let c = uiView.controller, c.hostView === uiView { c.uninstall() }
    }
}
#endif
