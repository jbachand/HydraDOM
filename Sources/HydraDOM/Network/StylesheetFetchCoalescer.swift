import Foundation

// MARK: - One request per stylesheet, many waiters (perf fix: stylesheet cache)
//
// Several callers ask for the same sheet at the same time: the render-blocking loader, the load event's stylesheet wait
// (`ScriptEngine`), an `@import` shared by two sheets, a nested browsing context. `URLSession` does not merge
// concurrent requests, so each went to the network. `HTMLFetcher.fetchStylesheet` now joins a request already in flight
// for the same (session, URL, User-Agent) instead. A completed text is reused for `recentWindow` seconds (the load
// event's stylesheet wait re-requested every `<link>` of the page a few seconds after the loader had: WebKit's
// per-document memory cache); after that a fetch goes through the session and its `URLCache`, i.e. HTTP caching decides
// (and identical bytes are not re-parsed — `CSSParsedSheetCache`). `HYDRADOM_CSS_FETCH_COALESCE=0` turns it off (A/B).
nonisolated final class StylesheetFetchCoalescer: @unchecked Sendable {
    static let shared = StylesheetFetchCoalescer()

    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_CSS_FETCH_COALESCE"] != "0"

    private let lock = NSLock()
    private var inFlight: [String: Task<String, Error>] = [:]
    private var recent: [String: (text: String, at: CFAbsoluteTime)] = [:]
    private let recentWindow: CFAbsoluteTime = 30
    private let maxRecent = 64

    /// A navigation: completed sheet texts of the page that is gone (up to 64, 30 s) are not reused by the next.
    func clearRecent() { lock.lock(); recent.removeAll(); lock.unlock() }

    func text(key: String, fetch: @escaping @Sendable () async throws -> String) async throws -> String {
        guard Self.enabled else { return try await fetch() }
        lock.lock()
        let now = CFAbsoluteTimeGetCurrent()
        if let hit = recent[key] {
            if now - hit.at <= recentWindow {
                lock.unlock()
                if PerfTrace.enabled { PerfTrace.count("css.http.recentHit", ms: 0) }
                return hit.text
            }
            recent[key] = nil
        }
        if let running = inFlight[key] {
            lock.unlock()
            if PerfTrace.enabled { PerfTrace.count("css.http.joinedInFlight", ms: 0) }
            return try await running.value
        }
        // Unstructured on purpose: one waiter's cancellation (a navigation
        // cancels the loader's task) must not fail the others.
        let task = Task<String, Error> { try await fetch() }
        inFlight[key] = task
        lock.unlock()
        defer {
            lock.lock()
            if inFlight[key] == task { inFlight[key] = nil }
            lock.unlock()
        }
        let text = try await task.value
        lock.lock()
        if recent.count >= maxRecent {
            let cutoff = CFAbsoluteTimeGetCurrent() - recentWindow
            recent = recent.filter { $0.value.at >= cutoff }
            if recent.count >= maxRecent { recent.removeAll() }
        }
        recent[key] = (text, CFAbsoluteTimeGetCurrent())
        lock.unlock()
        return text
    }
}
