#if canImport(UIKit) && !os(watchOS)
import Foundation
import Just

// MARK: - Frame realms answer as the page realm does (a browser app identity parity)
//
// An identity probe run in the page, a same-origin iframe and a worker of both apps found the iframe realm of a browser
// app page without `navigator.plugins` / `mimeTypes`, `screen.orientation`, `isSecureContext` and
// `crossOriginIsolated`, which its own top page has (`JustPageHost.installPageCompat`, `HydraStreamViewport`'s
// orientation shim) and which the browser app answers in every frame (its frame realms run the same device script as
// the page). Each script-running frame realm now gets the page's compat block and the orientation shim before its first
// script (`HydraStreamFrames.install` / `HydraPage.runScripts` frame loaders call `configure`). Switches:
// `HYDRADOM_JUST_FRAME_COMPAT_LEGACY=1` = frames get neither (the old behaviour); `HYDRADOM_JUST_FRAME_COMPAT_DEBUG=1` prints
// `[HydraFrameRealm] …`.
nonisolated enum HydraFrameRealmParity {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_FRAME_COMPAT_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_FRAME_COMPAT_DEBUG"] == "1"

    /// Page thread, right after the frame realm is configured and before its scripts run.
    static func configure(_ child: JustContext, page: JustPageHost, frameURL: URL) {
        guard !legacy else { return }
        let compat = page.installPageCompat(child)
        var orientation = "skipped"
        if !HydraStreamViewport.orientationLegacy {
            let v = child.eval(source: HydraStreamViewport.orientationShim, filename: "<hydra-frame-orientation>")
            if v.isException || child.hasException { child.release(child.takeException()); orientation = "threw" }
            else { child.release(v); orientation = "installed" }
        }
        if debug {
            print("[HydraFrameRealm] \(frameURL.absoluteString.prefix(90)): compat \(compat?.text ?? "installed")"
                  + ", orientation \(orientation)")
        }
    }
}
#endif
