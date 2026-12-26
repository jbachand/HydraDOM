#if canImport(UIKit) && !os(watchOS)
import Foundation

// MARK: - Page features on every stream page, whatever its network policy (2026-12-26)
//
// `HydraStreamPage` installed a set of page features only on browser pages (`HydraNetworkPolicy.all`), a leftover
// of the browser / answer split: a `.none` or `.hosts` page (the documented choice for HTML the app did not write)
// had no getComputedStyle declarations, no `<dialog>` methods, no popovers / top layer, no video shim, HydraPage's
// partial geometry set, no script `FontFace`, no media transport, no `<iframe>`s, no `@import` and no render-blocking
// sheet waits. They are installed on every page now:
//   * no network needed: computed declarations (`HydraStreamGeometry.installComputedDeclarations`), the full geometry
//     set (`installGeometryHooks(full:)`), `<dialog>` (`HydraStreamViewport.installPageShims`), the top layer
//     (`HydraTopLayer.install`), the video shim (`HydraPressables.installVideoShim`);
//   * network, every fetch under the page's policy (a refused fetch fails as in Safari):
//       - script `FontFace` and `document.fonts.load` (the font host): `JustPageFonts.scriptHost(allowing:)` /
//         `load(allowing:)` -> `WebFontRegistry.loadScriptFace(allowing:)` / `load(allowing:)`; a face with every
//         source refused fails, so `load()` rejects with NetworkError;
//       - media transport: `JustPageMediaHost.refusedByPolicy` (already there for the transport);
//       - `<iframe>`: `NestedBrowsingContextStore.networkPolicy` (set by `HydraStreamFrames.resetStore(policy:)`): a
//         refused frame document is not requested, the frame stays about:blank (load failed, its `load` still fires,
//         as a blocked frame's does); a frame document's refused `<link>` sheets are skipped;
//       - `@import`: `HydraSheetImports.fetchAll(allowing:)`, a refused import is skipped;
//       - render-blocking / script-blocking sheet waits: only allowed sheets are requested, so `.none` never waits.
//   * browser only (HydraStreamBrowser owns them: whether a link leaves the page): `hooks.navigate`, `hooks.submit`,
//     `hooks.sessionHistory` / `traverseHistory`.
// The iframe store (`NestedBrowsingContextStore.shared`) and the media transport (`MediaElementCenter.shared`) are
// shared singletons, but each stream page registers its document with both (2026-12-26): its frames and media keep
// its own policy and transport beside other pages' (`HYDRADOM_PER_PAGE_STORES_LEGACY=1`: the newest page owns them).
//   HYDRADOM_NONBROWSING_FEATURES_LEGACY=1   these features only on `.all` pages (old)
//   HYDRADOM_NONBROWSING_FEATURES_DEBUG=1    `[EveryPage]` lines: what a page installed, each fetch the policy refused

nonisolated enum HydraStreamEveryPage {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_NONBROWSING_FEATURES_LEGACY"] == "1"
        if on { print("[EveryPage] page features only on .all stream pages (HYDRADOM_NONBROWSING_FEATURES_LEGACY=1)") }
        return on
    }()
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_NONBROWSING_FEATURES_DEBUG"] == "1"

    /// Whether a page with this policy gets the features above (always, unless the legacy switch is on).
    static func installs(browsing: Bool) -> Bool { browsing || !legacy }
}
#endif
