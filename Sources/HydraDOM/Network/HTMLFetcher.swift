import Foundation
import CryptoKit

/// Errors that can occur during HTML fetching.
nonisolated public enum HTMLFetchError: Error, Sendable, LocalizedError {
    case invalidURL
    case networkError(any Error)
    case invalidResponse(Int)
    /// HTTP error with status code and optional response body from the server.
    case httpError(statusCode: Int, body: String?)
    case decodingError
    /// Server returned a Content-Type that doesn't match what was requested
    /// (e.g. `application/json` when expecting JavaScript).
    case contentTypeMismatch(url: URL, expected: String, actual: String)
    /// A navigation whose response is a PDF (`application/pdf`, or `%PDF-` bytes under a non-HTML type).
    /// Not an error to the user: Safari hands these to PDFKit, and so do we (phone `PDFDocumentViewer`,
    /// watch `WatchPDFView`). Thrown by `fetchText` for documents so no caller parses the bytes as HTML.
    case pdfDocument(data: Data, finalURL: URL)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid URL"
        case .networkError(let error): return "Network error: \(error.localizedDescription)"
        case .invalidResponse(let code): return "Server returned HTTP \(code)"
        case .httpError(let code, _): return "Server returned HTTP \(code)"
        case .decodingError: return "Failed to decode HTML content"
        case .contentTypeMismatch(let url, _, let actual): return "\(url.lastPathComponent): server returned \(actual) instead of JavaScript"
        case .pdfDocument(let data, let url): return "\(url.lastPathComponent) is a PDF (\(data.count) bytes)"
        }
    }
}

