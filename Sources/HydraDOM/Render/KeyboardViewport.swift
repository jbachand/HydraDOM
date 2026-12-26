#if canImport(UIKit) && !os(watchOS)
import Combine
import SwiftUI
import UIKit

/// The page `KeyboardViewport` keeps in step (the browser's `PageEngine`).
@MainActor protocol KeyboardViewportPage: AnyObject {
    func keyboardViewportDidChange()
}

// MARK: - Keyboard and the visual viewport (2026-10-07)
//
// Safari on iOS keeps the LAYOUT viewport when the software keyboard shows: `innerHeight`, the root's `clientHeight`,
// `vh` and `@media (height)` do not change, nothing relayouts, and pages that record the viewport (a search site's
// `bih`, analytics) see the same browser with and without a keyboard. Only the VISUAL viewport
// (`window.visualViewport.height/offsetTop`) shrinks to the part above the keyboard, the web view's scroll view gets
// the keyboard as a bottom inset (so the page can be scrolled until its last line is above the keyboard), and the
// focused control is scrolled into the visible part.
//
// Here the SwiftUI keyboard avoidance used to shrink `RenderPageView`'s `GeometryReader`, which became the CSS
// viewport: a relayout, `resize`, media queries flipping, Hydra's Metal drawable resized, and a mid-navigation
// `.task(id:)` re-run. Now:
//   - The browser (page + its chrome) ignores the keyboard's safe-area region
//     (`.ignoresSafeArea(.keyboard, edges: KeyboardViewport.ignoredEdges)`): the page's frame —
//     and so the layout viewport, the render view, the Metal view — never changes with the
//     keyboard. The chrome's own text fields (URL bar, JS console) are lifted above the keyboard
//     with an offset (`chromeLift`), which moves them without resizing anything.
//   - While a page control has the keyboard (`pageEditingNode`), the model
//     (`PageEngine.keyboardViewportDidChange`) gives the hosting scroll view the keyboard as
//     a bottom inset, publishes the covered part to `CSSOMViewGeometry.keyboardInset` (visual
//     viewport height, `scrollIntoView`), reveals the focused control (WebKit's
//     `_zoomToFocusRect`: fully visible → no scroll, else centred in the visible part) and fires
//     the visual viewport's `resize` / `scroll`. As in WebKit (`_shouldUpdateKeyboardWithInfo`),
//     a keyboard that belongs to the chrome does not touch the page's visual viewport.
// `HYDRADOM_KEYBOARD_LAYOUT_VIEWPORT_LEGACY=1`: the old behaviour (the keyboard resizes the page).
// `HYDRADOM_KEYBOARD_DEBUG=1`: `[Keyboard] …` lines.
@MainActor
final class KeyboardViewport: ObservableObject {
    static let shared = KeyboardViewport()

    nonisolated static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_KEYBOARD_LAYOUT_VIEWPORT_LEGACY"] == "1"
    nonisolated static let debug = ProcessInfo.processInfo.environment["HYDRADOM_KEYBOARD_DEBUG"] == "1"

    /// The edges whose keyboard safe area the browser ignores (none in legacy mode).
    nonisolated static var ignoredEdges: Edge.Set { legacy ? [] : .bottom }

    /// How far the chrome's text fields move up to sit on the keyboard (pt; 0 = no keyboard).
    @Published private(set) var chromeLift: CGFloat = 0
    /// The keyboard's end frame in screen coordinates; nil while it is hidden.
    private(set) var keyboardFrame: CGRect?
    private(set) var animationDuration: Double = 0.25
    /// The page control that has the native first responder (text field / text view of the render view), set by
    /// `PageEngine.handleRendererFocusChange`.
    @HWeakRef private(set) var pageEditingNode: HNode?
    /// The page to keep in step (the browser: the model of the visible `RenderPageView`, through `page`).
    weak var pageHost: (any KeyboardViewportPage)?
    /// Bumped by every script focus / blur (`PageEngine`'s `onScriptFocusChange`).
    var scriptFocusSequence = 0
    /// When the page's text control lost the keyboard because its box went away in a re-render (HydraDOM's editor had
    /// nothing to sit on). A script focus right after it gets the keyboard back: WebKit sees the removal and the page's
    /// re-focus in one task and never drops the keyboard (a social site's comment box re-mounts its textarea on focus;
    /// the keyboard flashed and the box could not be typed in).
    var editorLostByRenderAt: CFAbsoluteTime = 0

    /// The bottom inset the page's scroll view gets for the keyboard (pt).
    private var insetAdded: CGFloat = 0
    private var updateScheduled = false

    private init() {
        let nc = NotificationCenter.default
        for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardWillHideNotification,
                     UIResponder.keyboardDidShowNotification, UIResponder.keyboardDidHideNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { note in
                let info = note.userInfo
                let end = (info?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
                let duration = info?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double
                let name = note.name
                MainActor.assumeIsolated {
                    KeyboardViewport.shared.keyboardNotification(name, end: end, duration: duration)
                }
            }
        }
    }

