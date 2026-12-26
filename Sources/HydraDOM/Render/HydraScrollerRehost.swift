import Foundation

/// Switches for a scroller whose scroll view is made again (HydraRenderView `seedNewScrollerView`): the new view starts
/// at the page's position for that element, and its set-up is not reported as a user scroll (a social site's carousel
/// snapped back to the first image: its `overflow-x: hidden` during a slide dropped the view, the new one reported
/// `scrollLeft` 0).
nonisolated enum HydraScrollerRehost {
    /// `HYDRADOM_SCROLLER_REHOST_LEGACY=1`: a new scroll view starts at 0 and reports it (old).
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SCROLLER_REHOST_LEGACY"] == "1"
        if on { print("[HydraScrollerRehost] new scroller views start at 0 and report it (HYDRADOM_SCROLLER_REHOST_LEGACY=1)") }
        return on
    }()
    /// `HYDRADOM_SCROLLER_REHOST_DEBUG=1`: `[HydraScrollerRehost]` lines.
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_SCROLLER_REHOST_DEBUG"] == "1"
}
