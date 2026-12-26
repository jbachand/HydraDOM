import Foundation
import os
import Synchronization   // Atomic<…> (iOS 18 / watchOS 11): the cookie path counters

// MARK: - Cookie path counters
//
// The engine side is measured and fixed in the engine; this is the app side: every `document.cookie` read / write,
// every `Cookie:` header computed, every `Set-Cookie` stored (`HydraCountingCookieJar`, the decorator every JeffJS bridge
// and the renderer get) and the renderer's own per-request work (`HydraCookieJars.prepare`, `Hop.attach` / `store`,
// `site(for:)`, the persistent-save scheduling) are counted and timed. Always on: relaxed atomics + one
// `CLOCK_UPTIME_RAW` read per call (~50–100 ns), no allocation. Eviction accounting (a write that pushed the jar past
// `maxCookies`) is only done when the jar is within one write of its cap.
//
// Reported at load end: `[CookieStats] …` right after `[RenderReady]` (phone;
// also the console Core tab and the PerfTrace `cookies` provider) and
// `cookies=…` on the watch's `[WatchRender] summary` / `settled` lines. Reset
// by `HydraCookieJars.beginNavigation`. A/B: `HYDRADOM_COOKIE_STATS=0` hands out the
// raw engine jar (no decorator, counters stay 0), `HYDRADOM_COOKIE_SITE_CACHE=0`
// computes `site(for:)` per call instead of caching it by host.
nonisolated final class HydraCookieCounter: Sendable {
    let calls = Atomic<Int>(0)
    let nanos = Atomic<UInt64>(0)
    let maxNanos = Atomic<UInt64>(0)
    let maxBytes = Atomic<Int>(0)
    /// Sum of the result sizes (`document.cookie` reads: the bytes handed to JS).
    let bytes = Atomic<Int>(0)

    @inline(__always) static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    @inline(__always) func record(since start: UInt64, bytes: Int = 0) {
        let dt = Self.now() &- start
        calls.add(1, ordering: .relaxed)
        nanos.add(dt, ordering: .relaxed)
        maxNanos.max(dt, ordering: .relaxed)
        if bytes > 0 { maxBytes.max(bytes, ordering: .relaxed); self.bytes.add(bytes, ordering: .relaxed) }
    }

    func reset() {
        calls.store(0, ordering: .relaxed); nanos.store(0, ordering: .relaxed)
        maxNanos.store(0, ordering: .relaxed); maxBytes.store(0, ordering: .relaxed); bytes.store(0, ordering: .relaxed)
    }

    var count: Int { calls.load(ordering: .relaxed) }
    var totalMs: Double { Double(nanos.load(ordering: .relaxed)) / 1e6 }

    /// `N (x ms, avg y µs, max z µs[, max b B])`; `N` alone when nothing happened.
    func description(withBytes: Bool = false) -> String {
        let n = count
        guard n > 0 else { return "0" }
        let total = totalMs
        var s = String(format: "%d (%.1f ms, avg %.1f µs, max %.0f µs", n, total, total * 1000 / Double(n),
                       Double(maxNanos.load(ordering: .relaxed)) / 1e3)
        if withBytes { s += ", max \(maxBytes.load(ordering: .relaxed)) B, sum \(bytes.load(ordering: .relaxed) / 1024) KB" }
        return s + ")"
    }
}

