#if canImport(UIKit)
import UIKit

// MARK: - HydraDOM v2 backend seam (2026-09-30)
//
// `HydraRenderView` owns everything that is not painting: building the display
// list from the layout, the document-sized host view in the page's scroll view,
// scroll tracking, taps (hit regions), image loads and natural-size stamps, the
// `HYDRADOM_DUMP` dump. A *backend* only turns a list into pixels for the
// visible viewport. Two exist:
//   * CoreGraphics (`HydraCGPainter`, built in): 512 pt document tiles rasterised
//     off the main thread + a viewport overlay for `position: fixed` layers.
//   * Metal: registers `HydraBackends.metalFactory`
//     at startup; `HydraRenderView` uses it when it returns a backend, unless the
//     CG backend is forced.
// Selection: `HYDRADOM_BACKEND=cg|metal` (environment, `SIMCTL_CHILD_…` on the
// simulator) or the `hydradom.hydraBackend` default (`-hydradom.hydraBackend cg`
// at launch; `visual_loop.sh --hydra-backend`), else `auto` = Metal when registered.

/// A painter backend hosted by `HydraRenderView`.
@MainActor
protocol HydraBackend: AnyObject {
    /// The backend's view. The host keeps its frame equal to the visible viewport
    /// in document coordinates (origin = the scroll offset) and adds it above the
    /// document; it should draw the document at `scroll(to:)`'s offset, `fixed`
    /// layers at their viewport position.
    var view: UIView { get }
    /// A new list (its `generation` increases). Main thread; the list and
    /// resources are immutable from here on.
    func present(_ list: HydraDisplayList, resources: HydraResources)
    /// The document offset of the viewport's top-left corner changed.
    func scroll(to documentOffset: CGPoint)
    /// An inner `overflow` scroller (`beginScroller` node id) scrolled to `offset`
    /// (its `scrollLeft/Top`). Phase 3: the host feeds these from its scroll views.
    func scroll(scroller nodeID: String, to offset: CGPoint)
    /// Draw the current frame synchronously (the comparison capture snapshots the
    /// view right after a layout pass).
    func flush()
    /// Phase 3: the backend draws asynchronously (off main) and wants its view kept
    /// *still* over the page's scroll view (the visible viewport), not moved inside the
    /// scrolling document; `scroll(to:)` then gets the unclamped document offset of the
    /// view's origin (negative while rubber-banding at the top).
    var wantsStationaryView: Bool { get }
    /// Screen points per CSS px (Desktop view mode's zoomed-out page; 1 otherwise). The host scales the
    /// backend's view by it; the backend renders at screen scale × it so the drawable stays sharp and small.
    func setPageScale(_ scale: CGFloat)
    /// Memory warning: drop every cached texture the current frame does not use.
    func trimMemory()
    /// Page report lines (state of the last draw).
    func reportLines() -> [String]
}

extension HydraBackend {
    func setPageScale(_ scale: CGFloat) {}
    func trimMemory() {}
    func reportLines() -> [String] { [] }
}

@MainActor
enum HydraBackends {
    /// Set by the Metal backend (e.g. from its own static initialiser hook called at
    /// app start). Return nil when Metal is unavailable.
    static var metalFactory: (() -> HydraBackend?)?

    /// `cg`, `metal` or `auto`.
    static var requested: String {
        if let env = ProcessInfo.processInfo.environment["HYDRADOM_BACKEND"]?.lowercased(), !env.isEmpty { return env }
        return UserDefaults.standard.string(forKey: "hydradom.hydraBackend")?.lowercased() ?? "auto"
    }

    /// The non-CG backend to use for a new page view, or nil for CoreGraphics.
    static func makeBackend() -> HydraBackend? {
        switch requested {
        case "cg", "coregraphics":
            if !packageMetalChecked { packageMetalChecked = true; print("[HydraDOM package] backend: CG (requested \(requested))") }
            return nil
        default:
            registerPackageMetal()
            return metalFactory?()
        }
    }

    /// The package has no splash to register the Metal backend at start (the browser's `HydraSplashOverlay.init`
    /// does), so the first page view registers it: Metal when the device has it and the shaders load
    /// (`HydraMetalPainter.shaderLibrary`), else CG. `HYDRADOM_PACKAGE_METAL_LEGACY=1` = CG as before (2026-12-24).
    private static var packageMetalChecked = false
    private static func registerPackageMetal() {
        guard !packageMetalChecked else { return }
        packageMetalChecked = true
        if ProcessInfo.processInfo.environment["HYDRADOM_PACKAGE_METAL_LEGACY"] == "1" {
            print("[HydraDOM package] backend: CG (HYDRADOM_PACKAGE_METAL_LEGACY=1)")
            return
        }
        HydraMetalBackend.register()
        HydraConsole.banner(HydraMetalPainter.pages == nil, "[HydraDOM package] backend: \(HydraMetalPainter.pages != nil ? "Metal" : "CG (no Metal device or shader library)") (requested \(requested))")
    }
}
#endif
