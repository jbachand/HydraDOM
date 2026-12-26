// CacheStorageStore.swift
// The Cache API's storage (Service Workers §5.4 "request response list" per cache, the CacheStorage
// name→cache map per storage key), persistent on disk. Service worker plan, stage 2 (2026-10-21).
//
// Partition = (top-level site, origin) — the cookie jar rule (`HydraCookieJars.site`): a third-party
// frame's caches are its own under each top-level site, like Safari's partitioned storage.
// Disk: `Library/Storage/HydraCacheStorage/<site>/<scheme>_<host>_<port>/manifest.json` (cache names
// in creation order, each cache's entries in insertion order: request URL/method/headers, response
// status/headers/url/type, body file name) + `bodies/<uuid>`. Loaded lazily, written back atomically
// after every change (bodies first, then the manifest). Quota per partition (iOS 200 MB, watchOS
// 12 MB) → `QuotaExceededError`; partitions beyond the total budget (iOS 1 GB, watchOS 40 MB) are
// evicted least recently used, whole. "Clear Cookies & Website Data" calls `removeAll()`.
// Matching is Service Workers §5.4.4 "query cache" / "request matches cached item": URL without
// fragment, `ignoreSearch`, `ignoreMethod` (else only GET matches), and Vary over the stored request
// headers unless `ignoreVary` (`Vary: *` never matches).
// `HYDRADOM_CACHE_STORAGE_DEBUG=1` prints `[CacheStorage] …`.

import Foundation

