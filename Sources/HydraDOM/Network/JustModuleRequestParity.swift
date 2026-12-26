// JustModuleRequestParity.swift — module script requests of Just pages, made like the browser app's (a browser app
// request parity).
//
// A loopback header capture of both apps found two places where a browser app's module scripts
// (`HTMLFetcher.fetchJustModule`, the Just module loader's fetch) went out differently from the browser app's
// (`fetchScriptResponse(module: true)` through `ResourceHTTPCache.load`):
//   1. Cookies. `fetchJustModule` asked URLSession to handle cookies (`httpShouldHandleCookies`), but the renderer
//      session has no cookie storage of its own (the page's cookies live in `HydraCookieJars`), so a same-origin module
//      and every `import()` went out with no `Cookie` header where the browser app sends the page's cookies.
//      Now the jar's `Cookie:` is attached (`HydraCookieJars.prepare`, the funnel every renderer request uses) when the
//      module's credentials mode allows it, and its `Set-Cookie` is stored.
//   2. Two requests per `<script type=module>`. The preload scanner fetches module scripts ahead of the parser
//      (`DocumentPreloader` → `ScriptFetchCoalescer`), but only the JeffJS path took that response; the Just loader
//      fetched again. Now the Just loader takes the preloaded response for a same-origin JavaScript module with no
//      `integrity` and the default credentials (the cases where the preload request was the same request).
//      The preloaded response carries no MIME type, so it is accepted as JavaScript (as the browser app's path does).
//      Switches: `HYDRADOM_JUST_MODULE_COOKIES_LEGACY=1` = URLSession's cookie handling (no Cookie header, the old
//      behaviour); `HYDRADOM_JUST_MODULE_PRELOAD_LEGACY=1` = always a second request; `HYDRADOM_JUST_MODULE_REQUEST_DEBUG=1` prints
//      `[JustModuleRequest] …`.

import Foundation

nonisolated enum JustModuleRequestParity {
    static let cookiesLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_MODULE_COOKIES_LEGACY"] == "1"
    static let preloadLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_MODULE_PRELOAD_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_MODULE_REQUEST_DEBUG"] == "1"

    /// Attaches the page jar's cookies to a module request (nil: no cookies for this request, or legacy).
    static func attachCookies(_ request: inout URLRequest, sendsCookies: Bool) -> HydraCookieJars.Hop? {
        guard !cookiesLegacy else { return nil }
        guard sendsCookies else {
            request.httpShouldHandleCookies = false
            request.setValue(nil, forHTTPHeaderField: "Cookie")
            return nil
        }
        let hop = HydraCookieJars.prepare(&request, kind: .moduleScript)   // nil under HYDRADOM_COOKIES_LEGACY: URLSession's
        if debug {
            print("[JustModuleRequest] cookies \(request.url?.absoluteString.prefix(100) ?? "") "
                  + (request.value(forHTTPHeaderField: "Cookie") == nil ? "none" : "attached"))
        }
        return hop
    }

    /// The preload scanner's response for this module, when the preload was the same request.
    static func takePreloaded(url: URL, documentURL: URL, userAgent: String, json: Bool, credentials: String,
                              integrity: String) async -> (source: String, url: URL, mimeType: String?)? {
        guard !preloadLegacy, DocumentPreloadScanner.enabled, !json, credentials == "same-origin",
              integrity.trimmingCharacters(in: .whitespaces).isEmpty,
              url.scheme == "http" || url.scheme == "https",
              JeffJSRequestHeaders.sameOrigin(documentURL, url) else { return nil }
        let key = ScriptFetchCoalescer.key(url: url, userAgent: userAgent, module: true)
        guard let response = try? await ScriptFetchCoalescer.shared.take(key: key) else { return nil }
        // A redirect off the document's origin needed CORS checks the preload did not make: fetch again.
        guard response.hasSameOrigin(as: documentURL) else {
            if debug { print("[JustModuleRequest] preload of \(url.absoluteString.prefix(100)) left the origin: refetch") }
            return nil
        }
        if debug { print("[JustModuleRequest] preloaded \(url.absoluteString.prefix(100))") }
        return (response.text, response.urls?.last ?? url, nil)
    }
}