nonisolated enum HydraCookieStats {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_COOKIE_STATS"] != "0"
    /// `document.cookie` reads (JeffJS native accessor, JSC bridge).
    static let docGet = HydraCookieCounter()
    /// `document.cookie = …` writes.
    static let docSet = HydraCookieCounter()
    /// `Cookie:` headers computed (renderer requests, JeffJS fetch/XHR/WebSocket, beacons).
    static let header = HydraCookieCounter()
    /// `Set-Cookie` responses stored (renderer, JeffJS fetch/XHR).
    static let store = HydraCookieCounter()
    /// `HydraCookieJars.prepare` (partition + Hop + the first attach) per renderer request.
    static let hopPrepare = HydraCookieCounter()
    /// `Hop.attach` (every hop, redirects included).
    static let hopAttach = HydraCookieCounter()
    /// `Hop.store` (Set-Cookie split + jar store + debug line).
    static let hopStore = HydraCookieCounter()
    /// `HydraCookieJars.site(for:)` (registrable-domain computation / cache hit).
    static let site = HydraCookieCounter()
    /// `jar(forSite:)` / `countingJar(forSite:)` lookups (lock + dictionary).
    static let jarLookup = HydraCookieCounter()
    /// Persistent-save scheduling: `onChange(persistent)` calls, and the coalesced writes done.
    static let saveScheduled = Atomic<Int>(0)
    static let saveWritten = HydraCookieCounter()
    /// Set-Cookie lines handed to `store` (a response may carry several).
    static let storeLines = Atomic<Int>(0)
    /// Cookies the cap evicted (`maxCookies`), and writes that evicted at least one.
    static let evictions = Atomic<Int>(0)
    static let evictingWrites = Atomic<Int>(0)
    static let siteCacheHits = Atomic<Int>(0)

    static func reset() {
        for c in [docGet, docSet, header, store, hopPrepare, hopAttach, hopStore, site, jarLookup, saveWritten] { c.reset() }
        saveScheduled.store(0, ordering: .relaxed); storeLines.store(0, ordering: .relaxed)
        evictions.store(0, ordering: .relaxed); evictingWrites.store(0, ordering: .relaxed)
        siteCacheHits.store(0, ordering: .relaxed)
    }

    /// One line: `doc.get=N (ms, avg µs, max µs, max B) doc.set=… header=… store=… hop.prepare=… hop.attach=…
    /// hop.store=… site()=… (cache hits) jar=K cookies (P persistent, cap C) evictions=E/W writes saves=S/W`.
    /// `jar=` reads the top-level site's jar once (`allCookies`: lock + copy).
    static func summaryLine() -> String {
        var jarPart = "jar=-"
        if let siteName = HydraCookieJars.topLevelSite {
            let all = HydraCookieJars.jar(forSite: siteName).allCookies
            let persistent = all.filter { !$0.isSession }.count
            let bytes = all.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count + 1 }
            jarPart = "jar=\(all.count) cookies (\(persistent) persistent, \(bytes) B, cap \(HydraCookieJars.maxCookiesPerSite)) site=\(siteName)"
        }
        return "doc.get=\(docGet.description(withBytes: true)) doc.set=\(docSet.description()) "
            + "header=\(header.description(withBytes: true)) store=\(store.description()) lines=\(storeLines.load(ordering: .relaxed)) "
            + "hop.prepare=\(hopPrepare.description()) hop.attach=\(hopAttach.description()) hop.store=\(hopStore.description()) "
            + "site()=\(site.description()) cacheHits=\(siteCacheHits.load(ordering: .relaxed)) jarLookup=\(jarLookup.description()) "
            + "\(jarPart) evictions=\(evictions.load(ordering: .relaxed))/\(evictingWrites.load(ordering: .relaxed)) writes "
            + "saves=\(saveScheduled.load(ordering: .relaxed)) scheduled/\(saveWritten.description(withBytes: true)) written"
            + (enabled ? "" : " (HYDRADOM_COOKIE_STATS=0: jar calls not counted)")
    }
}

