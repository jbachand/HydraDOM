import Foundation

/// Script text and the HTTP URL trail observed by the same request that returned it.
nonisolated struct ScriptFetchResponse: Sendable {
    let text: String
    let urls: [URL]?

    func hasSameOrigin(as document: URL) -> Bool {
        guard let urls, !urls.isEmpty else { return false }
        return urls.allSatisfy { JeffJSRequestHeaders.sameOrigin(document, $0) }
    }
}

nonisolated final class ScriptFetchOriginTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL]?

    func record(_ metrics: URLSessionTaskMetrics) {
        let transactions = metrics.transactionMetrics
        guard transactions.count > metrics.redirectCount else { return }
        var observed: [URL] = []
        for transaction in transactions {
            guard let request = transaction.request.url, let response = transaction.response as? HTTPURLResponse,
                  let responseURL = response.url else { return }
            observed.append(request)
            observed.append(responseURL)
        }
        lock.lock()
        urls = observed
        lock.unlock()
    }

    func urlsForResponse(request: URL, final: URL?) -> [URL]? {
        lock.lock()
        defer { lock.unlock() }
        guard let final, let urls, urls.last == final else { return nil }
        return [request] + urls
    }
}

// MARK: - Script requests the preload scanner started (TTFB / first-paint work, 2026-10-16)
//
// `DocumentPreloader` requests a document's scripts while the HTML is still downloading. The script loader
// (`ScriptEngine.fetchScriptSource` → `HTMLFetcher.fetchScript`) asks for the same URL later: it joins the request in
// flight, or takes the finished text **once** (it is dropped when taken, so a 4 MB bundle is not held twice). Only
// prefetched URLs are ever kept; an ordinary script request is not coalesced (URLSession/URLCache decide, as before).
// Texts not taken within `window` seconds, or past `maxBytes` in total, are dropped.
nonisolated final class ScriptFetchCoalescer: @unchecked Sendable {
    static let shared = ScriptFetchCoalescer()

    private let lock = NSLock()
    private var inFlight: [String: Task<ScriptFetchResponse, Error>] = [:]
    private var ready: [String: (response: ScriptFetchResponse, at: CFAbsoluteTime)] = [:]
    private var readyBytes = 0
    /// Keys a loader joined while in flight: their text is not kept afterwards.
    private var claimed = Set<String>()
    private let window: CFAbsoluteTime = 30
    #if os(watchOS)
    private let maxBytes = 4 * 1024 * 1024
    #else
    private let maxBytes = 24 * 1024 * 1024
    #endif

    static func key(url: URL, userAgent: String, module: Bool) -> String { "\(module ? "m" : "c")|\(userAgent)|\(url.absoluteString)" }

    /// Starts `fetch` for `key` unless it is already in flight or waiting to be taken.
    func prefetch(key: String, fetch: @escaping @Sendable () async throws -> ScriptFetchResponse) async {
        lock.lock()
        if inFlight[key] != nil || ready[key] != nil { lock.unlock(); return }
        let task = Task<ScriptFetchResponse, Error> { try await fetch() }
        inFlight[key] = task
        lock.unlock()
        let response = try? await task.value
        lock.lock()
        if inFlight[key] == task {
            inFlight[key] = nil
            if claimed.remove(key) == nil, let response {
                let now = CFAbsoluteTimeGetCurrent()
                for (k, v) in ready where now - v.at > window { ready[k] = nil; readyBytes -= v.response.text.utf8.count }
                let n = response.text.utf8.count
                if readyBytes + n <= maxBytes { ready[key] = (response, now); readyBytes += n }
            }
        }
        lock.unlock()
    }

    /// The prefetched text for `key` (joining the request in flight), or nil when there is none.
    func take(key: String) async throws -> ScriptFetchResponse? {
        lock.lock()
        if let hit = ready.removeValue(forKey: key) {
            readyBytes -= hit.response.text.utf8.count
            lock.unlock()
            if CFAbsoluteTimeGetCurrent() - hit.at <= window {
                if PerfTrace.enabled { PerfTrace.count("js.http.prefetchHit", ms: 0) }
                return hit.response
            }
            return nil
        }
        guard let running = inFlight[key] else { lock.unlock(); return nil }
        claimed.insert(key)
        lock.unlock()
        if PerfTrace.enabled { PerfTrace.count("js.http.prefetchJoined", ms: 0) }
        return try await running.value
    }
}