/// Fetches HTML content from a URL. `nonisolated` + a `@concurrent` `fetchText` (perf fix, style off the main thread):
/// decoding a response (a 186 KB sheet, a 4.8 MB bundle) no longer runs on the main actor of the caller. A page's POST
/// form navigation waiting for its document request (phone; the watch keeps its own `WatchFormPost`). Set by the model
/// when a form with `method=post` is submitted, taken once by the next document request for that URL
/// (`HTMLFetcher.fetchText`), which then goes out as a POST with the body. Before 2026-10-20 the phone dropped every
/// POST submission (a page's desktop login did nothing).
nonisolated public enum FormPostNavigation {
    public struct Pending: Sendable {
        public let url: URL
        public let body: Data
        public let contentType: String
        public let origin: String?
        public init(url: URL, body: Data, contentType: String, origin: String?) {
            self.url = url; self.body = body; self.contentType = contentType; self.origin = origin
        }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pending: Pending?

    public static func set(_ p: Pending) { lock.lock(); pending = p; lock.unlock() }

    private static func matches(_ p: Pending, _ url: URL) -> Bool {
        p.url.absoluteString == url.absoluteString || HSTSStore.upgrade(p.url).absoluteString == url.absoluteString
    }

    /// A POST is pending for `url` (the model skips its page HTML cache for it).
    public static func has(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return pending.map { matches($0, url) } ?? false
    }

    static func take(for url: URL) -> Pending? {
        lock.lock(); defer { lock.unlock() }
        guard let p = pending, matches(p, url) else { return nil }
        pending = nil
        return p
    }
}

nonisolated public struct HTMLFetcher: Sendable {
    private let session: URLSession
    /// Safari on macOS for the running OS (`BrowserUserAgent`, the one source of the UA strings).
    public static var defaultDesktopUserAgent: String { DeviceProfile.desktop.userAgent }   // + the optional product token

    /// The renderer's HTTP cache (`ResourceHTTPCache`: own directory, per-
    /// platform byte budget, HTTP semantics, revalidation on reload).
    public static var sharedResourceCache: URLCache { ResourceHTTPCache.shared }

    /// The renderer session: every document, script, stylesheet, font and
    /// image request goes through it and `ResourceHTTPCache.shared`.
    static let cachedSession: URLSession = URLSession(configuration: ResourceHTTPCache.configuration())

    /// Clears all cached network responses (HTML, scripts, CSS, images).
    public static func clearCache() {
        sharedResourceCache.removeAllCachedResponses()
    }

    public init(session: URLSession? = nil) {
        self.session = session ?? Self.cachedSession
    }

    /// The document follows the same HTTP rules as its subresources
    /// (`ResourceHTTPCache.policy`): fresh → from cache, stale → revalidated,
    /// reload → revalidated. (It used to be revalidated on every navigation
    /// because the session replayed everything else from cache forever; with
    /// `returnCacheDataElseLoad` gone that special case is not needed.)
    /// Fetch HTML string from a URL.
    public func fetch(url: URL, userAgent: String = HTMLFetcher.defaultDesktopUserAgent) async throws -> String {
        try await fetchText(url: url, acceptHeader: "text/html,application/xhtml+xml", userAgent: userAgent,
                            kind: .document, isDocument: true).text
    }

    /// Fetch HTML string from a URL, returning the final URL after any redirects.
    /// Use the returned URL as the base URL for relative resource resolution.
    /// `preload`: run the preload scanner over the body while it downloads (`DocumentPreloader`:
    /// stylesheets and scripts are requested before the document is complete).
    public func fetchWithFinalURL(url: URL, userAgent: String = HTMLFetcher.defaultDesktopUserAgent,
                                  preload: Bool = false, preloadScripts: Bool = true,
                                  acceptHTTPErrorResponse: Bool = false) async throws -> (html: String, finalURL: URL) {
        let preloader = preload && DocumentPreloadScanner.enabled
            ? DocumentPreloader(documentURL: url, fetcher: self, userAgent: userAgent, scripts: preloadScripts) : nil
        let result = try await fetchText(url: url, acceptHeader: "text/html,application/xhtml+xml", userAgent: userAgent,
                                         kind: .document, isDocument: true, preloader: preloader,
                                         acceptHTTPErrorResponse: acceptHTTPErrorResponse)
        return (html: result.text, finalURL: result.finalURL)
    }

    /// Fetch CSS text from a URL.
    public func fetchStylesheet(url: URL, userAgent: String = HTMLFetcher.defaultDesktopUserAgent) async throws -> String {
        let perfStart = PerfTrace.enabled ? CFAbsoluteTimeGetCurrent() : 0
        defer { if PerfTrace.enabled { PerfTrace.count("css.http.fetchStylesheet", ms: (CFAbsoluteTimeGetCurrent() - perfStart) * 1000) } }
        // Perf fix: concurrent requests for one sheet share one network request.
        let key = "\(ObjectIdentifier(session).hashValue)|\(userAgent)|\(url.absoluteString)"
        let fetcher = self
        return try await StylesheetFetchCoalescer.shared.text(key: key) {
            if PerfTrace.enabled { PerfTrace.count("css.http.request", ms: 0) }
            return try await fetcher.fetchText(url: url, acceptHeader: "text/css,*/*;q=0.1", userAgent: userAgent,
                                               kind: .stylesheet).text
        }
    }

    /// Fetch JavaScript source from a URL.
    ///
    /// Rejects responses whose Content-Type is clearly non-JavaScript
    /// (e.g. `application/json` from an API returning a 200 error page).
    /// `module`: a module script (fetched in CORS mode, `Sec-Fetch-Mode: cors` + `Origin`).
    public func fetchScript(url: URL, userAgent: String = HTMLFetcher.defaultDesktopUserAgent,
                            module: Bool = false) async throws -> String {
        try await fetchScriptResponse(url: url, userAgent: userAgent, module: module).text
    }

    func fetchScriptResponse(url: URL, userAgent: String, module: Bool = false) async throws -> ScriptFetchResponse {
        // The preload's result includes the actual response origin trail.
        if DocumentPreloadScanner.enabled,
           let response = try? await ScriptFetchCoalescer.shared.take(key: ScriptFetchCoalescer.key(url: url, userAgent: userAgent, module: module)) {
            return response
        }
        return try await fetchScriptNetwork(url: url, userAgent: userAgent, module: module, priority: nil)
    }

    private func fetchScriptNetwork(url: URL, userAgent: String, module: Bool, priority: Float?) async throws -> ScriptFetchResponse {
        let origin = ScriptFetchOriginTrace()
        let result = try await fetchText(
            url: url,
            acceptHeader: "application/javascript,text/javascript,*/*;q=0.1",
            userAgent: userAgent,
            rejectMIMETypes: ["application/json"],
            kind: module ? .moduleScript : .script,
            priority: priority,
            scriptOrigin: origin
        )
        return ScriptFetchResponse(text: result.text, urls: origin.urlsForResponse(request: url, final: result.finalURL))
    }

    // Isolate CORS image responses from the renderer's shared no-cors HTTP cache
    // and keep credential handling in the requesting document's cookie jar.
    private static let corsImageSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration)
    }()

    @concurrent
    func fetchCORSImage(url: URL, documentURL: URL, credentials: Bool, referrerPolicy: String) async throws
        -> (Data, URLResponse) {
        guard let documentScheme = documentURL.scheme?.lowercased(),
              documentScheme == "http" || documentScheme == "https",
              let documentOrigin = JeffJSRequestHeaders.serializedOrigin(documentURL) else {
            throw URLError(.unsupportedURL)
        }
        let userAgent = BrowserUserAgent.current
        let cookies = HydraCookieJars.countingJar(for: documentURL)
        let delegate = ResourceRedirectDelegate()
        var nextURL = url
        var previousURLs: [URL] = []
        var previousReferer: String??
        var policy = JeffJSReferrerPolicy(token: referrerPolicy) ?? .empty
        var corsResponse = false
        var originTainted = false

        for _ in 0...20 {
            try Task.checkCancellation()
            guard let scheme = nextURL.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  nextURL.host != nil, nextURL.user == nil, nextURL.password == nil else {
                throw URLError(.unsupportedURL)
            }
            nextURL = HSTSStore.upgrade(nextURL)
            if documentScheme == "https", nextURL.scheme?.lowercased() == "http" {
                throw URLError(.secureConnectionFailed)
            }
            // Fetch redirect taint is set when a foreign hop changes origin.
            // Visits through that origin stay subject to CORS even when they return home.
            if let previous = previousURLs.last, !JeffJSRequestHeaders.sameOrigin(documentURL, previous),
               !JeffJSRequestHeaders.sameOrigin(previous, nextURL) {
                originTainted = true
            }
            corsResponse = corsResponse || !JeffJSRequestHeaders.sameOrigin(documentURL, nextURL)
            let origin = originTainted ? "null" : documentOrigin
            let includeCookies = credentials || !corsResponse
            var request = URLRequest(url: nextURL)
            request.httpShouldHandleCookies = false
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(BrowserRequestContext.webKitAccept(for: .image), forHTTPHeaderField: "Accept")
            if !BrowserRequestContext.legacy {
                let hop = BrowserRequestContext.Hop(documentURL: documentURL, mode: "cors", destination: "image",
                                                    referrer: .client, documentPolicy: policy, userNavigation: false)
                BrowserRequestContext.apply(hop, to: &request, previousURLs: previousURLs, redirectedFrom: previousReferer)
            }
            if corsResponse { request.setValue(origin, forHTTPHeaderField: "Origin") }
            if includeCookies {
                let sameSite = JeffJSRequestHeaders.sameSite(documentURL, nextURL)
                    && previousURLs.allSatisfy { JeffJSRequestHeaders.sameSite(documentURL, $0) }
                request.setValue(cookies.cookieHeader(for: nextURL, sameSite: sameSite), forHTTPHeaderField: "Cookie")
            }
            let (data, response) = try await Self.corsImageSession.data(for: request, delegate: delegate)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            HSTSStore.noteResponse(http)
            if corsResponse {
                let allowOrigin = http.value(forHTTPHeaderField: "Access-Control-Allow-Origin")
                let allowCredentials = http.value(forHTTPHeaderField: "Access-Control-Allow-Credentials") == "true"
                guard credentials ? (allowOrigin == origin && allowCredentials) : (allowOrigin == origin || allowOrigin == "*")
                else { throw URLError(.userAuthenticationRequired) }
            }
            if includeCookies {
                let lines = JeffJSCookieParsing.setCookieLines(from: http)
                if !lines.isEmpty { cookies.store(setCookieLines: lines, for: nextURL) }
            }
            if [301, 302, 303, 307, 308].contains(http.statusCode),
               let location = http.value(forHTTPHeaderField: "Location"),
               let redirected = URL(string: location, relativeTo: nextURL)?.absoluteURL {
                previousURLs.append(nextURL)
                previousReferer = .some(request.value(forHTTPHeaderField: "Referer"))
                policy = JeffJSReferrerPolicy.fromHeader(http.value(forHTTPHeaderField: "Referrer-Policy")) ?? policy
                nextURL = redirected
                continue
            }
            let headers = http.value(forHTTPHeaderField: "Content-Type").map { ["Content-Type": $0] }
            guard (200...299).contains(http.statusCode),
                  let imageResponse = HTTPURLResponse(url: http.url ?? nextURL, statusCode: http.statusCode,
                                                       httpVersion: nil, headerFields: headers) else {
                throw HTMLFetchError.invalidResponse(http.statusCode)
            }
            return (data, imageResponse)
        }
        throw URLError(.httpTooManyRedirects)
    }

    /// Modules use CORS and the requesting document's origin throughout the redirect chain.
    @concurrent
    func fetchJustModule(url: URL, documentURL: URL, userAgent: String, json: Bool, credentials: String,
                         integrity: String) async throws
        -> (source: String, url: URL, mimeType: String?) {
        if url.scheme == "data" {
            let (data, response) = try await session.data(from: url)
            guard Self.matchesScriptIntegrity(data, integrity) else { throw URLError(.cannotDecodeContentData) }
            return (String(decoding: data, as: UTF8.self), response.url ?? url, response.mimeType)
        }
        // The preload scanner's request for this module (JustModuleRequestParity.swift; the browser app's
        // fetchScriptResponse).
        if let preloaded = await JustModuleRequestParity.takePreloaded(url: url, documentURL: documentURL, userAgent: userAgent,
                                                                      json: json, credentials: credentials, integrity: integrity) {
            return preloaded
        }
        let delegate = ResourceRedirectDelegate()
        var nextURL = url
        for _ in 0...20 {
            guard let scheme = nextURL.scheme, scheme == "https" || scheme == "http",
                  nextURL.user == nil, nextURL.password == nil else { throw URLError(.unsupportedURL) }
            nextURL = HSTSStore.upgrade(nextURL)
            if documentURL.scheme == "https", nextURL.scheme == "http" { throw URLError(.secureConnectionFailed) }
            let crossOrigin = !JeffJSRequestHeaders.sameOrigin(documentURL, nextURL)
            let origin = JeffJSRequestHeaders.serializedOrigin(documentURL) ?? "null"
            var request = URLRequest(url: nextURL)
            request.cachePolicy = ResourceHTTPCache.policy(for: request, kind: .moduleScript)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(json ? "application/json,*/*;q=0.1" : "application/javascript,text/javascript,*/*;q=0.1",
                             forHTTPHeaderField: "Accept")
            _ = BrowserRequestContext.prepare(&request, kind: .moduleScript)
            request.setValue(origin, forHTTPHeaderField: "Origin")
            let sendsCookies = credentials == "include" || (credentials == "same-origin" && !crossOrigin)
            request.httpShouldHandleCookies = sendsCookies
            // Cookies from the page's jar, as every other renderer request (JustModuleRequestParity.swift).
            let cookieHop = JustModuleRequestParity.attachCookies(&request, sendsCookies: sendsCookies)
            let (data, response) = try await session.data(for: request, delegate: delegate)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            HSTSStore.noteResponse(http)
            cookieHop?.storeResponse(http)
            if crossOrigin {
                let allow = http.value(forHTTPHeaderField: "Access-Control-Allow-Origin")
                let credentialed = credentials == "include"
                let allowCredentials = http.value(forHTTPHeaderField: "Access-Control-Allow-Credentials") == "true"
                guard (allow == origin || (!credentialed && allow == "*")), !credentialed || allowCredentials
                else { throw URLError(.userAuthenticationRequired) }
            }
            if [301, 302, 303, 307, 308].contains(http.statusCode),
               let location = http.value(forHTTPHeaderField: "Location"),
               let redirected = URL(string: location, relativeTo: nextURL)?.absoluteURL {
                nextURL = redirected
                continue
            }
            guard (200...299).contains(http.statusCode) else { throw HTMLFetchError.invalidResponse(http.statusCode) }
            guard Self.matchesScriptIntegrity(data, integrity) else { throw URLError(.cannotDecodeContentData) }
            return (String(decoding: data, as: UTF8.self), http.url ?? nextURL,
                    http.value(forHTTPHeaderField: "Content-Type") ?? "")
        }
        throw URLError(.httpTooManyRedirects)
    }

    static func matchesScriptIntegrity(_ data: Data, _ integrity: String) -> Bool {
        let entries = integrity.split(whereSeparator: \.isWhitespace)
        for algorithm in ["sha512", "sha384", "sha256"] {
            let prefix = algorithm + "-"
            let candidates = entries.filter { $0.hasPrefix(prefix) }
            if candidates.isEmpty { continue }
            let digest: Data
            switch algorithm {
            case "sha512": digest = Data(SHA512.hash(data: data))
            case "sha384": digest = Data(SHA384.hash(data: data))
            default: digest = Data(SHA256.hash(data: data))
            }
            return candidates.contains {
                let encoded = $0.dropFirst(prefix.count).prefix { $0 != "?" }
                return Data(base64Encoded: String(encoded)) == digest
            }
        }
        return true
    }

    nonisolated private final class ResourceRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// The preload scanner's request for a script the parser will want (`ScriptFetchCoalescer`).
    func prefetchScript(url: URL, userAgent: String, module: Bool) async {
        let fetcher = self
        await ScriptFetchCoalescer.shared.prefetch(key: ScriptFetchCoalescer.key(url: url, userAgent: userAgent, module: module)) {
            try await fetcher.fetchScriptNetwork(url: url, userAgent: userAgent, module: module,
                                                priority: URLSessionTask.lowPriority)
        }
    }

    /// Fetch a binary resource (web font, etc.). `referer` is the referrer source: the `Referer` sent is what the
    /// document's referrer policy allows for it (`BrowserRequestContext`; the raw URL under
    /// `HYDRADOM_REQUEST_HEADERS_LEGACY=1`) — some CDNs (a product site's `/wss/fonts`) return nothing without one.
    /// `userAgent` nil = the page's (`BrowserUserAgent.current`).
    public func fetchData(
        url: URL,
        referer: URL? = nil,
        acceptHeader: String = "*/*",
        userAgent: String? = nil
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(userAgent ?? BrowserUserAgent.current, forHTTPHeaderField: "User-Agent")
        request.setValue(acceptHeader, forHTTPHeaderField: "Accept")
        if let referer {
            request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
            if let scheme = referer.scheme, let host = referer.host {
                request.setValue("\(scheme)://\(host)", forHTTPHeaderField: "Origin")
            }
        }
        let (data, response) = try await ResourceHTTPCache.load(request, kind: .font, session: session)
        if let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            throw HTMLFetchError.httpError(statusCode: httpResponse.statusCode, body: nil)
        }
        return data
    }

    @concurrent
    private func fetchText(url: URL, acceptHeader: String, userAgent: String, rejectMIMETypes: Set<String> = [],
                           kind: ResourceHTTPCache.Kind = .other,
                           isDocument: Bool = false,
                           preloader: DocumentPreloader? = nil,
                           acceptHTTPErrorResponse: Bool = false,
                           priority: Float? = nil,
                           scriptOrigin: ScriptFetchOriginTrace? = nil) async throws -> (text: String, finalURL: URL) {
        var request = URLRequest(url: url)
        // Set a browser-like User-Agent to avoid being blocked
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(acceptHeader, forHTTPHeaderField: "Accept")
        // A form POST navigation (HTML §4.10.21.3 "submit as entity body").
        if isDocument, let post = FormPostNavigation.take(for: url) {
            request.httpMethod = "POST"
            request.httpBody = post.body
            request.setValue(post.contentType, forHTTPHeaderField: "Content-Type")
            if let origin = post.origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
            print("[Form] POST \(url.absoluteString.prefix(120)) \(post.body.count) bytes")
        }

        let data: Data, response: URLResponse
        if let preloader {
            // The body streams through the preload scanner as it arrives (not a PDF's).
            let isPDF = PDFResponse.Flag()
            (data, response) = try await ResourceHTTPCache.loadStreaming(request, kind: kind, session: session,
                onResponse: { response in
                    if PDFResponse.declaredPDF(response) { isPDF.set(); return }
                    let finalURL = response.url ?? url
                    // The scanner's requests use the document's referrer policy: its header is needed now.
                    let referrerPolicy = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Referrer-Policy")
                    BrowserRequestContext.recordReferrerPolicyHeader(referrerPolicy, for: finalURL)
                    if (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? true {
                        preloader.responseArrived(finalURL: finalURL)
                    }
                },
                onBytes: { bytes, final in if !isPDF.value { preloader.feed(bytes, final: final) } })
        } else {
            (data, response) = try await ResourceHTTPCache.load(request, kind: kind, session: session,
                                                                 priority: priority, scriptOrigin: scriptOrigin)
        }

        if !acceptHTTPErrorResponse, let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            let body = String(data: data, encoding: .utf8)
            throw HTMLFetchError.httpError(statusCode: httpResponse.statusCode, body: body)
        }

        // Reject responses whose MIME type clearly doesn't match what the caller
        // expects (e.g. a JSON error page served with HTTP 200 for a script URL).
        if !rejectMIMETypes.isEmpty,
           let httpResponse = response as? HTTPURLResponse,
           let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")?.lowercased() {
            let mime = contentType.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces) ?? contentType
            if rejectMIMETypes.contains(mime) {
                throw HTMLFetchError.contentTypeMismatch(url: url, expected: acceptHeader, actual: mime)
            }
        }

        // A PDF navigation: shown by PDFKit, never parsed as HTML (Safari's behaviour).
        if isDocument, PDFResponse.isPDF(response, data: data) {
            throw HTMLFetchError.pdfDocument(data: data, finalURL: response.url ?? url)
        }

        // An HTML document: HTML §13.2.3.2 encoding sniffing.
        if isDocument {
            let transport = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type").flatMap(Self.charsetParameter)
            let decoded = Self.decodeDocument(data, transportCharset: transport)
            let finalURL = response.url ?? url
            Self.recordDocumentEncoding(decoded.encoding, for: finalURL)
            if finalURL != url { Self.recordDocumentEncoding(decoded.encoding, for: url) }
            // The document's `Referrer-Policy` header (read with its <meta name=referrer> at parse).
            let referrerPolicy = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Referrer-Policy")
            BrowserRequestContext.recordReferrerPolicyHeader(referrerPolicy, for: finalURL)
            if finalURL != url { BrowserRequestContext.recordReferrerPolicyHeader(referrerPolicy, for: url) }
            return (text: decoded.text, finalURL: finalURL)
        }

        // Determine encoding
        let encoding: String.Encoding
        if let httpResponse = response as? HTTPURLResponse,
           let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type"),
           contentType.lowercased().contains("charset=") {
            let charset = contentType.lowercased()
                .components(separatedBy: "charset=").last?
                .components(separatedBy: ";").first?
                .trimmingCharacters(in: .whitespaces) ?? "utf-8"
            encoding = Self.stringEncoding(from: charset)
        } else {
            encoding = .utf8
        }

        guard let html = String(data: data, encoding: encoding) ?? String(data: data, encoding: .utf8) else {
            throw HTMLFetchError.decodingError
        }

        // Use the response URL (after redirects) if available, otherwise the original URL.
        let finalURL = response.url ?? url
        return (text: html, finalURL: finalURL)
    }

    private static func stringEncoding(from charset: String) -> String.Encoding {
        switch charset {
        case "utf-8": return .utf8
        case "iso-8859-1", "latin1": return .isoLatin1
        case "ascii": return .ascii
        case "utf-16": return .utf16
        case "windows-1252": return .windowsCP1252
        default: return .utf8
        }
    }
}

