#if canImport(UIKit) && !os(watchOS)
import UIKit

// MARK: - HydraPageHost (2026-12-22)
//
// What `HydraRendererView` needs from the app that hosts it: where taps, text edits, focus, scrolls, touches, image
// decodes and page zoom go, and what the page's chrome does to the visible area. The browser's `PageEngine` conforms
// (PageEngine+HydraPageHost.swift); HydraDOM itself names no browser type, so the package boundary
// (`Scripts/hydradom_boundary.py`) holds. Method names follow the browser's own handlers so its conformance is a list
// of the methods it already has.

@MainActor
protocol HydraPageHost: AnyObject {
    /// A tap resolved to `node` (document coordinates); `completion(handled)` after click dispatch.
    func handleRendererTap(node: HNode, at point: CGPoint, completion: ((Bool) -> Void)?)
    /// A keyboard edit of a text control; returns whether the edit was applied.
    func handleRendererTextInput(node: HNode, key: String?, code: String?, data: String?, inputType: String?,
                                 value: String, selectionAfterEdit: NSRange?) -> Bool
    /// A text control's selection changed. Only called when `reportsTextSelection` is true.
    func handleRendererTextSelection(node: HNode, range: NSRange, value: String, initial: Bool)
    func handleRendererFocusChange(node: HNode, focused: Bool)
    /// The page scrolled (the visible area's document offset).
    func handleRendererScroll(offset visualTop: CGPoint)
    /// An `overflow` scroller scrolled.
    func handleRendererElementScroll(node: HNode, offset: CGPoint)
    func handleRendererTouchPhase(node: HNode, phase: Int, at point: CGPoint)
    func handleImageDidDecode(node: HNode, eventKey: String?)
    /// Page zoom (desktop view mode's pinch): the scale and the fitting scale.
    func handlePageScale(_ scale: CGFloat, fit: CGFloat)
    /// A frame of `document` reached the screen (paint timing).
    func hydraDidPaint(document: HNode, rects: [UUID: CGRect]?, viewportSize: CGSize, scroll: CGPoint)
    /// Whether text-control selection changes go to the page (`handleRendererTextSelection`).
    var reportsTextSelection: Bool { get }
    /// Whether the page runs on under a collapsible bottom bar: the view then also covers the safe-area strip
    /// below the layout viewport.
    var extendsUnderBottomChrome: Bool { get }
    /// A new document is about to be shown (its base URL changed): reset the app's per-page registries
    /// (the browser: the UIKit renderer's CSS animation driver).
    func hydraWillShowNewDocument()
    /// Where the renderer's own tree writes run (the build's attribute writes, image natural-size stamps): nil =
    /// inline on main. A page whose style and layout run on the page thread (HydraDOM stage 2) posts them there, so
    /// main never takes the tree's write lock against page JS and the next render pass sees them.
    var treeWriter: ((@escaping @Sendable () -> Void) -> Void)? { get }
    /// Called where a renderer write ran (the tree's thread), with the node it changed: the tree does not report
    /// these as page mutations, so an incremental relayout must hear of them (HydraStreamRelayout.swift). nil = no one.
    var treeWrote: (@Sendable (HNode) -> Void)? { get }
    /// Whether a GPU backend may keep its view still over the hosting scroll view (default true; see the extension).
    var allowsStationaryBackend: Bool { get }
    /// The page view this host's page is shown in (each update; HydraStreamScroll.swift moves it for script scrolls).
    func hydraViewDidAttach(_ view: HydraRenderView)
}

extension HydraPageHost {
    var treeWriter: ((@escaping @Sendable () -> Void) -> Void)? { nil }
    var treeWrote: (@Sendable (HNode) -> Void)? { nil }
    /// Whether the page owns its scroll view, so a GPU backend may keep its view still over the scroll view's
    /// visible area (`HydraBackend.wantsStationaryView`). A page laid inside someone else's scroller (a chat
    /// answer) says no: the backend's view then sits inside the page, clipped to it.
    var allowsStationaryBackend: Bool { true }
    func hydraViewDidAttach(_ view: HydraRenderView) {}
}
#endif
