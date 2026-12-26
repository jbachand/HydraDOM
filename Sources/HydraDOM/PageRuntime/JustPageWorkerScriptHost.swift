import Foundation
import Just

/// Same-origin classic worker scripts for one active page.
nonisolated final class JustPageWorkerScriptHost: JustWorkerHost, @unchecked Sendable {
    private let documentURL: URL
    private let userAgent: String
    private let cookies: (any JustCookieJar)?
    private let blobURLs: JustPageBlobURLs
    private let wake: @Sendable () -> Void
    private let fetch: JustURLSessionFetchHost
    /// The transport of `fetch()` / XHR inside this page's workers (JustWorkerRequestParity.swift).
    let workerFetch: JustURLSessionFetchHost
    private let lock = NSLock()
    private var retired = false
    private var requests: [Int: WorkerResponse] = [:]
    private var terminatedWorkers: Set<Int> = []

    init(documentURL: URL, userAgent: String, cookies: (any JustCookieJar)?,
         blobURLs: JustPageBlobURLs, wake: @escaping @Sendable () -> Void) {
        self.documentURL = documentURL
        self.userAgent = userAgent
        self.cookies = cookies
        self.blobURLs = blobURLs
        self.wake = wake
        fetch = JustURLSessionFetchHost(configuration: justPageURLSessionConfiguration())
        workerFetch = JustURLSessionFetchHost(configuration: justPageURLSessionConfiguration())
    }

    func loadWorkerScript(url rawURL: String, kind: JustWorkerScriptKind, worker: JustWorkerInfo) -> JustWorkerScript? {
        guard worker.type == .classic, let url = URL(string: rawURL), isActive(worker.id) else { return nil }
        if url.scheme == "blob" {
            guard let entry = blobURLs.resolve(url), isActive(worker.id) else { return nil }
            return JustWorkerScript(source: String(decoding: entry.bytes, as: UTF8.self), url: rawURL)
        }

        let destination = kind == .worker ? "worker" : "script"
        let referrer = kind == .worker ? documentURL : URL(string: worker.url) ?? documentURL
        var next = url
        var visited: [URL] = []
        for _ in 0...20 {
            next = HSTSStore.upgrade(next)
            guard let scheme = next.scheme, scheme == "https" || scheme == "http",
                  next.user == nil, next.password == nil, JeffJSRequestHeaders.sameOrigin(documentURL, next) else { return nil }
            var headers = JeffJSRequestHeaders.headers(documentURL: referrer, target: next, mode: "same-origin",
                                                       destination: destination, previousURLs: visited)
            headers["User-Agent"] = userAgent
            headers["Accept"] = JustWorkerRequestParity.scriptAccept   // WebKit's / the browser app's `*/*`
            // Classic scripts use same-origin credentials, regardless of WorkerOptions.credentials.
            if let cookie = cookies?.cookieHeader(for: next, sameSite: true), !cookie.isEmpty { headers["Cookie"] = cookie }
            let request = JustFetchHTTPRequest(id: worker.id, url: next.absoluteString, method: "GET",
                headers: headers.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }, body: nil, mode: "same-origin",
                credentials: "same-origin", cache: "default", keepalive: false, isPreflight: false,
                destination: destination, engineHandlesCookies: true)
            guard let response = response(for: request), isActive(worker.id) else { return nil }
            let setCookie = response.headers.filter { $0.name.caseInsensitiveCompare("Set-Cookie") == .orderedSame }.map(\.value)
            if !setCookie.isEmpty { cookies?.store(setCookieLines: setCookie, for: next) }
            if [301, 302, 303, 307, 308].contains(response.status),
               let location = response.headers.first(where: { $0.name.caseInsensitiveCompare("Location") == .orderedSame }),
               let redirect = URL(string: location.value, relativeTo: next)?.absoluteURL {
                visited.append(next)
                next = redirect
                continue
            }
            guard (200...299).contains(response.status),
                  let type = response.headers.first(where: { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }),
                  Self.isJavaScript(type.value) else { return nil }
            return JustWorkerScript(source: String(decoding: response.body, as: UTF8.self), url: response.url)
        }
        return nil
    }

    func workerStarted(_ worker: JustWorkerInfo, runtime: JustRuntime, context: JustContext) {
        guard isActive(worker.id) else { return }
        JustWorkerRequestParity.configure(context, worker: worker, transport: workerFetch, userAgent: userAgent,
                                          cookies: cookies, documentURL: documentURL)
    }

    func workerQueuedCreatorTask(_ worker: JustWorkerInfo) {
        if lock.withLock({ !retired }) { wake() }
    }

    func workerTerminated(_ worker: JustWorkerInfo) {
        lock.withLock {
            terminatedWorkers.insert(worker.id)
            if let request = requests.removeValue(forKey: worker.id) {
                fetch.cancelFetch(id: worker.id)
                request.finish(nil)
            }
        }
    }

    func workerEnding(_ worker: JustWorkerInfo, runtime: JustRuntime) {
        lock.withLock { _ = terminatedWorkers.remove(worker.id) }
    }

    func close() {
        let pending = lock.withLock {
            retired = true
            let pending = requests.values
            requests.removeAll()
            terminatedWorkers.removeAll()
            return pending
        }
        for request in pending { request.finish(nil) }
        fetch.invalidate()
        workerFetch.invalidate()
    }

    private func isActive(_ id: Int) -> Bool {
        lock.withLock { !retired && !terminatedWorkers.contains(id) }
    }

    private func response(for request: JustFetchHTTPRequest) -> JustFetchHTTPResponse? {
        let result = WorkerResponse()
        let started = lock.withLock {
            guard !retired, !terminatedWorkers.contains(request.id) else { return false }
            requests[request.id] = result
            fetch.startFetch(request) { response in result.finish(try? response.get()) }
            return true
        }
        guard started else { return nil }
        let response = result.wait()
        lock.withLock {
            requests.removeValue(forKey: request.id)
            if response == nil { fetch.cancelFetch(id: request.id) }
        }
        return response
    }

    private static func isJavaScript(_ header: String) -> Bool {
        let mime = header.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased()
        switch mime {
        case "application/ecmascript", "application/javascript", "application/x-ecmascript", "application/x-javascript",
             "text/ecmascript", "text/javascript", "text/javascript1.0", "text/javascript1.1", "text/javascript1.2",
             "text/javascript1.3", "text/javascript1.4", "text/javascript1.5", "text/jscript", "text/livescript",
             "text/x-ecmascript", "text/x-javascript":
            return true
        default: return false
        }
    }

    private final class WorkerResponse: @unchecked Sendable {
        private let ready = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var finished = false
        private var value: JustFetchHTTPResponse?

        func finish(_ value: JustFetchHTTPResponse?) {
            lock.withLock {
                guard !finished else { return }
                finished = true
                self.value = value
                ready.signal()
            }
        }

        func wait() -> JustFetchHTTPResponse? {
            guard ready.wait(timeout: .now() + 30) == .success else { return nil }
            return lock.withLock { value }
        }
    }
}

nonisolated func justPageURLSessionConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.default
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    return configuration
}