// MARK: - HTML §13.2.3 document character encoding

nonisolated extension HTMLFetcher {
    /// The encoding each fetched document was decoded with (the Encoding standard's
    /// canonical name, e.g. "UTF-8", "windows-1252"), for `document.characterSet`.
    private static let encodingLock = NSLock()
    nonisolated(unsafe) private static var documentEncodings: [String: String] = [:]

    static func recordDocumentEncoding(_ name: String, for url: URL) {
        encodingLock.lock(); documentEncodings[url.absoluteString] = name; encodingLock.unlock()
    }

    /// `document.characterSet` for a document fetched from `url` ("UTF-8" when unknown).
    public static func documentEncoding(for url: URL) -> String {
        encodingLock.lock(); defer { encodingLock.unlock() }
        return documentEncodings[url.absoluteString] ?? "UTF-8"
    }

    /// The `charset` parameter of a `Content-Type` value.
    static func charsetParameter(_ contentType: String) -> String? {
        for part in contentType.split(separator: ";").dropFirst() {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2, kv[0].lowercased() == "charset" else { continue }
            return kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
        return nil
    }

    /// HTML §13.2.3.2 "determining the character encoding": BOM → transport-layer charset →
    /// the §13.2.3.2 prescan of the first 1024 bytes (extended through the rest of `<head>`,
    /// WebKit's `HTMLMetaCharsetParser`, which stands in for the parser's "change the
    /// encoding" on a later `<meta charset>`) → the default, windows-1252 (WebKit's for a
    /// Latin-script locale, §13.2.3.3). Decoding never fails (U+FFFD for bad bytes).
    public static func decodeDocument(_ data: Data, transportCharset: String?) -> (text: String, encoding: String) {
        let bytes = [UInt8](data)
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            return (String(decoding: bytes[3...], as: UTF8.self), "UTF-8")
        }
        if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            return (decode(Array(bytes[2...]), as: "UTF-16BE"), "UTF-16BE")
        }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
            return (decode(Array(bytes[2...]), as: "UTF-16LE"), "UTF-16LE")
        }
        if let t = transportCharset, let name = canonicalEncoding(t) {
            return (decode(bytes, as: name), name)
        }
        if var name = prescan(bytes) {
            // §13.2.3.2 step 1.4: a prescan result of UTF-16BE/LE is UTF-8; x-user-defined is windows-1252.
            if name == "UTF-16BE" || name == "UTF-16LE" { name = "UTF-8" }
            if name == "x-user-defined" { name = "windows-1252" }
            return (decode(bytes, as: name), name)
        }
        return (decode(bytes, as: "windows-1252"), "windows-1252")
    }

    /// Encoding standard §4.2 "get an encoding" for the labels that matter here; any other
    /// label goes through CoreFoundation's IANA table. nil = unknown label (ignored).
    static func canonicalEncoding(_ label: String) -> String? {
        let l = label.trimmingCharacters(in: CharacterSet(charactersIn: "\t\n\u{0C}\r ")).lowercased()
        switch l {
        case "unicode-1-1-utf-8", "unicode11utf8", "unicode20utf8", "utf-8", "utf8", "x-unicode20utf8":
            return "UTF-8"
        case "ansi_x3.4-1968", "ascii", "cp1252", "cp819", "csisolatin1", "ibm819", "iso-8859-1", "iso-ir-100",
             "iso8859-1", "iso88591", "iso_8859-1", "iso_8859-1:1987", "l1", "latin1", "us-ascii", "windows-1252", "x-cp1252":
            return "windows-1252"
        case "csunicode", "iso-10646-ucs-2", "ucs-2", "unicode", "unicodefeff", "utf-16", "utf-16le":
            return "UTF-16LE"
        case "unicodefffe", "utf-16be":
            return "UTF-16BE"
        case "x-user-defined":
            return "x-user-defined"
        case "":
            return nil
        default:
            let cf = CFStringConvertIANACharSetNameToEncoding(l as CFString)
            guard cf != kCFStringEncodingInvalidId else { return nil }
            return (CFStringConvertEncodingToIANACharSetName(cf) as String?) ?? l
        }
    }

    /// windows-1252 0x80-0x9F per the Encoding standard (undefined bytes map to the C1 control).
    private static let cp1252High: [UInt16] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    ]

    static func decode(_ bytes: [UInt8], as name: String) -> String {
        switch name {
        case "UTF-8":
            return String(decoding: bytes, as: UTF8.self)
        case "windows-1252", "x-user-defined":
            var units = [UInt16](); units.reserveCapacity(bytes.count)
            for b in bytes { units.append(b >= 0x80 && b <= 0x9F ? cp1252High[Int(b - 0x80)] : UInt16(b)) }
            return String(decoding: units, as: UTF16.self)
        case "UTF-16LE", "UTF-16BE":
            var units = [UInt16](); units.reserveCapacity(bytes.count / 2)
            var i = 0
            while i + 1 < bytes.count {
                units.append(name == "UTF-16LE" ? UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8
                                                : UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1]))
                i += 2
            }
            if i < bytes.count { units.append(0xFFFD) }
            return String(decoding: units, as: UTF16.self)
        default:
            let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cf != kCFStringEncodingInvalidId,
               let s = String(data: Data(bytes), encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))) {
                return s
            }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    /// HTML §13.2.3.2 "prescan a byte stream to determine its encoding" over the first 1024
    /// bytes; past them the scan continues only while it sees head content (WebKit).
    static func prescan(_ b: [UInt8]) -> String? {
        let n = b.count
        var i = 0
        func isWS(_ c: UInt8) -> Bool { c == 0x09 || c == 0x0A || c == 0x0C || c == 0x0D || c == 0x20 }
        func lower(_ c: UInt8) -> UInt8 { (c >= 0x41 && c <= 0x5A) ? c + 0x20 : c }
        func matches(_ at: Int, _ lit: String) -> Bool {
            let u = Array(lit.utf8)
            guard at + u.count <= n else { return false }
            for k in 0..<u.count where lower(b[at + k]) != u[k] { return false }
            return true
        }
        // §13.2.3.2 "get an attribute": returns (name, value) and advances `i`, or nil at '>'.
        func getAttribute() -> (String, String)? {
            while i < n, isWS(b[i]) || b[i] == 0x2F { i += 1 }
            guard i < n, b[i] != 0x3E else { return nil }
            var name = [UInt8](), value = [UInt8]()
            // name
            while i < n {
                let c = b[i]
                if c == 0x3D, !name.isEmpty { i += 1; break }
                if isWS(c) {
                    while i < n, isWS(b[i]) { i += 1 }
                    if i < n, b[i] == 0x3D { i += 1; break }
                    return (String(decoding: name, as: UTF8.self), "")
                }
                if c == 0x2F || c == 0x3E { return (String(decoding: name, as: UTF8.self), "") }
                name.append(lower(c)); i += 1
            }
            while i < n, isWS(b[i]) { i += 1 }
            guard i < n else { return (String(decoding: name, as: UTF8.self), "") }
            if b[i] == 0x22 || b[i] == 0x27 {
                let q = b[i]; i += 1
                while i < n, b[i] != q { value.append(lower(b[i])); i += 1 }
                i += 1
                return (String(decoding: name, as: UTF8.self), String(decoding: value, as: UTF8.self))
            }
            if b[i] == 0x3E { return (String(decoding: name, as: UTF8.self), "") }
            while i < n, !isWS(b[i]), b[i] != 0x3E { value.append(lower(b[i])); i += 1 }
            return (String(decoding: name, as: UTF8.self), String(decoding: value, as: UTF8.self))
        }
        // §13.2.3.2 "extracting a character encoding from a meta element" (the content attribute).
        func fromContent(_ s: String) -> String? {
            var rest = Substring(s)
            while let r = rest.range(of: "charset") {
                var j = r.upperBound
                while j < rest.endIndex, " \t\n\r\u{0C}".contains(rest[j]) { j = rest.index(after: j) }
                guard j < rest.endIndex, rest[j] == "=" else { rest = rest[r.upperBound...]; continue }
                j = rest.index(after: j)
                while j < rest.endIndex, " \t\n\r\u{0C}".contains(rest[j]) { j = rest.index(after: j) }
                guard j < rest.endIndex else { return nil }
                if rest[j] == "\"" || rest[j] == "'" {
                    let q = rest[j]; let start = rest.index(after: j)
                    guard let end = rest[start...].firstIndex(of: q) else { return nil }
                    return String(rest[start..<end])
                }
                let end = rest[j...].firstIndex(where: { " \t\n\r\u{0C};".contains($0) }) ?? rest.endIndex
                return String(rest[j..<end])
            }
            return nil
        }
        let headTags: Set<String> = ["html", "head", "meta", "link", "script", "style", "title", "base", "noscript", "template"]
        func isAlpha(_ c: UInt8) -> Bool { let l = c | 0x20; return l >= 0x61 && l <= 0x7A }
        while i < n {
            if matches(i, "<!--") {
                var j = i + 2   // "<!-->" ends the comment too (the '>' after "<!--")
                while j + 2 < n, !(b[j] == 0x2D && b[j + 1] == 0x2D && b[j + 2] == 0x3E) { j += 1 }
                i = j + 3
                continue
            }
            if matches(i, "<meta"), i + 5 < n, isWS(b[i + 5]) || b[i + 5] == 0x2F {
                i += 6
                var seen = Set<String>(), gotPragma = false, needPragma: Bool? = nil, charset: String? = nil
                while let (name, value) = getAttribute() {
                    guard seen.insert(name).inserted else { continue }
                    switch name {
                    case "http-equiv": if value == "content-type" { gotPragma = true }
                    case "content":
                        if charset == nil, let c = fromContent(value) { charset = c; needPragma = true }
                    case "charset":
                        charset = value; needPragma = false
                    default: break
                    }
                }
                if let needPragma, let charset, !(needPragma && !gotPragma), let enc = canonicalEncoding(charset) {
                    return enc
                }
                i += 1
                continue
            }
            let startTag = b[i] == 0x3C && i + 1 < n && isAlpha(b[i + 1])
            let endTag = b[i] == 0x3C && i + 2 < n && b[i + 1] == 0x2F && isAlpha(b[i + 2])
            if startTag || endTag {
                // Any other tag: skip its name and attributes.
                i += endTag ? 2 : 1
                var tag = [UInt8]()
                while i < n, !isWS(b[i]), b[i] != 0x3E { tag.append(lower(b[i])); i += 1 }
                // Past the spec's 1024 bytes, only head content keeps the scan going.
                if i > 1024, startTag, !headTags.contains(String(decoding: tag, as: UTF8.self)) { return nil }
                while getAttribute() != nil {}
                i += 1
                continue
            }
            if matches(i, "<!") || matches(i, "</") || matches(i, "<?") {
                while i < n, b[i] != 0x3E { i += 1 }
                i += 1
                continue
            }
            i += 1
        }
        return nil
    }
}

