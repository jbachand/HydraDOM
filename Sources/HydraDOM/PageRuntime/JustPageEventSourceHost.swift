import Foundation
import Just

// MARK: - EventSource transport for a page
//
// Just implements EventSource (HTML §9.2) and asks the realm's `JustEventSourceHost` to fetch the stream; the page
// runtime set a WebSocket host but no EventSource host, so `new EventSource(url)` found none and failed at once
// (readyState CLOSED + `error`, no request sent). This host streams a URLSession data task into the engine's client,
// as Safari does: `Accept: text/event-stream`, `Cache-Control: no-cache`, `Last-Event-ID` on reconnects, the page's
// User-Agent, `Origin`, the page cookie jar (credentials mode "same-origin" unless `withCredentials`), Set-Cookie
// stored back, and a wake of the page loop after each report (so events are delivered without waiting for another
// task). With a network policy, a URL the policy refuses fails the connection without a request.
// `HYDRADOM_EVENTSOURCE_LEGACY=1` = no host (the old immediate error). `HYDRADOM_EVENTSOURCE_DEBUG=1` logs `[EventSource]` lines.
nonisolated final class JustPageEventSourceHost: NSObject, JustEventSourceHost, URLSessionDataDelegate, @unchecked Sendable {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_EVENTSOURCE_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_EVENTSOURCE_DEBUG"] == "1"

    private let userAgent: String?
    private let cookieJar: (any JustCookieJar)?
    private let policy: (@Sendable (URL) -> Bool)?
    private let wake: @Sendable () -> Void
    private let lock = NSLock()
    private var clients: [Int: (client: JustEventSourceClient, url: URL)] = [:]
    private var session: URLSession?
    private var invalidated = false

    init(userAgent: String?, cookieJar: (any JustCookieJar)?, policy: (@Sendable (URL) -> Bool)?,
         wake: @escaping @Sendable () -> Void) {
        self.userAgent = userAgent
        self.cookieJar = cookieJar
        self.policy = policy
        self.wake = wake
        super.init()
    }

    private func makeSession() -> URLSession {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 24 * 3600          // a stream may stay quiet for long
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        return URLSession(configuration: cfg, delegate: self, delegateQueue: q)
    }

    func open(_ request: JustEventSourceRequest, client: JustEventSourceClient) -> JustEventSourceConnection {
        guard let url = URL(string: request.url), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            if Self.debug { print("[EventSource] refused (not http): \(request.url)") }
            client.didFail(aborted: true); wake()
            return JustPageEventSourceConnection(task: nil, host: self)
        }
        if let policy, !policy(url) {
            if Self.debug { print("[EventSource] refused by the network policy: \(url.absoluteString)") }
            client.didFail(aborted: true); wake()
            return JustPageEventSourceConnection(task: nil, host: self)
        }
        var r = URLRequest(url: url)
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let ua = userAgent { r.setValue(ua, forHTTPHeaderField: "User-Agent") }
        r.httpShouldHandleCookies = false
        r.cachePolicy = .reloadIgnoringLocalCacheData
        let origin = request.origin.flatMap { URL(string: $0) }
        let sameOrigin = origin.map { $0.scheme == url.scheme && $0.host == url.host && $0.port == url.port } ?? true
        if let o = request.origin, !sameOrigin { r.setValue(o, forHTTPHeaderField: "Origin") }
        let sendCookies = sameOrigin || request.withCredentials
        if sendCookies, let jar = cookieJar {
            let sameSite = origin.map { Self.registrable($0.host) == Self.registrable(url.host) } ?? true
            if let c = jar.cookieHeader(for: url, sameSite: sameSite) { r.setValue(c, forHTTPHeaderField: "Cookie") }
        }
        lock.lock()
        guard !invalidated else {
            lock.unlock()
            client.didFail(aborted: true); wake()
            return JustPageEventSourceConnection(task: nil, host: self)
        }
        let s = session ?? makeSession()
        session = s
        let task = s.dataTask(with: r)
        clients[task.taskIdentifier] = (client, url)
        lock.unlock()
        if Self.debug { print("[EventSource] GET \(url.absoluteString) lastEventId=\(request.lastEventId ?? "-")") }
        task.resume()
        return JustPageEventSourceConnection(task: task, host: self)
    }

    /// Last two labels of a host (a cheap site key; the jar applies its own SameSite rules).
    private static func registrable(_ host: String?) -> String {
        let parts = (host ?? "").lowercased().split(separator: ".")
        return parts.suffix(2).joined(separator: ".")
    }

    fileprivate func entry(_ t: URLSessionTask, remove: Bool = false) -> (client: JustEventSourceClient, url: URL)? {
        lock.lock(); defer { lock.unlock() }
        return remove ? clients.removeValue(forKey: t.taskIdentifier) : clients[t.taskIdentifier]
    }

    func invalidate() {
        lock.lock()
        invalidated = true
        let s = session
        session = nil
        clients.removeAll()
        lock.unlock()
        s?.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        if let e = entry(dataTask) {
            if let http, let jar = cookieJar { jar.store(response: http, for: e.url) }
            if Self.debug { print("[EventSource] response \(http?.statusCode ?? 0) \(http?.value(forHTTPHeaderField: "Content-Type") ?? "-")") }
            e.client.didReceiveResponse(status: http?.statusCode ?? 0,
                                        contentType: http?.value(forHTTPHeaderField: "Content-Type"),
                                        url: response.url?.absoluteString)
            wake()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let e = entry(dataTask) else { return }
        e.client.didReceive(data: data)
        wake()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let e = entry(task, remove: true) else { return }
        if let u = error as? URLError, u.code == .cancelled { return }
        if Self.debug { print("[EventSource] ended \(error.map { "\($0)" } ?? "normally")") }
        if error == nil { e.client.didFinish() } else { e.client.didFail(aborted: false) }
        wake()
    }
}

nonisolated final class JustPageEventSourceConnection: JustEventSourceConnection, @unchecked Sendable {
    private let task: URLSessionDataTask?
    private weak var host: JustPageEventSourceHost?
    init(task: URLSessionDataTask?, host: JustPageEventSourceHost) { self.task = task; self.host = host }
    func cancel() {
        guard let task else { return }
        _ = host?.entry(task, remove: true)
        task.cancel()
    }
}
