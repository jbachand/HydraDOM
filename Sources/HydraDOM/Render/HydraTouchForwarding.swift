//
//  HydraTouchForwarding.swift
//
//  Touch Events / Pointer Events for drags with HydraDOM on (a social site Reels thread). Taps already send
//  pointerdown/touchstart/pointerup/touchend + click (`__nativeDispatchPointerSequence`), but a finger that moves sent
//  nothing, so pages that drive their own gestures from `touchmove` / `pointermove` (a social site's Reels pager:
//  `position: fixed; overflow-y: scroll; touch-action: none`, scrolled by script; carousels) never moved. Once a touch
//  moves past the tap slop this sends, as mobile WebKit does, pointerdown + touchstart at the start point, then
//  pointermove + touchmove (coalesced per page-thread turn), then pointerup + touchend (or the cancel pair), all at the
//  touch's start target (`ScriptEngine.nativeTouchPhase`).
//
//  `touch-action` (Pointer Events 3 §9): the effective value of the start target (intersection up its
//  ancestors) decides whether native panning may start; when the drag's axis is not allowed, the page
//  scroll view's and the hosted scrollers' pans are switched off for that touch (Safari: the page gets the
//  events and nothing scrolls natively). `HYDRADOM_TOUCH_EVENTS=0` = neither.
//
//  Not done: `preventDefault()` on touchstart/touchmove does not stop native scrolling (that answer would
//  have to come back from the page thread before UIKit's pan begins); multi-touch (first finger only).
//

import UIKit
import UIKit.UIGestureRecognizerSubclass

@MainActor
final class HydraTouchForwarder: UIGestureRecognizer, UIGestureRecognizerDelegate {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_TOUCH_EVENTS"] != "0"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_TOUCH_DEBUG"] == "1"
    /// UIKit's tap slop: below it the tap recognizer owns the touch.
    static let slop: CGFloat = 10

    private weak var hydra: HydraRenderView?
    private weak var touch: UITouch?
    private var start: CGPoint = .zero          // hydra coordinates
    private var target: HNode?
    private var started = false
    private var allowed: CSSTouchAction = .auto
    private var pansDisabled = false

    init(hydra: HydraRenderView) {
        self.hydra = hydra
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
        scheduleTestDrag()
    }

    /// `HYDRADOM_TEST_DRAG=x,y,dx,dy` (viewport points): 5 s after install, a scripted drag through the same
    /// page path (`onTouchPhase`; UIKit's recognizer itself is not exercised) — simulator check.
    private func scheduleTestDrag() {
        guard let raw = ProcessInfo.processInfo.environment["HYDRADOM_TEST_DRAG"] else { return }
        let v = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard v.count >= 4 else { return }
        // Optional 5th value: delay in ms (default 5000); 6th: repeat count (default 1, 4 s apart).
        let delay = v.count >= 5 ? v[4] / 1000 : 5
        let repeats = v.count >= 6 ? max(1, Int(v[5])) : 1
        for k in 0..<repeats {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + Double(k) * 4) { [weak self] in
            guard let hydra = self?.hydra, let node = hydra.elementsFromPoint(viewportPoint: CGPoint(x: v[0], y: v[1])).first else { return }
            print("[HydraTouch] test drag on <\(node.tagName ?? "-")> touch-action=\(hydra.effectiveTouchAction(of: node).rawValue)")
            hydra.onTouchPhase?(node, 0, CGPoint(x: v[0], y: v[1]))
            for i in 1...10 {
                let f = Double(i) / 10
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.016 * Double(i)) {
                    hydra.onTouchPhase?(node, 1, CGPoint(x: v[0] + v[2] * f, y: v[1] + v[3] * f))
                    if i == 10 { hydra.onTouchPhase?(node, 2, CGPoint(x: v[0] + v[2], y: v[1] + v[3])) }
                }
            }
        }
        }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard Self.enabled, touch == nil, let t = touches.first, let hydra else { return }
        touch = t
        start = t.location(in: hydra)
        started = false
        let vp = hydra.viewportPoint(start)
        target = hydra.elementsFromPoint(viewportPoint: vp).first
        allowed = target.map { hydra.effectiveTouchAction(of: $0) } ?? .auto
        // Neither axis may pan natively: stop the scroll views before their pans begin.
        if !allowed.contains(.panX) && !allowed.contains(.panY) { setPans(false) }
        TouchScrollLog.note("touch down <\(target.map { CSSOMViewGeometry.describe($0) } ?? "-")> touch-action=\(allowed.rawValue) pansOff=\(pansDisabled)")
        if Self.debug { print("[HydraTouch] begin <\(target?.tagName ?? "-")> touch-action=\(allowed.rawValue)") }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = touch, touches.contains(t), let hydra, let target else { return }
        let p = t.location(in: hydra)
        if !started {
            let dx = p.x - start.x, dy = p.y - start.y
            guard hypot(dx, dy) > Self.slop else { return }
            started = true
            // One axis allowed: a drag along the other is the page's.
            let vertical = abs(dy) >= abs(dx)
            if (vertical && !allowed.contains(.panY)) || (!vertical && !allowed.contains(.panX)) { setPans(false) }
            TouchScrollLog.note("drag \(vertical ? "vertical" : "horizontal") pansOff=\(pansDisabled)")
            hydra.onTouchPhase?(target, 0, hydra.viewportPoint(start))
        }
        hydra.onTouchPhase?(target, 1, hydra.viewportPoint(p))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(touches, phase: 2) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(touches, phase: 3) }

    private func finish(_ touches: Set<UITouch>, phase: Int) {
        guard let t = touch, touches.contains(t) else { return }
        if started, let hydra, let target { hydra.onTouchPhase?(target, phase, hydra.viewportPoint(t.location(in: hydra))) }
        if Self.debug, started { print("[HydraTouch] \(phase == 2 ? "end" : "cancel")") }
        reset()
        state = .failed
    }

    override func reset() {
        super.reset()
        setPans(true)
        touch = nil
        target = nil
        started = false
    }

    private func setPans(_ on: Bool) {
        guard pansDisabled == on, let hydra else { return }   // only flip what we flipped
        pansDisabled = !on
        hydra.setNativePansEnabled(on)
    }
}