// MARK: - PDF documents (2026-10-22)

/// Is a document response a PDF? WebKit iOS hands `application/pdf` (and `text/pdf`, `application/x-pdf`)
/// navigations to its PDF plug-in (PDFKit); a body that starts with `%PDF-` under a type that is not
/// HTML/XML/text (`application/octet-stream`, none) is sniffed as one too (MIME Sniffing §7.1).
/// `HYDRADOM_PDF_VIEWER=0` = old behaviour (the bytes are decoded as HTML text).
nonisolated enum PDFResponse {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_PDF_VIEWER"] != "0"
    static let pdfTypes: Set<String> = ["application/pdf", "application/x-pdf", "text/pdf", "application/acrobat"]

    static func declaredType(_ response: URLResponse) -> String? {
        if let ct = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") {
            return ct.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        }
        return response.mimeType?.lowercased()
    }

    static func declaredPDF(_ response: URLResponse) -> Bool {
        enabled && declaredType(response).map(pdfTypes.contains) == true
    }

    static func isPDF(_ response: URLResponse, data: Data) -> Bool {
        guard enabled else { return false }
        if declaredPDF(response) { return true }
        guard data.starts(with: Array("%PDF-".utf8)) else { return false }
        let type = declaredType(response) ?? ""
        return !(type.hasPrefix("text/") || type.contains("html") || type.contains("xml"))
    }

    /// The streaming callbacks' "this response is a PDF" bit (set on the response, read per chunk).
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        func set() { lock.lock(); on = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return on }
    }
}
