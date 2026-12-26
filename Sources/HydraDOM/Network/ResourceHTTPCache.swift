import Foundation

// MARK: - The renderer's HTTP cache (perf fix: persistent bytecode and resource caches)
//
// One `URLCache` in its own directory (`Caches/HydraResourceCache`), byte-budgeted
// per platform (memory 32 MB / disk 200 MB on iOS, 4 MB / 20 MB on watchOS;
// `HYDRADOM_HTTP_CACHE_MEMORY_MB` / `HYDRADOM_HTTP_CACHE_DISK_MB` override), used by every
// renderer request: documents, scripts, module dependencies, stylesheets
// (through `StylesheetFetchCoalescer`), fonts, images, and the JS `fetch()`
// bridges of both engines. URLCache itself evicts LRU inside its budget.
//
// HTTP semantics, the way Safari does it:
//   * normal navigation: `useProtocolCachePolicy` for the document and every
//     subresource — fresh (`max-age`/`Expires`/heuristic) → served from disk
//     without a request, stale → conditional request (`If-None-Match` /
//     `If-Modified-Since`), a 304 reuses the stored body; `Vary` is matched and
//     `no-store` is never stored (URLSession's own rules);
//   * reload / pull-to-refresh (`navigationIsReload`): the document and every
//     subresource are revalidated (`reloadRevalidatingCacheData`), except a
//     stored response marked `Cache-Control: immutable` that is still fresh
//     (WebKit does not revalidate those on reload either).
// It used to be two `URLCache`s created without a directory (sharing the
// default database) and `returnCacheDataElseLoad` for every subresource: a
// cached script or image was replayed forever, never revalidated, and the
// image loader wrote every response into the cache by hand (`no-store` too).
//
// `HYDRADOM_NET_DEBUG=1` prints one `[Net]` line per request: kind, outcome
// (`hit` = from disk/memory with no request, `revalidated` = 304, `miss` =
// body from the network), bytes, ms, URL. `HYDRADOM_NET_LEGACY=1` restores the old
// policies (A/B). PerfTrace's `net` provider reports the totals.
nonisolated enum ResourceHTTPCache {

    enum Kind: String, Sendable {
        case document, script, moduleScript, stylesheet, font, image, fetch, other
    }

    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_NET_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_NET_DEBUG"] == "1"

    private static func megabytes(_ env: String, iOS: Int, watch: Int) -> Int {
        if let v = ProcessInfo.processInfo.environment[env], let mb = Int(v) { return mb * 1024 * 1024 }
        #if os(watchOS)
        return watch * 1024 * 1024
        #else
        return iOS * 1024 * 1024
        #endif
    }

    static let memoryBudgetBytes = megabytes("HYDRADOM_HTTP_CACHE_MEMORY_MB", iOS: 32, watch: 4)
    static let diskBudgetBytes = megabytes("HYDRADOM_HTTP_CACHE_DISK_MB", iOS: 200, watch: 20)

    static var directory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("HydraResourceCache", isDirectory: true)
    }

    /// The cache every renderer session uses.
    static let shared: URLCache = {
        if legacy {
            return URLCache(memoryCapacity: 50 * 1024 * 1024, diskCapacity: 200 * 1024 * 1024)
        }
        return URLCache(memoryCapacity: memoryBudgetBytes, diskCapacity: diskBudgetBytes, directory: directory)
    }()

    /// Session configuration for renderer and JS-fetch sessions.
    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.urlCache = shared
        config.requestCachePolicy = legacy ? .returnCacheDataElseLoad : .useProtocolCachePolicy
        return config
    }

    // MARK: Reload state

    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var _navigationIsReload = false

    /// True while the current page load is a reload (pull-to-refresh,
    /// `location.reload()`): its requests revalidate. Set by the model at the
    /// start of every navigation.
    static var navigationIsReload: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _navigationIsReload }
        set { stateLock.lock(); _navigationIsReload = newValue; stateLock.unlock() }
    }

    /// The cache policy for a renderer request of `kind`.
    static func policy(for request: URLRequest, kind: Kind) -> URLRequest.CachePolicy {
        if legacy {
            return kind == .document ? .reloadRevalidatingCacheData : .returnCacheDataElseLoad
        }
        guard navigationIsReload else { return .useProtocolCachePolicy }
        if kind != .document, let cached = shared.cachedResponse(for: request),
           isFreshAndImmutable(cached.response) {
            return .returnCacheDataElseLoad
        }
        return .reloadRevalidatingCacheData
    }

    /// `Cache-Control: immutable` and within its `max-age`.
    static func isFreshAndImmutable(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse,
              let cc = http.value(forHTTPHeaderField: "Cache-Control")?.lowercased(),
              cc.contains("immutable") else { return false }
        guard let maxAge = cc.split(separator: ",")
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { $0.hasPrefix("max-age=") })
            .flatMap({ Double($0.dropFirst("max-age=".count)) }) else { return false }
        var age = 0.0
        if let a = http.value(forHTTPHeaderField: "Age").flatMap(Double.init) { age += a }
        if let d = http.value(forHTTPHeaderField: "Date"), let date = httpDate(d) {
            age += max(0, Date().timeIntervalSince(date))
        }
        return age < maxAge
    }

    private static func httpDate(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f.date(from: s)
    }

    // MARK: Loading with accounting

    /// Loads `request` through `session` with the policy for `kind`, and
    /// accounts the outcome (hit / revalidated / miss, network vs cache bytes).
    /// - Parameter ignoreLocalCache: skip the stored response (`.reloadIgnoringLocalCacheData`);
    ///   the watch's retry of an image stored in a format it cannot decode. Default false.
    /// The task priority of a renderer request: the document and stylesheets (they gate the first paint)
    /// high, everything else URLSession's default unless the caller asks (the preload scanner's scripts: low,
    /// so they never slow a render-blocking sheet down on the same connection).
    static func taskPriority(for kind: Kind) -> Float? {
        guard !legacy else { return nil }
        switch kind {
        case .document, .stylesheet: return URLSessionTask.highPriority
        default: return nil
        }
    }

    /// Service workers (JS/ServiceWorkers.swift): asked first for every request that does not bypass them.
    nonisolated(unsafe) static var serviceWorkerRouter: (@Sendable (URLRequest, Kind) async -> ServiceWorkerRouting)?

    /// The router's answer for `request`, nil = the network.
    private static func routed(_ request: URLRequest, kind: Kind, bypass: Bool) async throws -> (Data, URLResponse)? {
        guard !bypass, let router = serviceWorkerRouter else { return nil }
        switch await router(request, kind) {
        case .notHandled: return nil
        case .networkError: throw URLError(.cannotLoadFromNetwork)
        case .response(let data, let response):
            record(kind: kind, url: request.url, outcome: .serviceWorker, bodyBytes: data.count, networkBytes: 0,
                   status: (response as? HTTPURLResponse)?.statusCode, ms: 0)
            return (data, response)
        }
    }

    static func load(_ request: URLRequest, kind: Kind, session: URLSession,
                     ignoreLocalCache: Bool = false, priority: Float? = nil,
                     bypassServiceWorker: Bool = false,
                     scriptOrigin: ScriptFetchOriginTrace? = nil) async throws -> (Data, URLResponse) {
        if let answer = try await routed(request, kind: kind, bypass: bypassServiceWorker) { return answer }
        var request = request
        // HSTS (RFC 6797 §8.3): http to a known HSTS host goes out as https (Network/HSTSStore.swift).
        if let u = request.url { request.url = HSTSStore.upgrade(u) }
        request.cachePolicy = ignoreLocalCache ? .reloadIgnoringLocalCacheData : policy(for: request, kind: kind)
        let observer = MetricsObserver()
        observer.priority = priority ?? taskPriority(for: kind)
        // User-Agent, Referer, Sec-Fetch-* (Network/BrowserRequestHeaders.swift); a
        // redirect recomputes them for the next URL (the observer).
        observer.hop = BrowserRequestContext.prepare(&request, kind: kind)
        // Cookies: the partition's jar only, redirects included (Network/HydraCookieJars.swift).
        observer.cookies = HydraCookieJars.prepare(&request, kind: kind)
        if kind == .document {   // Navigation Timing: the document's fetch phases (JS/NavigationTiming.swift)
            let requested = request.url
            observer.onMetrics = { NavigationTiming.noteDocumentMetrics($0, requestURL: requested) }
        } else if let scriptOrigin {
            observer.onMetrics = { scriptOrigin.record($0) }
        }
        let start = CFAbsoluteTimeGetCurrent()
        let (data, response) = try await session.data(for: request, delegate: observer)
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
        HSTSStore.noteResponse(response)
        record(kind: kind, url: request.url, outcome: observer.outcome, bodyBytes: data.count,
               networkBytes: observer.networkBodyBytes, status: (response as? HTTPURLResponse)?.statusCode, ms: ms)
        return (data, response)
    }

    /// `load` with the body handed to `onBytes` as it arrives (everything received so far, at most every
    /// `streamChunk` bytes, and once more with `final` true): the document's preload scanner
    /// (`DocumentPreloader`). `onResponse` runs once, with the final response's headers, before any bytes.
    static func loadStreaming(_ request: URLRequest, kind: Kind, session: URLSession,
                              onResponse: (URLResponse) -> Void,
                              onBytes: ([UInt8], Bool) -> Void) async throws -> (Data, URLResponse) {
        if let (data, response) = try await routed(request, kind: kind, bypass: false) {
            onResponse(response)
            onBytes([UInt8](data), true)
            return (data, response)
        }
        var request = request
        if let u = request.url { request.url = HSTSStore.upgrade(u) }
        request.cachePolicy = policy(for: request, kind: kind)
        let observer = MetricsObserver()
        observer.priority = taskPriority(for: kind)
        observer.hop = BrowserRequestContext.prepare(&request, kind: kind)
        observer.cookies = HydraCookieJars.prepare(&request, kind: kind)
        if kind == .document {
            let requested = request.url
            observer.onMetrics = { NavigationTiming.noteDocumentMetrics($0, requestURL: requested) }
        }
        let start = CFAbsoluteTimeGetCurrent()
        let (stream, response) = try await session.bytes(for: request, delegate: observer)
        onResponse(response)
        LoadTimingLog.mark("document headers", (response as? HTTPURLResponse).map { "status=\($0.statusCode)" } ?? "", once: true)
        var buffer: [UInt8] = []
        if response.expectedContentLength > 0 { buffer.reserveCapacity(Int(min(response.expectedContentLength, 16 << 20))) }
        var lastFed = 0
        for try await byte in stream {
            buffer.append(byte)
            if buffer.count - lastFed >= streamChunk {
                lastFed = buffer.count
                onBytes(buffer, false)
            }
        }
        onBytes(buffer, true)
        let data = Data(buffer)
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
        HSTSStore.noteResponse(response)
        record(kind: kind, url: request.url, outcome: observer.outcome, bodyBytes: data.count,
               networkBytes: observer.networkBodyBytes, status: (response as? HTTPURLResponse)?.statusCode, ms: ms)
        return (data, response)
    }

    /// How many new body bytes `loadStreaming` gathers before handing them on. Small: `AsyncBytes` gives no
    /// signal that the network paused, and a server that flushes its `<head>` early and then computes the body
    /// would otherwise leave the head's last bytes (its `<link>`s) unscanned until the body arrives. The scanner
    /// resumes where it stopped, so a feed costs only the new bytes.
    static let streamChunk = 256

    enum Outcome: String { case hit, revalidated, miss, unknown, serviceWorker }

    /// Per-request task delegate: URLSession reports the task's metrics
    /// before it completes, so the outcome is known when `data(for:)` returns.
    final class MetricsObserver: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _outcome: Outcome = .unknown
        private var _networkBodyBytes = 0
        var outcome: Outcome { lock.lock(); defer { lock.unlock() }; return _outcome }
        var networkBodyBytes: Int { lock.lock(); defer { lock.unlock() }; return _networkBodyBytes }
        /// Request-header state for redirects (nil = legacy: headers carried over as-is).
        var hop: BrowserRequestContext.Hop?
        /// Cookie-jar state (nil = `HYDRADOM_COOKIES_LEGACY`: URLSession's shared storage).
        var cookies: HydraCookieJars.Hop?
        /// The task's metrics, when someone wants them (a document request: Navigation Timing,
        /// JS/NavigationTiming.swift).
        var onMetrics: (@Sendable (URLSessionTaskMetrics) -> Void)?
        /// `URLSessionTask.priority` of the task (nil = the default).
        var priority: Float?
        private var redirectChain: [URL] = []

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            if let priority { task.priority = priority }
        }

        /// Fetch §4.4 "HTTP-redirect fetch": the next request's `Referer` follows the
        /// policy for the new URL, `Sec-Fetch-Site` is the worst over the chain, and an
        /// http target gets no `Sec-Fetch-*`.
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            var request = request
            // HSTS: learn from the redirect response, and never follow a redirect to
            // plain http on a known HSTS host (the browser's internal upgrade).
            HSTSStore.noteResponse(response)
            if let u = request.url { request.url = HSTSStore.upgrade(u) }
            cookies?.redirect(from: response, to: &request)
            guard let hop else { completionHandler(request); return }
            lock.lock()
            if let from = response.url ?? task.currentRequest?.url { redirectChain.append(from) }
            let chain = redirectChain
            lock.unlock()
            var next = request
            let previousReferer = task.currentRequest?.value(forHTTPHeaderField: "Referer")
            BrowserRequestContext.apply(hop, to: &next, previousURLs: chain, redirectedFrom: .some(previousReferer))
            completionHandler(next)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            cookies?.didFinish(metrics)
            onMetrics?(metrics)
            let tx = metrics.transactionMetrics
            let network = tx.filter { $0.resourceFetchType == .networkLoad }
            let outcome: Outcome
            if network.isEmpty {
                outcome = tx.contains(where: { $0.resourceFetchType == .localCache }) ? .hit : .unknown
            } else if network.contains(where: { ($0.response as? HTTPURLResponse)?.statusCode == 304 }) {
                outcome = .revalidated
            } else {
                outcome = .miss
            }
            let bytes = network.reduce(0) { $0 + Int($1.countOfResponseBodyBytesReceived) }
            lock.lock(); _outcome = outcome; _networkBodyBytes = bytes; lock.unlock()
            if ResourceHTTPCache.debug, let t = network.last {
                // Where a request's time goes (2026-10-21, a social site images "super slow"): protocol, connection
                // reuse, time to first byte, body, and the task's priority.
                func ms(_ a: Date?, _ b: Date?) -> Int { guard let a, let b else { return -1 }; return Int(b.timeIntervalSince(a) * 1000) }
                print("[Net] timing \(t.networkProtocolName ?? "?") reused=\(t.isReusedConnection) ttfb=\(ms(t.requestStartDate, t.responseStartDate))ms body=\(ms(t.responseStartDate, t.responseEndDate))ms total=\(ms(t.fetchStartDate, t.responseEndDate))ms prio=\(task.priority) \(task.originalRequest?.url?.host ?? "-")")
            }
        }
    }

    // MARK: Totals

    private static let statsLock = NSLock()
    nonisolated(unsafe) private static var counts: [Outcome: Int] = [:]
    nonisolated(unsafe) private static var bytesFromNetwork = 0
    nonisolated(unsafe) private static var bytesFromCache = 0

    static func record(kind: Kind, url: URL?, outcome: Outcome, bodyBytes: Int, networkBytes: Int, status: Int?, ms: Double) {
        statsLock.lock()
        counts[outcome, default: 0] += 1
        switch outcome {
        case .hit, .revalidated, .serviceWorker: bytesFromCache += bodyBytes
        case .miss, .unknown: bytesFromNetwork += max(networkBytes, bodyBytes)
        }
        statsLock.unlock()
        if debug {
            print("[Net] \(kind.rawValue) \(outcome.rawValue) status=\(status.map(String.init) ?? "-") bytes=\(bodyBytes) net=\(networkBytes) \(Int(ms))ms reload=\(navigationIsReload) \(url?.absoluteString ?? "-")")
        }
    }

    /// Totals since launch, for PerfTrace summaries.
    static var perfDescription: String {
        statsLock.lock()
        let c = counts, net = bytesFromNetwork, cache = bytesFromCache
        statsLock.unlock()
        return "hit=\(c[.hit] ?? 0) sw=\(c[.serviceWorker] ?? 0) revalidated=\(c[.revalidated] ?? 0) miss=\(c[.miss] ?? 0) unknown=\(c[.unknown] ?? 0) "
            + "fromNetwork=\(net / 1024)KB fromCache=\(cache / 1024)KB "
            + "urlCache mem=\(shared.currentMemoryUsage / 1024)KB/\(shared.memoryCapacity / 1024)KB "
            + "disk=\(shared.currentDiskUsage / 1024)KB/\(shared.diskCapacity / 1024)KB"
    }
}

