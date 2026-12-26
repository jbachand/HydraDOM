import Foundation

// MARK: - Browser identity and per-request headers (request headers fix)
//
// Every renderer request (document, scripts, module dependencies, stylesheets,
// fonts, images — `ResourceHTTPCache.load` is the funnel) and the JeffJS
// `fetch()` / XHR / WebSocket bridges send what Mobile Safari sends:
//
//   * one User-Agent, from `BrowserUserAgent` (the only place the string is
//     built): Mobile Safari's format for the running OS, the desktop profile
//     Safari-on-macOS's. `HYDRADOM_UA_LEGACY=1` restores the old strings (iOS 17.0 /
//     Version 17.0 + a stray `THDConsumer` suffix, a retail site's app identifier).
//   * `Referer` under the document's referrer policy, and `Sec-Fetch-Site` /
//     `Sec-Fetch-Mode` / `Sec-Fetch-Dest` — computed by the engine's
//     `JeffJSRequestHeaders` (the same rules the JeffJS fetch bridge uses) from
//     the current document (`BrowserRequestContext`). `HYDRADOM_REQUEST_HEADERS_LEGACY=1`
//     emits none of them (the font loader's page `Referer` stays, as before).

nonisolated enum BrowserUserAgent {
    /// `HYDRADOM_UA_LEGACY=1`: the pre-fix strings (A/B).
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_UA_LEGACY"] == "1"

    static let legacyMobile = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1 THDConsumer"
    static let legacyDesktop = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15 THDConsumer"

    /// Mobile Safari on this device's OS (the Mobile and Watch profiles; `DeviceProfile`).
    static let mobile: String = legacy ? legacyMobile
        : mobileUserAgent(os: ProcessInfo.processInfo.operatingSystemVersion)

    /// Safari on macOS (the Desktop profile). macOS Safari freezes the OS token
    /// at `10_15_7`; the Safari version follows the running OS.
    static let desktop: String = legacy ? legacyDesktop : desktopUserAgent(os: ProcessInfo.processInfo.operatingSystemVersion)

    /// Safari's `Version/x.y[.z]` token for an OS version (Safari ships with the OS).
    static func safariVersion(_ os: OperatingSystemVersion) -> String {
        os.patchVersion > 0 ? "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
                            : "\(os.majorVersion).\(os.minorVersion)"
    }

    /// WebKit's frozen `CPU iPhone OS x_y` token per iOS release. From iOS 26 on WebKit
    /// no longer reports the real OS: the token is WebKit's per-release decision and can't
    /// be derived from the version, so it is a table of measured values (no WebKit at
    /// runtime — the app links none, 2026-09-30). The last row whose (major, minor) is
    /// <= the running OS wins; an OS newer than every row gets the newest known token.
    ///
    /// Measured (WKWebView `navigator.userAgent`): iOS 26.0 → `18_6`, 26.2 → `18_7`,
    /// 27.2 → `18_7`. The 26.1 and 27.0/27.1 rows are inferred from their neighbours.
    ///
    /// When a new iOS ships: build Debug, run one reference on a simulator with that OS — `Scripts/visual_loop.sh <any
    /// fixture dir> --engine JeffJS` — and read `referenceUserAgent` / `referenceOS` from the run's
    /// `comparison-meta.json` (`visual_output/<host>/latest/`). Add a row here if the token differs from the newest
    /// one, and note the measurement in the comment above.
    static let frozenIPhoneOSTokens: [(major: Int, minor: Int, token: String)] = [
        (26, 0, "18_6"),   // measured 26.0
        (26, 1, "18_7"),   // measured 26.2
        (27, 0, "18_7"),   // measured 27.2
    ]

    /// The `CPU iPhone OS x_y[_z]` token: before iOS 26 the real version, from 26 on the
    /// frozen token from `frozenIPhoneOSTokens`.
    static func iPhoneOSToken(_ os: OperatingSystemVersion) -> String {
        if os.majorVersion >= 26 {
            let row = frozenIPhoneOSTokens.last { ($0.major, $0.minor) <= (os.majorVersion, os.minorVersion) }
            return (row ?? frozenIPhoneOSTokens[frozenIPhoneOSTokens.count - 1]).token
        }
        return os.patchVersion > 0 ? "\(os.majorVersion)_\(os.minorVersion)_\(os.patchVersion)"
                                   : "\(os.majorVersion)_\(os.minorVersion)"
    }

    static func mobileUserAgent(os: OperatingSystemVersion) -> String {
        "Mozilla/5.0 (iPhone; CPU iPhone OS \(iPhoneOSToken(os)) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariVersion(os)) Mobile/15E148 Safari/604.1"
    }

    static func desktopUserAgent(os: OperatingSystemVersion) -> String {
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariVersion(os)) Safari/605.1.15"
    }

    // MARK: Product token (UA identification, 2026-09-30)
    //
    //   `… Safari/604.1 HydraDOM/<build> JeffJS/<engine short hash>`
    //   `… Safari/604.1 HydraDOM/<build> JSC/<JavaScriptCore version>` (JSC; the
    //   version is omitted when the framework bundle does not report one). Never Gecko/Blink, never a change to the
    //   Safari skeleton. Behind the setting `hydradom.uaIdentify` (settings drawer "Identify the browser app in
    //   the User-Agent", launch arg `-hydradom.uaIdentify 1`); `HYDRADOM_UA_IDENTIFY=1|0` overrides it.
    //   `DeviceProfile` applies `identified(_:)` to every profile's UA, so the header, `navigator.userAgent` and
    //   `appVersion` (both engines) carry the same string.

    static let identifySettingKey = "hydradom.uaIdentify"
    /// The setting's default (the `@AppStorage` in the settings drawer uses it too).
    static let identifyDefault = false

    /// Whether the product token is appended: `HYDRADOM_UA_IDENTIFY` if set, else the setting.
    /// Never with `HYDRADOM_UA_LEGACY=1`.
    static var identify: Bool {
        if legacy { return false }
        switch ProcessInfo.processInfo.environment["HYDRADOM_UA_IDENTIFY"] {
        case "1": return true
        case "0": return false
        default:
            return UserDefaults.standard.object(forKey: identifySettingKey) == nil
                ? identifyDefault : UserDefaults.standard.bool(forKey: identifySettingKey)
        }
    }

    /// `build` and `engineTip` of the bundled `BuildInfo.json` (the same file
    /// `BuildInfo.swift` reads; decoded here too because the boot harness compiles
    /// `Network/` without it). nil when the bundle has none.
    private static let buildIdentity: (build: Int, engineTip: String)? = {
        struct Fields: Decodable { let build: Int; let engineTip: String }
        guard let url = Bundle.main.url(forResource: "BuildInfo", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let f = try? JSONDecoder().decode(Fields.self, from: data) else { return nil }
        return (f.build, f.engineTip)
    }()

    /// JavaScriptCore's framework version (`CFBundleShortVersionString` of the loaded
    /// framework bundle, e.g. "21622.1.22"); nil when not available.
    private static let javaScriptCoreVersion: String? = {
        let info = Bundle(identifier: "com.apple.JavaScriptCore")?.infoDictionary
        let v = (info?["CFBundleShortVersionString"] as? String) ?? (info?["CFBundleVersion"] as? String)
        guard let v, !v.isEmpty, v.allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
        return v
    }()

    /// The selected JS engine (`hydradom.jsEngine`, the engine picker / launch arg).
    static var selectedEngineIsJeffJS: Bool {
        // HOST-13: the engine page scripts run on ("Just" falls back to JeffJS until Just has page bindings).
        JSEngineKind.selected.engine(for: .userAgentToken) == .jeffjs
    }

    /// ` HydraDOM/<build> JeffJS/<hash>` / ` HydraDOM/<build> JSC[/<version>]`
    /// (leading space; "" without build info). `jeffJS` nil = the selected engine.
    static func productToken(jeffJS: Bool? = nil) -> String {
        guard let id = buildIdentity else { return "" }
        let engine: String
        if jeffJS ?? selectedEngineIsJeffJS {
            engine = id.engineTip.isEmpty ? "JeffJS" : "JeffJS/\(id.engineTip.prefix(7))"
        } else {
            engine = javaScriptCoreVersion.map { "JSC/\($0)" } ?? "JSC"
        }
        return " HydraDOM/\(id.build) \(engine)"
    }

    /// The bundled build number (`HydraIdentity.productName`); nil without BuildInfo.json.
    static var buildNumber: Int? { buildIdentity?.build }

    /// `skeleton` (a profile's exact Safari UA) with the product token when `identify`.
    static func identified(_ skeleton: String) -> String {
        identify ? skeleton + productToken() : skeleton
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _current: String = HydraIdentity.mobileUserAgent

    /// The UA of the page being shown (set by the model at every navigation):
    /// requests built without one (images) send it.
    static var current: String {
        get { lock.lock(); defer { lock.unlock() }; return _current }
        set { lock.lock(); _current = newValue; lock.unlock() }
    }
}

nonisolated enum BrowserRequestContext {
    /// `HYDRADOM_REQUEST_HEADERS_LEGACY=1`: no Referer / Sec-Fetch-* emission (A/B).
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_REQUEST_HEADERS_LEGACY"] == "1"
    static let pageNavigationLegacy = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_NAV_LEGACY"] == "1"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _documentURL: URL?
    nonisolated(unsafe) private static var _referrerPolicy: JeffJSReferrerPolicy = .empty
    nonisolated(unsafe) private static var documentReferrerPolicyHeaders: [String: String] = [:]

    // First paint can run before the Just realm opens. Bind its image requests to
    // the parsed document so subsequent fetch and paint operations use the same policy.
    nonisolated(unsafe) private static var justImageDocument: (id: UUID, url: URL, policy: JeffJSReferrerPolicy)?
    static func imageDocument(for id: UUID) -> (url: URL, policy: JeffJSReferrerPolicy)? {
        lock.lock(); defer { lock.unlock() }
        guard let document = justImageDocument, document.id == id else { return nil }
        return (document.url, document.policy)
    }

    /// The document whose subresources are being loaded (the request's client).
    static var documentURL: URL? { lock.lock(); defer { lock.unlock() }; return _documentURL }
    /// Its referrer policy (`.empty` = strict-origin-when-cross-origin).
    static var referrerPolicy: JeffJSReferrerPolicy { lock.lock(); defer { lock.unlock() }; return _referrerPolicy }

    nonisolated(unsafe) private static var pendingPageNavigation: (target: URL, client: URL?, policy: JeffJSReferrerPolicy)?

    /// The page itself starts a navigation to `url` (a link tap, a form submission, `location.href` / `assign` /
    /// `replace`): its request's client is the current document — `Referer` under its policy and `Sec-Fetch-Site`
    /// relative to it, as WebKit sends them — instead of a typed-URL navigation (`Sec-Fetch-Site: none`, no Referer).
    static func notePageNavigation(to url: URL) {
        let url = HSTSStore.upgrade(url)   // the load goes to the HSTS-upgraded URL
        lock.lock(); pendingPageNavigation = (url, _documentURL, _referrerPolicy); lock.unlock()
    }

    nonisolated(unsafe) private static var pendingFrameNavigations: [String: (client: URL, policy: JeffJSReferrerPolicy)] = [:]

    /// `HYDRADOM_FRAME_NAVIGATION_REQUEST_LEGACY=1`: a frame's document request is sent as a typed navigation (no
    /// `Referer`, `Sec-Fetch-Site: none`, `Sec-Fetch-Dest: document`), as before 2026-12-26.
    static let frameNavigationLegacy = ProcessInfo.processInfo.environment["HYDRADOM_FRAME_NAVIGATION_REQUEST_LEGACY"] == "1"

    /// A child navigable's document request (an iframe's `src`, a frame navigation): its client is the embedder
    /// document `client`, so it carries the `Referer` the policy allows (the iframe's `referrerpolicy` attribute,
    /// else the embedder's policy), `Sec-Fetch-Site` relative to the embedder and `Sec-Fetch-Dest: iframe`, as
    /// WebKit sends them (Fetch "navigation request", destination "iframe"). Keyed by target, so frames that load at
    /// once do not take each other's entry.
    static func noteFrameNavigation(to url: URL, client: URL, policy: JeffJSReferrerPolicy?) {
        guard !legacy, !frameNavigationLegacy else { return }
        let url = HSTSStore.upgrade(url)
        lock.lock()
        if pendingFrameNavigations.count > 64 { pendingFrameNavigations.removeAll() }
        pendingFrameNavigations[withoutFragment(url)] = (client, policy ?? _referrerPolicy)
        lock.unlock()
        if ProcessInfo.processInfo.environment["HYDRADOM_FRAME_NAVIGATION_REQUEST_DEBUG"] == "1" {
            print("[FrameRequest] \(url.absoluteString.prefix(90)) client \(client.absoluteString.prefix(60)) policy \((policy ?? .empty).rawValue)")
        }
    }

    private static func takeFrameNavigation(for url: URL?) -> (client: URL, policy: JeffJSReferrerPolicy)? {
        guard let url else { return nil }
        lock.lock(); defer { lock.unlock() }
        return pendingFrameNavigations.removeValue(forKey: withoutFragment(url))
    }

    /// A user navigation (typed URL, home card, reload, back/forward) drops any
    /// page navigation still pending (one the session answered in-document).
    static func noteUserNavigation() {
        lock.lock(); pendingPageNavigation = nil; lock.unlock()
    }

    /// Takes the pending page navigation if `url` is its target (fragments
    /// aside: they are never sent).
    private static func takePageNavigation(for url: URL?) -> (client: URL?, policy: JeffJSReferrerPolicy)? {
        lock.lock(); defer { lock.unlock() }
        guard let p = pendingPageNavigation, let url, withoutFragment(p.target) == withoutFragment(url) else { return nil }
        pendingPageNavigation = nil
        return (p.client, p.policy)
    }

    private static func withoutFragment(_ url: URL) -> String {
        let s = url.absoluteString
        return s.firstIndex(of: "#").map { String(s[..<$0]) } ?? s
    }

    nonisolated(unsafe) private static var navigationReferrers: [String: String] = [:]

    /// `document.referrer` of the document loaded from `url` (HTML §7.4.2.3.3:
    /// the navigation request's referrer after its policy — the `Referer` its
    /// final request carried; "" for a user navigation or when none was sent).
    static func navigationReferrer(for url: URL) -> String {
        lock.lock(); defer { lock.unlock() }
        return navigationReferrers[withoutFragment(url)] ?? ""
    }

    private static func recordNavigationReferrer(_ request: URLRequest) {
        guard let url = request.url else { return }
        lock.lock()
        if navigationReferrers.count > 64 { navigationReferrers.removeAll() }
        navigationReferrers[withoutFragment(url)] = request.value(forHTTPHeaderField: "Referer") ?? ""
        lock.unlock()
    }

    static func setDocument(url: URL?, referrerPolicy: JeffJSReferrerPolicy) {
        lock.lock(); _documentURL = url; _referrerPolicy = referrerPolicy; lock.unlock()
    }

    /// `HTMLFetcher` records a document response's `Referrer-Policy` header.
    static func recordReferrerPolicyHeader(_ value: String?, for url: URL) {
        lock.lock(); documentReferrerPolicyHeaders[url.absoluteString] = value; lock.unlock()
    }

    /// The document's referrer policy: its `Referrer-Policy` response header,
    /// then every `<meta name="referrer">` in tree order (HTML §4.2.5.3: each one
    /// processed replaces the policy; an invalid value is ignored).
    static func documentReferrerPolicy(url: URL, metaContents: [String]) -> JeffJSReferrerPolicy {
        lock.lock()
        let header = documentReferrerPolicyHeaders[url.absoluteString]
        lock.unlock()
        var policy = JeffJSReferrerPolicy.fromHeader(header) ?? .empty
        for content in metaContents {
            if let p = JeffJSReferrerPolicy.fromMetaContent(content) { policy = p }
        }
        return policy
    }

    /// A new document became the page (the model, right after parsing): its URL
    /// is the client of every later renderer request, its policy is the
    /// `Referrer-Policy` header + the `<meta name="referrer">`s of the parsed tree,
    /// and `userAgent` is the UA of requests that set none. A `<meta>` inserted
    /// later by script is not seen.
    @MainActor
    static func beginDocument(_ document: HNode, url: URL, userAgent: String, justImages: Bool = false) {
        var contents: [String] = []
        func walk(_ node: HNode) {
            if node.tagName?.lowercased() == "meta", node.attributes["name"]?.lowercased() == "referrer",
               let content = node.attributes["content"] {
                contents.append(content)
            }
            for child in node.children { walk(child) }
        }
        walk(document)
        BrowserUserAgent.current = userAgent
        let policy = documentReferrerPolicy(url: url, metaContents: contents)
        lock.lock()
        _documentURL = url
        _referrerPolicy = policy
        justImageDocument = justImages ? (document.id, url, policy) : nil
        lock.unlock()
    }

    /// The preload scanner (`DocumentPreloader`) is about to request the subresources of a document that is
    /// still downloading: the same client state `beginDocument` will set after the parse, from the
    /// `Referrer-Policy` header and the `<meta name=referrer>`s seen so far.
    static func beginStreamingDocument(url: URL, metaContents: [String], userAgent: String) {
        BrowserUserAgent.current = userAgent
        setDocument(url: url, referrerPolicy: documentReferrerPolicy(url: url, metaContents: metaContents))
    }

    /// Fetch mode and destination of a renderer request, as WebKit sends them
    /// (checked against WKWebView): classic scripts, stylesheets and images are
    /// `no-cors` (no `crossorigin` attribute is plumbed to the loader), module
    /// scripts `cors`, fonts `no-cors` (WebKit does not fetch fonts in CORS mode,
    /// same- or cross-origin, and sends no `Origin`), `fetch` is JS's (`cors`,
    /// destination "" = `empty`).
    static func modeAndDestination(for kind: ResourceHTTPCache.Kind) -> (mode: String, destination: String) {
        switch kind {
        case .document: return ("navigate", "document")   // no Sec-Fetch-User: WebKit sends none
        case .script: return ("no-cors", "script")
        case .moduleScript: return ("cors", "script")
        case .stylesheet: return ("no-cors", "style")
        case .font: return ("no-cors", "font")
        case .image: return ("no-cors", "image")
        case .fetch: return ("cors", "")
        case .other: return ("no-cors", "")
        }
    }

    /// What a redirect needs to recompute the headers for its next hop.
    nonisolated struct Hop: Sendable {
        let documentURL: URL?
        let mode: String
        let destination: String
        let referrer: JeffJSRequestReferrer
        let documentPolicy: JeffJSReferrerPolicy
        let userNavigation: Bool
    }

    /// Adds the User-Agent (when the caller set none; the image loader used to
    /// send CFNetwork's) and, unless legacy, the
    /// Referer and Fetch Metadata headers for a renderer request of `kind`.
    /// A `Referer` the caller set (the font loader's page URL) is the referrer
    /// *source*; the header sent is what the policy allows. Returns the state a
    /// redirect needs (nil when legacy).
    static func prepare(_ request: inout URLRequest, kind: ResourceHTTPCache.Kind) -> Hop? {
        if !BrowserUserAgent.legacy, request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(BrowserUserAgent.current, forHTTPHeaderField: "User-Agent")
        }
        guard !legacy else { return nil }
        var (mode, destination) = modeAndDestination(for: kind)
        let frame = kind == .document ? takeFrameNavigation(for: request.url) : nil
        if frame != nil { destination = "iframe" }
        let page = kind == .document && frame == nil ? takePageNavigation(for: request.url) : nil
        let userNavigation = kind == .document && page == nil && frame == nil
        let explicit = request.value(forHTTPHeaderField: "Referer").flatMap(URL.init(string:))
        let hop = Hop(documentURL: frame?.client ?? (userNavigation ? nil : (page?.client ?? documentURL)),
                      mode: mode, destination: destination,
                      referrer: explicit.map { .url($0) } ?? .client,
                      documentPolicy: frame?.policy ?? page?.policy ?? referrerPolicy,
                      userNavigation: userNavigation)
        apply(hop, to: &request, previousURLs: [])
        // `Origin`: WebKit sends the document's on every module-script request (cors
        // mode, same-origin too) and none on fonts (the font loader used to add one).
        if kind == .moduleScript, let doc = hop.documentURL, let origin = JeffJSRequestHeaders.serializedOrigin(doc) {
            request.setValue(origin, forHTTPHeaderField: "Origin")
        } else if kind == .font {
            request.setValue(nil, forHTTPHeaderField: "Origin")
        } else if kind == .document {
            // Every Safari navigation (Upgrade Insecure Requests §3.2.1, as WKWebView sends it).
            request.setValue("1", forHTTPHeaderField: "Upgrade-Insecure-Requests")
            if ResourceHTTPCache.navigationIsReload, request.value(forHTTPHeaderField: "Cache-Control") == nil {
                request.setValue("max-age=0", forHTTPHeaderField: "Cache-Control")
            }
        }
        if let accept = webKitAccept(for: kind) {
            request.setValue(accept, forHTTPHeaderField: "Accept")
        }
        return hop
    }

    /// The `Accept` WebKit sends per destination (WKWebView on the iOS 26
    /// simulator, echo-server capture 2026-09-28/29), whatever the loader
    /// asked for: a navigation's full list (ours sent `text/html,
    /// application/xhtml+xml`, a header no browser sends), `*/*` for classic
    /// and module scripts and fonts, WebKit's image list for images. `fetch`
    /// / XHR keep the page's own value (the bridges default it to `*/*`).
    static func webKitAccept(for kind: ResourceHTTPCache.Kind) -> String? {
        switch kind {
        case .document: return "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        case .script, .moduleScript, .font: return "*/*"
        case .stylesheet: return "text/css,*/*;q=0.1"
        case .image:
            #if os(watchOS)
            return watchImageAccept
            #else
            return "image/webp,image/avif,image/jxl,image/heic,image/heic-sequence,video/*;q=0.8,image/png,image/svg+xml,image/*;q=0.8,*/*;q=0.5"
            #endif
        case .fetch, .other: return nil
        }
    }

    #if os(watchOS)
    /// Apple Watch (watch rendering fix): WebKit's image list without the formats this device cannot decode
    /// (`ResourceMIMEType.negotiableImageTypesDecodable`: watchOS ImageIO has no AVIF / WebP / JPEG XL decoder).
    static let watchImageAccept: String = {
        // `HYDRADOM_WATCH_IMAGE_ACCEPT_ALL=1`: WebKit's full list (A/B; seeds a stale cache for the retry path).
        if ProcessInfo.processInfo.environment["HYDRADOM_WATCH_IMAGE_ACCEPT_ALL"] == "1" {
            return "image/webp,image/avif,image/jxl,image/heic,image/heic-sequence,video/*;q=0.8,image/png,image/svg+xml,image/*;q=0.8,*/*;q=0.5"
        }
        let negotiated = ["image/webp", "image/avif", "image/jxl"].filter { ResourceMIMEType.imageTypeDecodable($0) }
        return (negotiated + ["image/heic", "image/heic-sequence", "video/*;q=0.8", "image/png", "image/svg+xml",
                              "image/*;q=0.8", "*/*;q=0.5"]).joined(separator: ",")
    }()
    #endif

    /// `redirectedFrom`: on a redirect, the `Referer` the previous hop sent (nil = none).
    static func apply(_ hop: Hop, to request: inout URLRequest, previousURLs: [URL],
                      redirectedFrom previousReferer: String?? = .none) {
        applyHeaders(hop, to: &request, previousURLs: previousURLs)
        if case .some(let previous) = previousReferer {
            if let previous {
                if let now = request.value(forHTTPHeaderField: "Referer"), now.count > previous.count {
                    request.setValue(previous, forHTTPHeaderField: "Referer")
                }
            } else {
                request.setValue(nil, forHTTPHeaderField: "Referer")
            }
        }
        if hop.destination == "document" || hop.destination == "iframe" { recordNavigationReferrer(request) }
    }

    private static func applyHeaders(_ hop: Hop, to request: inout URLRequest, previousURLs: [URL]) {
        JeffJSRequestHeaders.apply(to: &request, documentURL: hop.documentURL,
                                   mode: hop.mode, destination: hop.destination,
                                   referrer: hop.referrer, documentPolicy: hop.documentPolicy,
                                   previousURLs: previousURLs, userNavigation: hop.userNavigation,
                                   // WebKit never sends `Sec-Fetch-User` (WKWebView capture:
                                   // no navigation carried it); Chrome's header on a Safari UA
                                   // is a tell.
                                   sendUserHeader: false)
    }
}
