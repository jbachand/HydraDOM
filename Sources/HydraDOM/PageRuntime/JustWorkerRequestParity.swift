// JustWorkerRequestParity.swift — what a Just page's dedicated workers send and expose, made like the browser app's
// workers (renderengine/JS/WebWorkers.swift) (a browser app request parity).
//
// A loopback header capture of both apps found:
//   1. `fetch()` / XHR inside a worker made no request at all: the worker's runtime had no fetch transport (Just's
//      `JustFetchSettings.defaultHost` is nil in the app, and nothing configured the worker realm), so every request
//      failed before the network. the browser app's workers fetch with the page's User-Agent, cookie jar and
//      Referer / Sec-Fetch-* (WebWorkersGlue `fetch` over the page's network funnel). Now `workerStarted` gives each
//      worker realm a URLSession transport, the page's User-Agent, the page's cookie jar and the worker's URL as the
//      realm base URL (relative URLs threw "URL is not valid …" without it); the engine adds Origin,
//      Referer and Sec-Fetch-* from the worker's own URL (Fetch §4.1: the worker global is the request's client).
//   2. The worker script request's `Accept` was `application/javascript,text/javascript,*/*;q=0.1`, a value no
//      browser sends; WebKit and the browser app send `*/*` (`BrowserRequestContext.webKitAccept(.script)`).
//      `Sec-Fetch-Dest: worker` / `Sec-Fetch-Mode: same-origin` are kept: that is what WebKit sends for a worker
//      script (the browser app sends its classic-script `script` / `no-cors` there).
//   3. `isSecureContext` was missing from the worker global (the browser app's workers answer it): defined from the
//      creating document's URL (a dedicated worker is same-origin with it; HTML §8.1.3.4's potentially trustworthy
//      origins, as JustPageCompat's window getter).
// Switches: `HYDRADOM_JUST_WORKER_FETCH_LEGACY=1` = no worker transport (fetch fails, the old behaviour);
// `HYDRADOM_JUST_WORKER_ACCEPT_LEGACY=1` = the old script Accept; `HYDRADOM_JUST_WORKER_SECURE_LEGACY=1` = no isSecureContext;
// `HYDRADOM_JUST_WORKER_REQUEST_DEBUG=1` prints `[JustWorkerRequest] …`.

import Foundation
import Just

nonisolated enum JustWorkerRequestParity {
    static let fetchLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_WORKER_FETCH_LEGACY"] == "1"
    static let acceptLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_WORKER_ACCEPT_LEGACY"] == "1"
    static let secureLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_WORKER_SECURE_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_WORKER_REQUEST_DEBUG"] == "1"

    /// The `Accept` of a worker's main script and its `importScripts`.
    static var scriptAccept: String {
        acceptLegacy ? "application/javascript,text/javascript,*/*;q=0.1"
            : (BrowserRequestContext.webKitAccept(for: .script) ?? "*/*")
    }

    /// Worker thread, before the worker's script runs (`JustWorkerHost.workerStarted`).
    static func configure(_ context: JustContext, worker: JustWorkerInfo, transport: JustFetchHost, userAgent: String,
                          cookies: (any JustCookieJar)?, documentURL: URL) {
        if !fetchLegacy {
            let settings = context.fetchSettings
            settings.host = transport
            settings.userAgent = userAgent
            // Relative `fetch('/x')` / `new Request('/x')` resolve against the realm's base URL, which the worker
            // scope does not set (Just resolves importScripts against the scope URL only): the worker's URL.
            if context.baseURL == nil, !worker.url.isEmpty { context.baseURL = worker.url }
            if let scheme = documentURL.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                settings.cookieJar = cookies
            }
        }
        if !secureLegacy {
            let secure = isPotentiallyTrustworthy(documentURL)
            let source = "(function(g){ if (!('isSecureContext' in g)) Object.defineProperty(g, 'isSecureContext', "
                + "{ get: function() { return \(secure); }, enumerable: true, configurable: true }); })(globalThis)"
            let v = context.eval(source: source, filename: "<just-worker-identity>")
            if v.isException || context.hasException { context.release(context.takeException()) } else { context.release(v) }
        }
        if debug {
            print("[JustWorkerRequest] worker \(worker.id) \(worker.url.prefix(90)): fetch \(fetchLegacy ? "off (legacy)" : "on")"
                  + ", isSecureContext \(secureLegacy ? "legacy" : String(isPotentiallyTrustworthy(documentURL)))")
        }
    }

    static func isPotentiallyTrustworthy(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "https" || scheme == "wss" || scheme == "file" { return true }
        let host = (url.host ?? "").lowercased()
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" || host.hasSuffix(".localhost")
    }
}