// MARK: - Byte-budgeted file caches (LRU by modification date)

/// For the app's own file caches (`Caches/WebFonts`, `Caches/HydraModuleBundles`):
/// a hit re-stamps the file (`touch`), a write schedules `enforce`, which
/// deletes the least recently used files down to 90 % of the budget.
nonisolated enum DiskCacheBudget {
    private static let queue = DispatchQueue(label: "rn.disk-cache-budget", qos: .utility)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var scheduled: Set<String> = []

    /// Per-platform default in MB, overridable by an env var (in MB).
    static func bytes(env: String, iOS: Int, watch: Int) -> Int {
        if let v = ProcessInfo.processInfo.environment[env], let mb = Int(v) { return mb * 1024 * 1024 }
        #if os(watchOS)
        return watch * 1024 * 1024
        #else
        return iOS * 1024 * 1024
        #endif
    }

    /// Marks a file as just used.
    static func touch(_ url: URL) {
        url.withUnsafeFileSystemRepresentation { path in
            if let path { _ = utimes(path, nil) }
        }
    }

    /// Schedules `enforce` on a utility queue (coalesced per directory).
    static func enforceSoon(_ directory: URL, budgetBytes: Int) {
        let key = directory.path
        lock.lock()
        let inserted = scheduled.insert(key).inserted
        lock.unlock()
        guard inserted else { return }
        queue.asyncAfter(deadline: .now() + 0.5) {
            lock.lock(); scheduled.remove(key); lock.unlock()
            enforce(directory, budgetBytes: budgetBytes)
        }
    }

    /// Deletes least recently used files until the directory is within
    /// 90 % of `budgetBytes` (only when it is over the budget).
    @discardableResult
    static func enforce(_ directory: URL, budgetBytes: Int) -> (bytes: Int, evicted: Int) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .totalFileAllocatedSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else {
            return (0, 0)
        }
        var files: [(url: URL, size: Int, used: Date)] = []
        var total = 0
        for item in items {
            guard let v = try? item.resourceValues(forKeys: keys), v.isRegularFile == true else { continue }
            let size = v.totalFileAllocatedSize ?? v.fileSize ?? 0   // as `du` counts it
            files.append((item, size, v.contentModificationDate ?? .distantPast))
            total += size
        }
        guard total > budgetBytes else { return (total, 0) }
        files.sort { $0.used < $1.used }
        let target = budgetBytes / 10 * 9
        var evicted = 0
        for f in files where total > target {
            if (try? FileManager.default.removeItem(at: f.url)) != nil { total -= f.size; evicted += 1 }
        }
        return (total, evicted)
    }

    /// Recursive size of a directory in bytes.
    static func size(of url: URL) -> Int {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var total = 0
        for case let f as URL in e { total += (try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0 }
        return total
    }
}

/// Sizes of every persistent cache under `Library/Caches` (PerfTrace `cacheDirs`).
nonisolated enum PersistentCacheReport {
    static func directorySizes() -> String {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let items = try? FileManager.default.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil) else {
            return "(no Caches)"
        }
        return items.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { "\($0.lastPathComponent)=\(DiskCacheBudget.size(of: $0) / 1024)KB" }
            .joined(separator: " ")
    }
}

/// A service worker's answer to a request (`ResourceHTTPCache.serviceWorkerRouter`).
nonisolated enum ServiceWorkerRouting: Sendable {
    case notHandled
    case networkError
    case response(Data, URLResponse)
}
