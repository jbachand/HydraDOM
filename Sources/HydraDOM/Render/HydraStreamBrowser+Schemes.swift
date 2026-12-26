#if canImport(UIKit) && !os(watchOS)
import Foundation
import UIKit

// Non-web URL schemes on browser stream pages (a browser app real-site pass), ported from the browser app's
// `PageEngine.followTappedLink` / `handleJSLocationChange`: `mailto:` / `tel:` / `sms:` / FaceTime / Maps / App Store
// links go to the system (`UIApplication.open`), as Safari does, and the page stays; other schemes the session cannot
// load (`intent:`, custom app links) do nothing instead of replacing the page with a load error.
// `x-safari-<scheme>://…` is iOS's "open this in Safari" form, which apps use to leave their web view; the browser is
// the target, so it loads `<scheme>://…` itself (a social site's logged-out entry sends every visit from a
// web-view-looking client to `x-safari-https://redirect.<site>/?ct=…`; that URL brings the page back with the `ct`
// marker and the page then renders). Switch: `HYDRADOM_URL_SCHEMES_LEGACY=1` = every URL is fetched as before (a
// non-web scheme shows the load error). `HYDRADOM_URL_DEBUG=1` prints `[HydraStreamURL] scheme …`.
extension HydraStreamBrowser {
    nonisolated static let schemesLegacy = ProcessInfo.processInfo.environment["HYDRADOM_URL_SCHEMES_LEGACY"] == "1"
    nonisolated static let systemSchemes: Set<String> = ["mailto", "tel", "sms", "facetime", "facetime-audio", "maps", "itms-apps", "itms-appss"]

    enum SchemeDisposition: Equatable { case load(URL), system(URL), ignore }

    /// What the browser does with a navigation to `url`.
    nonisolated static func schemeDisposition(_ url: URL) -> SchemeDisposition {
        if schemesLegacy { return .load(url) }
        let scheme = (url.scheme ?? "").lowercased()
        switch scheme {
        case "http", "https", "file", "about", "data", "blob": return .load(url)
        case _ where systemSchemes.contains(scheme): return .system(url)
        case "x-safari-http", "x-safari-https":
            let s = url.absoluteString
            guard let r = s.range(of: "x-safari-", options: [.anchored, .caseInsensitive]),
                  let inner = URL(string: String(s[r.upperBound...])) else { return .ignore }
            return .load(inner)
        default: return .ignore
        }
    }

    /// Applies `schemeDisposition` to a request: the request to load, or nil when it was handled here.
    func resolveScheme(_ request: HydraNavigationRequest) -> HydraNavigationRequest? {
        switch Self.schemeDisposition(request.url) {
        case .load(let u):
            if u == request.url { return request }
            if Self.debug { print("[HydraStreamURL] scheme \(request.url.absoluteString) -> \(u.absoluteString)") }
            return HydraNavigationRequest(url: u, kind: request.kind, post: request.post)
        case .system(let u):
            if Self.debug { print("[HydraStreamURL] scheme \(u.scheme ?? "") -> system \(u.absoluteString)") }
            UIApplication.shared.open(u)
            return nil
        case .ignore:
            if Self.debug { print("[HydraStreamURL] scheme \(request.url.scheme ?? "") ignored: \(request.url.absoluteString)") }
            return nil
        }
    }
}
#endif
