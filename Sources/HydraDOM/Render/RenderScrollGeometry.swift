import UIKit

// MARK: - Scroll geometry of the hosting scroll view
//
// Shared by the renderer (anchor scrolling, sticky/fixed updates), the scripted `scroll` / `smoothScroll` actions and
// the ladder reference. Lives outside `VisualComparisonEngine.swift` because that file is compiled only with
// `HYDRADOM_LADDER_REFERENCE` (Debug): the shipped build links no WebKit.
@MainActor
enum RenderScrollGeometry {
    /// The UIScrollView (SwiftUI's hosting scroll view) that scrolls `view`.
    static func hostingScrollView(of view: UIView) -> UIScrollView? {
        var current = view.superview
        while let candidate = current {
            if let sv = candidate as? UIScrollView { return sv }
            current = candidate.superview
        }
        return nil
    }

    /// The view whose coordinates are document CSS px: HydraDOM's page view inside the inert shell
    /// (scaled by the page scale in Desktop view mode, `HydraRenderView.pageScale`), else the render view.
    static func documentView(of renderView: UIView) -> UIView {
        renderView.subviews.first(where: { $0 is HydraRenderView }) ?? renderView
    }

    /// Scroll-view points per document CSS px (the page scale: 1 on the phone; < 1 for the zoomed-out
    /// Desktop view mode).
    static func pointsPerCSSPixel(of renderView: UIView, in scrollView: UIScrollView) -> CGFloat {
        let doc = documentView(of: renderView)
        let a = scrollView.convert(CGPoint.zero, from: doc), b = scrollView.convert(CGPoint(x: 0, y: 100), from: doc)
        let s = (b.y - a.y) / 100
        return s.isFinite && s > 0.001 ? s : 1
    }

    /// Document y (CSS px, the document view's coordinates) of the top edge of the visible area
    /// of `scrollView`, accounting for the navigation-bar content inset.
    static func visibleDocumentTop(of renderView: UIView, in scrollView: UIScrollView) -> CGFloat {
        let topInScroll = CGPoint(x: 0, y: scrollView.bounds.origin.y + scrollView.adjustedContentInset.top)
        let p = documentView(of: renderView).convert(topInScroll, from: scrollView)
        return p.y.isFinite ? max(0, p.y) : 0
    }
}