/// The counting decorator over the engine's jar: forwards every call and
/// records count / time / result size, plus cap evictions on writes.
nonisolated final class HydraCountingCookieJar: JeffJSCookieJar, Sendable {
    let inner: JeffJSMemoryCookieJar

    init(_ inner: JeffJSMemoryCookieJar) { self.inner = inner }

    func cookieHeader(for url: URL, sameSite: Bool) -> String? {
        let t = HydraCookieCounter.now()
        let r = inner.cookieHeader(for: url, sameSite: sameSite)
        HydraCookieStats.header.record(since: t, bytes: r?.utf8.count ?? 0)
        return r
    }

    func store(setCookieLines: [String], for url: URL) {
        let t = HydraCookieCounter.now()
        HydraCookieStats.storeLines.add(setCookieLines.count, ordering: .relaxed)
        countingEvictions(writes: setCookieLines.count, names: { setCookieLines.map(Self.cookieName) }) {
            inner.store(setCookieLines: setCookieLines, for: url)
        }
        HydraCookieStats.store.record(since: t)
    }

    func documentCookie(for url: URL) -> String {
        let t = HydraCookieCounter.now()
        let r = inner.documentCookie(for: url)
        HydraCookieStats.docGet.record(since: t, bytes: r.utf8.count)
        return r
    }

    func setDocumentCookie(_ cookieString: String, for url: URL) {
        let t = HydraCookieCounter.now()
        countingEvictions(writes: 1, names: { [Self.cookieName(cookieString)] }) {
            inner.setDocumentCookie(cookieString, for: url)
        }
        HydraCookieStats.docSet.record(since: t)
    }

    private static func cookieName(_ line: String) -> String {
        let pair = line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }

    private static func identity(_ c: JeffJSCookie) -> String {
        c.name + "\u{1}" + c.domain + "\u{1}" + (c.hostOnly ? "1" : "0") + "\u{1}" + c.path
    }

    /// Runs `body`; when the jar is within `writes` of its cap, compares the
    /// cookies before and after and counts the ones that vanished without the
    /// write naming them (the cap's LRU evictions).
    private func countingEvictions(writes: Int, names: () -> [String], _ body: () -> Void) {
        let before = inner.allCookies
        guard before.count + writes > inner.maxCookies else { body(); return }
        body()
        let after = Set(inner.allCookies.map(Self.identity))
        let written = Set(names())
        let gone = before.filter { !after.contains(Self.identity($0)) && !written.contains($0.name) }.count
        if gone > 0 {
            HydraCookieStats.evictions.add(gone, ordering: .relaxed)
            HydraCookieStats.evictingWrites.add(1, ordering: .relaxed)
        }
    }
}