    private func keyboardNotification(_ name: Notification.Name, end: CGRect?, duration: Double?) {
        if let duration, duration > 0 { animationDuration = duration }
        let hidden = name == UIResponder.keyboardWillHideNotification || name == UIResponder.keyboardDidHideNotification
        var frame: CGRect? = hidden ? nil : end
        if let f = frame, f.height <= 0 || f.minY >= Self.screenBounds.maxY - 0.5 { frame = nil }   // off-screen
        keyboardFrame = frame
        if Self.debug {
            print("[Keyboard] \(name.rawValue.replacingOccurrences(of: "UIKeyboard", with: "").replacingOccurrences(of: "Notification", with: "")) "
                  + "frame=\(frame.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "none") page=\(pageEditingNode != nil)")
        }
        let lift = Self.legacy ? 0 : liftAboveKeyboard()
        if abs(lift - chromeLift) >= 0.5 {
            withAnimation(.easeOut(duration: animationDuration)) { chromeLift = lift }
        }
        scheduleUpdate()
    }

    private static var screenBounds: CGRect {
        keyWindow?.screen.bounds ?? CGRect(x: 0, y: 0, width: 10_000, height: 10_000)
    }

    static var keyWindow: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes where scene.activationState == .foregroundActive || scenes.count == 1 {
            if let w = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first { return w }
        }
        return scenes.first?.windows.first
    }

    /// The keyboard's top edge in `window` coordinates (nil: no keyboard).
    func keyboardTop(in window: UIWindow) -> CGFloat? {
        guard let f = keyboardFrame else { return nil }
        let r = window.convert(f, from: window.screen.coordinateSpace)
        return r.minY.isFinite ? r.minY : nil
    }

    /// The chrome sits on the window's bottom safe area; it moves up by what the keyboard covers above it.
    private func liftAboveKeyboard() -> CGFloat {
        guard let window = Self.keyWindow, let top = keyboardTop(in: window) else { return 0 }
        let chromeBottom = window.bounds.maxY - window.safeAreaInsets.bottom
        return max(0, chromeBottom - top)
    }

    /// A page control took or lost the native first responder.
    func pageFocusDidChange(_ node: HNode, focused: Bool) {
        if focused { pageEditingNode = node } else if pageEditingNode == node { pageEditingNode = nil }
        scheduleUpdate()
    }

    /// Coalesced to the next main-queue turn: moving between two fields is an end-editing
    /// followed by a begin-editing, which must not hide and re-show the visual viewport's inset.
    private func scheduleUpdate() {
        guard !Self.legacy, !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateScheduled = false
            self.pageHost?.keyboardViewportDidChange()
        }
    }

    /// Points of the layout viewport (`layoutHeight` pt from the top of `scrollView`'s visible
    /// area) the keyboard covers, when a page control has the keyboard; 0 otherwise. Measured from
    /// the layout viewport, not the scroll view's frame: SwiftUI's scroll view runs on under the
    /// chrome (URL bar, home indicator) with that part as a content inset.
    func pageOverlap(of scrollView: UIScrollView, layoutHeight: CGFloat) -> CGFloat {
        guard pageEditingNode != nil, let window = scrollView.window, let top = keyboardTop(in: window) else { return 0 }
        let frame = scrollView.convert(scrollView.bounds, to: nil)
        let layoutTop = frame.minY + scrollView.adjustedContentInset.top
        let v = max(0, min(layoutHeight, layoutTop + layoutHeight - top))
        return v.isFinite ? v : 0
    }

    /// The keyboard's part of the page's scroll view as a bottom content margin (pt), applied by
    /// `keyboardScrollMargin()` on the page's `ScrollView`. SwiftUI owns its hosting scroll view's
    /// `contentInset` and rewrites it on its layout passes (a UIKit-set inset was gone by
    /// `keyboardDidShow`, and the offset clamped with it), so the inset goes through SwiftUI.
    @Published private(set) var pageScrollInset: CGFloat = 0

    func setScrollInset(_ inset: CGFloat) {
        insetAdded = inset
        if abs(pageScrollInset - inset) >= 0.5 { pageScrollInset = inset }
    }

    var currentInset: CGFloat { insetAdded }
}

/// Moves the chrome's text field above the keyboard while it has focus (an offset: nothing is
/// resized). Its own small view, so only it re-renders when the keyboard moves.
private struct KeyboardLift: ViewModifier {
    @ObservedObject private var keyboard = KeyboardViewport.shared
    let active: Bool
    func body(content: Content) -> some View {
        content.offset(y: active && !KeyboardViewport.legacy ? -keyboard.chromeLift : 0)
    }
}

/// The keyboard's bottom margin on the page's scroll view (observes only `pageScrollInset`).
private struct KeyboardScrollMargin: ViewModifier {
    @ObservedObject private var keyboard = KeyboardViewport.shared
    func body(content: Content) -> some View {
        content.contentMargins(.bottom, keyboard.pageScrollInset, for: .scrollContent)
    }
}

extension View {
    /// The page's `ScrollView` scrolls on above the keyboard (keyboard and the visual viewport).
    func keyboardScrollMargin() -> some View {
        modifier(KeyboardScrollMargin())
    }

    /// The browser never resizes for the software keyboard (keyboard and the visual viewport fix).
    func browserIgnoresKeyboard() -> some View {
        ignoresSafeArea(.keyboard, edges: KeyboardViewport.ignoredEdges)
    }

    /// A chrome text field (URL bar, console input) rides on the keyboard while `active`.
    func liftedAboveKeyboard(when active: Bool) -> some View {
        modifier(KeyboardLift(active: active))
    }
}
#endif