nonisolated final class CacheStorageStore: @unchecked Sendable {
    static let shared = CacheStorageStore()

    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_CACHE_STORAGE_DEBUG"] == "1"
    #if os(watchOS)
    static let partitionQuota = 12 * 1024 * 1024
    static let totalBudget = 40 * 1024 * 1024
    #else
    static let partitionQuota = 200 * 1024 * 1024
    static let totalBudget = 1024 * 1024 * 1024
    #endif

    struct Entry: Codable, Sendable {
        var url: String            // request URL, fragment removed
        var method: String
        var requestHeaders: [[String]]   // [name (lowercase), value]
        var status: Int
        var statusText: String
        var headers: [[String]]
        var responseURL: String
        var type: String           // basic | cors | opaque | default
        var redirected: Bool
        var body: String?          // body file name, nil = null body
        var bodySize: Int
    }

    struct CacheRecord: Codable, Sendable {
        var name: String
        var entries: [Entry]
    }

    struct Manifest: Codable, Sendable {
        var caches: [CacheRecord] = []
        var lastUsed: Double = 0
        var bytes: Int { caches.reduce(0) { $0 + $1.entries.reduce(0) { $0 + $1.bodySize } } }
    }

    struct MatchOptions: Sendable {
        var ignoreSearch = false
        var ignoreMethod = false
        var ignoreVary = false
    }

    enum Failure: Error { case quota }

    private let lock = NSLock()
    private var manifests: [String: Manifest] = [:]   // partition key → loaded manifest

    private static let root: URL? = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
        .appendingPathComponent("Storage/HydraCacheStorage", isDirectory: true)

    static func log(_ s: @autoclosure () -> String) { if debug { print("[CacheStorage] " + s()) } }

    /// "<site>/<scheme>_<host>_<port>" for a document at `documentURL` under the top-level page `topLevelURL`.
    static func partition(documentURL: URL, topLevelURL: URL) -> String {
        let site = HydraCookieJars.site(for: topLevelURL)
        func safe(_ s: String) -> String { String(s.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" }) }
        let origin = "\(documentURL.scheme ?? "x")_\(documentURL.host ?? "")_\(documentURL.port ?? 0)"
        return safe(site.isEmpty ? "_" : site) + "/" + safe(origin)
    }

    private func dir(_ partition: String) -> URL? { Self.root?.appendingPathComponent(partition, isDirectory: true) }

    private func load(_ partition: String) -> Manifest {
        if let m = manifests[partition] { return m }
        var m = Manifest()
        if let d = dir(partition), let data = try? Data(contentsOf: d.appendingPathComponent("manifest.json")),
           let decoded = try? JSONDecoder().decode(Manifest.self, from: data) {
            m = decoded
        }
        manifests[partition] = m
        return m
    }

    private func save(_ partition: String, _ m: Manifest) {
        var m = m
        m.lastUsed = Date().timeIntervalSince1970
        manifests[partition] = m
        guard let d = dir(partition) else { return }
        try? FileManager.default.createDirectory(at: d.appendingPathComponent("bodies"), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(m) { try? data.write(to: d.appendingPathComponent("manifest.json"), options: .atomic) }
    }

    private func removeBody(_ partition: String, _ name: String?) {
        guard let name, let d = dir(partition) else { return }
        try? FileManager.default.removeItem(at: d.appendingPathComponent("bodies/" + name))
    }

    // MARK: CacheStorage

    func keys(_ partition: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return load(partition).caches.map(\.name)
    }

    func has(_ partition: String, _ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return load(partition).caches.contains { $0.name == name }
    }

    func open(_ partition: String, _ name: String) {
        lock.lock(); defer { lock.unlock() }
        var m = load(partition)
        guard !m.caches.contains(where: { $0.name == name }) else { return }
        m.caches.append(CacheRecord(name: name, entries: []))
        save(partition, m)
        Self.log("open \(partition) '\(name)'")
    }

    func deleteCache(_ partition: String, _ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var m = load(partition)
        guard let i = m.caches.firstIndex(where: { $0.name == name }) else { return false }
        for e in m.caches[i].entries { removeBody(partition, e.body) }
        m.caches.remove(at: i)
        save(partition, m)
        return true
    }

    // MARK: Cache

    static func stripFragment(_ url: String) -> String {
        guard let i = url.firstIndex(of: "#") else { return url }
        return String(url[..<i])
    }

    private static func stripQuery(_ url: String) -> String {
        let u = stripFragment(url)
        guard let i = u.firstIndex(of: "?") else { return u }
        return String(u[..<i])
    }

    /// Service Workers §5.4.4.1 "request matches cached item".
    static func matches(_ e: Entry, url: String, method: String, requestHeaders: [[String]], options: MatchOptions) -> Bool {
        if !options.ignoreMethod && method != "GET" { return false }
        let a = options.ignoreSearch ? stripQuery(url) : stripFragment(url)
        let b = options.ignoreSearch ? stripQuery(e.url) : e.url
        guard a == b else { return false }
        if options.ignoreVary { return true }
        let vary = e.headers.filter { $0.first == "vary" }.flatMap { ($0.count > 1 ? $0[1] : "").split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        for name in vary {
            if name == "*" { return false }
            func value(_ hs: [[String]]) -> String? {
                let vs = hs.filter { $0.first == name }.map { $0.count > 1 ? $0[1] : "" }
                return vs.isEmpty ? nil : vs.joined(separator: ", ")
            }
            if value(e.requestHeaders) != value(requestHeaders) { return false }
        }
        return true
    }

    /// The matching entries of one cache (`name`) or of every cache in creation order (`name` nil), with bodies.
    func match(_ partition: String, cache name: String?, url: String?, method: String, requestHeaders: [[String]],
               options: MatchOptions, limit: Int) -> [(Entry, Data?)] {
        lock.lock(); defer { lock.unlock() }
        let m = load(partition)
        var out: [(Entry, Data?)] = []
        for c in m.caches where name == nil || c.name == name {
            for e in c.entries where url == nil || Self.matches(e, url: url!, method: method, requestHeaders: requestHeaders, options: options) {
                let body = e.body.flatMap { b in dir(partition).flatMap { try? Data(contentsOf: $0.appendingPathComponent("bodies/" + b)) } }
                out.append((e, body))
                if out.count >= limit { return out }
            }
            if name == nil && !out.isEmpty { return out }   // CacheStorage.match: the first cache with a match
        }
        return out
    }

    /// `Cache.put` (§5.4.4.3 batch "put"): replaces the entries the request matches (Vary of the stored ones).
    func put(_ partition: String, cache name: String, entry: Entry, body: Data?) throws {
        lock.lock(); defer { lock.unlock() }
        var m = load(partition)
        if !m.caches.contains(where: { $0.name == name }) { m.caches.append(CacheRecord(name: name, entries: [])) }
        guard let ci = m.caches.firstIndex(where: { $0.name == name }) else { return }
        var entry = entry
        entry.url = Self.stripFragment(entry.url)
        let replaced = m.caches[ci].entries.filter {
            Self.matches($0, url: entry.url, method: "GET", requestHeaders: entry.requestHeaders, options: MatchOptions())
        }
        let freed = replaced.reduce(0) { $0 + $1.bodySize }
        if m.bytes - freed + (body?.count ?? 0) > Self.partitionQuota { throw Failure.quota }
        if let body, let d = dir(partition) {
            try? FileManager.default.createDirectory(at: d.appendingPathComponent("bodies"), withIntermediateDirectories: true)
            let file = UUID().uuidString
            try body.write(to: d.appendingPathComponent("bodies/" + file), options: .atomic)
            entry.body = file
            entry.bodySize = body.count
        } else {
            entry.body = nil
            entry.bodySize = 0
        }
        for r in replaced { removeBody(partition, r.body) }
        // WebKit replaces the first matching entry in place (the list keeps its position; spec: appended).
        let at = m.caches[ci].entries.firstIndex { e in replaced.contains { $0.body == e.body && $0.url == e.url } }
        m.caches[ci].entries.removeAll { e in replaced.contains { $0.body == e.body && $0.url == e.url } }
        m.caches[ci].entries.insert(entry, at: min(at ?? m.caches[ci].entries.count, m.caches[ci].entries.count))
        save(partition, m)
        Self.log("put \(partition) '\(name)' \(entry.url) \(entry.bodySize) B")
        enforceBudgetLocked()
    }

    func delete(_ partition: String, cache name: String, url: String, method: String, requestHeaders: [[String]],
                options: MatchOptions) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var m = load(partition)
        guard let ci = m.caches.firstIndex(where: { $0.name == name }) else { return false }
        let hit = m.caches[ci].entries.filter { Self.matches($0, url: url, method: method, requestHeaders: requestHeaders, options: options) }
        guard !hit.isEmpty else { return false }
        for h in hit { removeBody(partition, h.body) }
        m.caches[ci].entries.removeAll { e in hit.contains { $0.body == e.body && $0.url == e.url } }
        save(partition, m)
        return true
    }

    /// Bytes stored for a partition (StorageManager.estimate).
    func usage(_ partition: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return load(partition).bytes
    }

    // MARK: Budget

    private func enforceBudgetLocked() {
        guard let root = Self.root,
              let sites = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        var parts: [(key: String, bytes: Int, used: Double)] = []
        for s in sites {
            for o in (try? FileManager.default.contentsOfDirectory(at: s, includingPropertiesForKeys: nil)) ?? [] {
                let key = s.lastPathComponent + "/" + o.lastPathComponent
                let m = load(key)
                parts.append((key, m.bytes, m.lastUsed))
            }
        }
        var total = parts.reduce(0) { $0 + $1.bytes }
        for p in parts.sorted(by: { $0.used < $1.used }) where total > Self.totalBudget {
            if let d = dir(p.key) { try? FileManager.default.removeItem(at: d) }
            manifests[p.key] = nil
            total -= p.bytes
            print("[CacheStorage] evicted \(p.key) (\(p.bytes) B, over the \(Self.totalBudget) B budget)")
        }
    }

    /// "Clear Cookies & Website Data".
    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        manifests.removeAll()
        if let root = Self.root { try? FileManager.default.removeItem(at: root) }
    }
}