// MARK: - Cookies: one jar per top-level site
//
// Every cookie of a page lives in ONE jar with HTTP semantics (the engine's
// `JeffJSMemoryCookieJar`, RFC 6265bis: Domain / Path / Expires / Max-Age /
// Secure / HttpOnly / SameSite): the document request, every subresource
// (`ResourceHTTPCache.load` is the funnel: `Hop` attaches `Cookie:` and stores
// `Set-Cookie`, redirects included), JeffJS `fetch()` / XHR / WebSocket
// (`JeffJSFetchBridge.cookieJar`, `JeffJSWebSocketBridge.cookieJar`) and
// `document.cookie` (`JeffJSCookieBridge`, HttpOnly hidden).
//
// Partitioned by top-level site: each registrable domain the user visits (`shop.example`, `news.example`) has its
// own private jar, which also holds the cookies of every third-party host its pages talk to — a tracker embedded on two
// sites gets two independent cookies. `HTTPCookieStorage.shared` is never used: requests go out with
// `httpShouldHandleCookies = false` and exactly the jar's `Cookie:` header.
//
// Session cookies live for the app session (the jar instances are kept);
// persistent ones are written per site to
// `Library/Cookies/HydraCookies/<site>/cookies.json` (compact JSON, debounced),
// capped per site (`maxCookiesPerSite`, `maxBytesPerSite`) with at most
// `maxSites` sites on disk (least recently used site evicted).
//
// `HYDRADOM_COOKIES_LEGACY=1`: the old two jars (URLSession's shared storage for
// server cookies, the UserDefaults `cookies` namespace for `document.cookie`).
// `HYDRADOM_COOKIE_DEBUG=1` prints `[Cookie] …` for every attach / store.
nonisolated enum HydraCookieJars {

    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_COOKIES_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_COOKIE_DEBUG"] == "1"

    #if os(watchOS)
    static let maxCookiesPerSite = 60
    static let maxBytesPerSite = 16 * 1024
    static let maxSites = 24
    #else
    static let maxCookiesPerSite = 180
    static let maxBytesPerSite = 64 * 1024
    static let maxSites = 200
    #endif

    static var directory: URL? {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Cookies/HydraCookies", isDirectory: true)
    }

    /// The partition key of a URL: its registrable domain ("file" for file:, "opaque" for about:/data:). Cached by host
    /// for http(s)/ws(s) URLs (cookie perf, the registrable-domain split ran 3× per renderer request,
    /// `HYDRADOM_COOKIE_SITE_CACHE=0` = compute every time).
    static func site(for url: URL?) -> String {
        guard let url else { return "opaque" }
        let t = HydraCookieCounter.now()
        defer { HydraCookieStats.site.record(since: t) }
        if siteCacheEnabled, let scheme = url.scheme, let host = url.host, !host.isEmpty {
            switch scheme {
            case "http", "https", "ws", "wss":
                if let cached = siteCache.withLock({ $0[host] }) {
                    HydraCookieStats.siteCacheHits.add(1, ordering: .relaxed)
                    return cached
                }
                let computed = JeffJSCookieParsing.site(of: url) ?? "opaque"
                siteCache.withLock { cache in
                    if cache.count >= siteCacheCap { cache.removeAll(keepingCapacity: true) }
                    cache[host] = computed
                }
                return computed
            default:
                break
            }
        }
        return JeffJSCookieParsing.site(of: url) ?? "opaque"
    }

    static let siteCacheEnabled = ProcessInfo.processInfo.environment["HYDRADOM_COOKIE_SITE_CACHE"] != "0"
    private static let siteCacheCap = 1024
    private static let siteCache = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    // MARK: Jars

    private static let lock = NSLock()
    nonisolated(unsafe) private static var jars: [String: JeffJSMemoryCookieJar] = [:]
    nonisolated(unsafe) private static var countingJars: [String: HydraCountingCookieJar] = [:]
    nonisolated(unsafe) private static var _topLevelSite: String?
    nonisolated(unsafe) private static var pendingNavigationURL: URL?

    /// The jar of top-level site `site` (loaded from disk on first use).
    static func jar(forSite site: String) -> JeffJSMemoryCookieJar {
        let t = HydraCookieCounter.now()
        defer { HydraCookieStats.jarLookup.record(since: t) }
        lock.lock()
        if let j = jars[site] { lock.unlock(); return j }
        lock.unlock()
        let data = file(for: site).flatMap { try? Data(contentsOf: $0) }
        let fresh = JeffJSMemoryCookieJar(site: site, persistentData: data, maxCookies: maxCookiesPerSite,
                                          onChange: { persistent in if persistent { scheduleSave(site: site) } })
        lock.lock(); defer { lock.unlock() }
        if let j = jars[site] { return j }   // lost a race
        jars[site] = fresh
        if let f = file(for: site), data != nil { DiskCacheBudget.touch(f) }
        return fresh
    }

    /// The jar of the top-level document at `documentURL`.
    static func jar(for documentURL: URL?) -> JeffJSMemoryCookieJar { jar(forSite: site(for: documentURL)) }

    /// The jar of top-level site `site` behind the counting decorator
    /// (`HydraCookieStats`): what the JeffJS bridges, the renderer's `Hop` and the
    /// JSC `document.cookie` use. The raw jar under `HYDRADOM_COOKIE_STATS=0`.
    static func countingJar(forSite site: String) -> any JeffJSCookieJar {
        let raw = jar(forSite: site)
        guard HydraCookieStats.enabled else { return raw }
        lock.lock(); defer { lock.unlock() }
        if let c = countingJars[site] { return c }
        let c = HydraCountingCookieJar(raw)
        countingJars[site] = c
        return c
    }

    /// The counting jar of the top-level document at `documentURL`.
    static func countingJar(for documentURL: URL?) -> any JeffJSCookieJar { countingJar(forSite: site(for: documentURL)) }

    /// The site of the page being shown (nil before the first navigation).
    static var topLevelSite: String? { lock.lock(); defer { lock.unlock() }; return _topLevelSite }

    // MARK: Navigation (the model)

    /// A top-level navigation to `url` starts: its request (and the redirects it
    /// follows) are first-party to each hop's own site; everything loaded after
    /// it uses the final site's jar.
    static func beginNavigation(to url: URL) {
        HydraCookieStats.reset()
        lock.lock(); _topLevelSite = site(for: url); pendingNavigationURL = url; lock.unlock()
    }

    static func isNavigationRequest(_ url: URL?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return url != nil && url == pendingNavigationURL
    }

    fileprivate static func navigationMoved(to url: URL) {
        lock.lock(); _topLevelSite = site(for: url); pendingNavigationURL = url; lock.unlock()
    }

    fileprivate static func navigationFinished(_ url: URL?) {
        lock.lock(); if pendingNavigationURL == url { pendingNavigationURL = nil }; lock.unlock()
    }

    // MARK: Renderer requests (`ResourceHTTPCache.load`)

    /// Sets `request`'s cookies from its partition's jar and returns the
    /// per-request state the task delegate needs (nil under `HYDRADOM_COOKIES_LEGACY`).
    static func prepare(_ request: inout URLRequest, kind: ResourceHTTPCache.Kind) -> Hop? {
        guard !legacy else { return nil }
        let t = HydraCookieCounter.now()
        defer { HydraCookieStats.hopPrepare.record(since: t) }
        let navigation = kind == .document && isNavigationRequest(request.url)
        let partition = navigation ? site(for: request.url) : (topLevelSite ?? site(for: request.url))
        let hop = Hop(site: partition, navigation: navigation)
        hop.attach(to: &request)
        return hop
    }

    /// Cookie state of one renderer request: the partition (which follows a
    /// top-level navigation's redirects) and the jar I/O at each hop.
    final class Hop: @unchecked Sendable {
        private let lock = NSLock()
        private var site: String
        let navigation: Bool

        init(site: String, navigation: Bool) { self.site = site; self.navigation = navigation }

        private var partition: String { lock.lock(); defer { lock.unlock() }; return site }

        /// `httpShouldHandleCookies = false` + exactly the jar's `Cookie:` header.
        func attach(to request: inout URLRequest) {
            let t = HydraCookieCounter.now()
            defer { HydraCookieStats.hopAttach.record(since: t) }
            request.httpShouldHandleCookies = false
            request.setValue(nil, forHTTPHeaderField: "Cookie")
            guard let url = request.url else { return }
            let partition = partition
            let sameSite = navigation || HydraCookieJars.site(for: url) == partition
            let header = HydraCookieJars.countingJar(forSite: partition).cookieHeader(for: url, sameSite: sameSite)
            if let header { request.setValue(header, forHTTPHeaderField: "Cookie") }
            if HydraCookieJars.debug {
                print("[Cookie] attach site=\(partition) sameSite=\(sameSite) \(url.absoluteString) cookie=\(header ?? "-")")
            }
        }

        /// A redirect: the 3xx's `Set-Cookie` goes to the jar, the next hop gets its cookies.
        func redirect(from response: HTTPURLResponse, to next: inout URLRequest) {
            store(response)
            if navigation, let to = next.url {
                lock.lock(); site = HydraCookieJars.site(for: to); lock.unlock()
                HydraCookieJars.navigationMoved(to: to)
            }
            attach(to: &next)
        }

        /// The final response's `Set-Cookie` — only when it came from the network
        /// (a response replayed from the HTTP cache is not processed again; a
        /// 304 contributes its own headers, not the stored ones).
        func didFinish(_ metrics: URLSessionTaskMetrics) {
            guard let last = metrics.transactionMetrics.last else { return }
            if navigation { HydraCookieJars.navigationFinished(last.request.url) }
            guard last.resourceFetchType == .networkLoad, let http = last.response as? HTTPURLResponse else { return }
            store(http)
        }

        /// A response a caller read itself (no task metrics: the Just module fetch's manual redirect loop):
        /// its `Set-Cookie` goes to the partition's jar.
        func storeResponse(_ response: HTTPURLResponse) { store(response) }

        private func store(_ response: HTTPURLResponse) {
            guard let url = response.url else { return }
            let t = HydraCookieCounter.now()
            defer { HydraCookieStats.hopStore.record(since: t) }
            let lines = JeffJSCookieParsing.setCookieLines(from: response)
            guard !lines.isEmpty else { return }
            let partition = partition
            HydraCookieJars.countingJar(forSite: partition).store(setCookieLines: lines, for: url)
            if HydraCookieJars.debug {
                // Name + attributes of every Set-Cookie (values elided): which cookies a
                // response sets, and whether script can see/overwrite them (HttpOnly).
                let summary = lines.map { line -> String in
                    let parts = line.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                    let name = parts.first.map { String($0.split(separator: "=", maxSplits: 1).first ?? "") } ?? ""
                    let attrs = parts.dropFirst().map { $0.split(separator: "=", maxSplits: 1).first.map(String.init) ?? "" }
                        .map { $0.lowercased() }
                        .filter { ["httponly", "secure", "domain", "path", "samesite", "max-age", "expires"].contains($0) }
                    return "\(name)[\(attrs.joined(separator: ","))]"
                }.joined(separator: " ")
                print("[Cookie] store site=\(partition) \(url.absoluteString) set-cookie=\(lines.count) \(summary)")
            }
        }
    }

    // MARK: Persistence

    private static let saveQueue = DispatchQueue(label: "hydradom.cookies.save", qos: .utility)
    nonisolated(unsafe) private static var pendingSaves: Set<String> = []

    private static func file(for site: String) -> URL? {
        let safe = site.replacingOccurrences(of: "/", with: "_")
        return directory?.appendingPathComponent(safe, isDirectory: true).appendingPathComponent("cookies.json")
    }

    /// Coalesced (0.5 s) write of a site's persistent cookies.
    private static func scheduleSave(site: String) {
        HydraCookieStats.saveScheduled.add(1, ordering: .relaxed)
        lock.lock()
        let inserted = pendingSaves.insert(site).inserted
        lock.unlock()
        guard inserted else { return }
        saveQueue.asyncAfter(deadline: .now() + 0.5) {
            lock.lock(); pendingSaves.remove(site); let jar = jars[site]; lock.unlock()
            guard let jar, let f = file(for: site) else { return }
            let t = HydraCookieCounter.now()
            let fm = FileManager.default
            if let data = jar.persistentData(maxBytes: maxBytesPerSite) {
                try? fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: f, options: .atomic)
                enforceSiteLimit()
                HydraCookieStats.saveWritten.record(since: t, bytes: data.count)
            } else {
                try? fm.removeItem(at: f.deletingLastPathComponent())
            }
        }
    }

    /// Settings drawer "Clear Cookies & Website Data" (Safari's Clear History and Website Data, minus history): every
    /// site's jar (in memory and on disk) and the pages' web storage
    /// (`<scope>.local_storage|session_storage|cookies.<key>` defaults entries — the keys `visual_loop.sh` clears for
    /// offline runs). Set by the service worker system (JS/, not visible from Network/'s boot-harness build).
    nonisolated(unsafe) static var clearServiceWorkers: (@Sendable () -> Void)?

    static func clearAllWebsiteData() {
        lock.lock(); let live = Array(jars.values); lock.unlock()
        for jar in live { jar.removeAll() }
        if let dir = directory { try? FileManager.default.removeItem(at: dir) }
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where !key.hasPrefix("render.")
            && (key.contains(".local_storage.") || key.contains(".session_storage.") || key.contains(".cookies.")) {
            defaults.removeObject(forKey: key)
        }
        // localStorage files (Library/Storage/HydraLocalStorage) + in-memory sessionStorage.
        HydraWebStorage.shared.removeAll()
        HydraPageStorage.clearWebsiteData()
        CacheStorageStore.shared.removeAll()   // Cache API (Network/CacheStorageStore.swift)
        clearServiceWorkers?()                 // registrations + scripts (JS/ServiceWorkers.swift)
        // Instant previews of repeat visits (PagePreviewCache.swift, phone only): pictures of signed-in pages.
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: caches.appendingPathComponent("HydraPagePreviews", isDirectory: true))
        }
        print("[Cookie] cleared all website data (\(live.count) live jars)")
    }

    /// Site-data hand-off (HydraSiteDataHandoff.swift): writes every loaded jar's persistent cookies now,
    /// so a copy of `directory` holds the current state.
    static func persistLoadedNow() {
        lock.lock(); let live = jars; lock.unlock()
        let fm = FileManager.default
        for (site, jar) in live {
            guard let f = file(for: site), let data = jar.persistentData(maxBytes: maxBytesPerSite) else { continue }
            try? fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: f, options: .atomic)
        }
    }

    /// Site-data hand-off: drops loaded jars whose files were replaced (directory names), so the next
    /// use reads the imported file.
    static func forgetLoaded(sites names: [String]) {
        guard !names.isEmpty else { return }
        let set = Set(names)
        lock.lock()
        for site in Array(jars.keys) where set.contains(site.replacingOccurrences(of: "/", with: "_")) {
            jars[site] = nil; countingJars[site] = nil
        }
        lock.unlock()
    }

    /// Keeps at most `maxSites` site directories (least recently used out).
    private static func enforceSiteLimit() {
        guard let dir = directory,
              let sites = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
              sites.count > maxSites else { return }
        let dated = sites.map { site -> (URL, Date) in
            let f = site.appendingPathComponent("cookies.json")
            let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (site, d)
        }.sorted { $0.1 < $1.1 }
        for (site, _) in dated.prefix(sites.count - maxSites) { try? FileManager.default.removeItem(at: site) }
    }
}
