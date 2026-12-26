import Foundation

// MARK: - Web Storage: file-backed per-origin localStorage
//
// Safari's model: `localStorage` is a per-origin key/value store with a quota,
// one file per origin under `Library/Storage/HydraLocalStorage/<origin>/
// localstorage.json` (beside the cookie jars' `Library/Cookies/HydraCookies/<site>/`),
// loaded lazily the first time a page of the origin touches it, kept in memory
// while in use and written back coalesced (0.5 s debounce, off the JS thread,
// atomic replace). The engine's `JeffJSStorageBridge` does the rest (quota →
// `QuotaExceededError`, key order, `storage` events, sessionStorage in memory per
// browsing context); this is its `JeffJSWebStorageStore`.
//
// Budgets come from the engine config (`JeffJSConfig.plist`, env `JEFFJS_<KEY>`):
// `storage.localQuotaBytes` per origin (iOS 5 MB, watchOS 1 MB) and
// `storage.totalBudgetBytes` for every origin together (iOS 50 MB, watchOS 8 MB;
// whole origins evicted, least recently used first).
//
// **Never UserDefaults for page data**: until 2026-10-01 both engines kept `<scope>.local_storage.<key>` entries in the
// preferences plist; a reference site's 940 KB `MediaWikiModuleStore:enwiki` grew it to 1.9 MB and watchOS aborted the
// app (`__CFPREFERENCES_HAS_DETECTED_THIS_APP_TRYING_TO_STORE_TOO_MUCH_DATA__`) on every later write.
// `migrateLegacyDefaults()` moves those entries out once (per launch it finds none) and deletes them so the plist
// shrinks; an origin that has no file yet takes over its old root-domain scope's items.
//
// `HYDRADOM_STORAGE_DEBUG=1` prints `[WebStorage] load|save|evict …`; quota
// rejections, migrations and evictions are always printed.
//
// Compiled with the engine's Web Storage API only (build flag `HYDRADOM_ENGINE_WEBSTORAGE`).
nonisolated final class HydraWebStorage: JeffJSWebStorageStore, @unchecked Sendable {

    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_STORAGE_DEBUG"] == "1"

    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Storage/HydraLocalStorage", isDirectory: true)
    }

    static let shared = HydraWebStorage(directory: defaultDirectory,
                                     quotaBytes: StorageLimits.localQuotaBytes,
                                     totalBudgetBytes: StorageLimits.totalBudgetBytes)

    nonisolated(unsafe) private static var installed = false
    private static let installLock = NSLock()

    /// Makes this the engine's persistent store and runs the defaults migration
    /// (once per process; called before the first storage bridge is made).
    static func install() {
        installLock.lock()
        let first = !installed
        installed = true
        installLock.unlock()
        guard first else { return }
        shared.migrateLegacyDefaults()
    }

    let directory: URL?
    let quotaBytes: Int
    let totalBudgetBytes: Int
    let debounce: TimeInterval

    private final class OriginState {
        var areas: [String: JeffJSWebStorageArea]
        var lastUsed: Date
        var saveScheduled = false
        var dirty = false
        init(areas: [String: JeffJSWebStorageArea]) { self.areas = areas; lastUsed = Date() }
        var bytes: Int { areas.values.reduce(0) { $0 + $1.bytes } }
    }

    private let lock = NSLock()
    private var loaded: [String: OriginState] = [:]
    /// On-disk origins (directory name → file bytes, last use), scanned lazily.
    private var diskIndex: [String: (bytes: Int, lastUsed: Date)]?
    private let queue = DispatchQueue(label: "rn.webstorage.save", qos: .utility)
    private static let fileName = "localstorage.json"
    private static let legacyDirName = "_legacy"
    /// Loaded origins kept in memory once clean (most recently used first).
    #if os(watchOS)
    private static let keepLoaded = 2
    #else
    private static let keepLoaded = 6
    #endif

    init(directory: URL?, quotaBytes: Int, totalBudgetBytes: Int, debounce: TimeInterval = 0.5) {
        self.directory = directory
        self.quotaBytes = quotaBytes
        self.totalBudgetBytes = totalBudgetBytes
        self.debounce = debounce
    }

    // MARK: Paths

    /// `https://a reference site` → `https_en.a reference site_0` (WebKit's naming; 0 = the scheme's default port).
    /// Anything outside [A-Za-z0-9.-] is %-escaped.
    static func directoryName(for origin: String) -> String {
        var scheme = origin, rest = ""
        if let r = origin.range(of: "://") { scheme = String(origin[..<r.lowerBound]); rest = String(origin[r.upperBound...]) }
        var host = rest, port = "0"
        if let close = rest.lastIndex(of: "]") {
            host = String(rest[...close])
            let tail = rest[rest.index(after: close)...]
            if tail.hasPrefix(":") { port = String(tail.dropFirst()) }
        } else if let colon = rest.lastIndex(of: ":") {
            host = String(rest[..<colon]); port = String(rest[rest.index(after: colon)...])
        }
        func escape(_ s: String) -> String {
            var out = ""
            for u in s.utf8 {
                let c = Character(UnicodeScalar(u))
                if c.isASCII && (c.isLetter || c.isNumber || c == "." || c == "-") { out.append(c) }
                else { out += String(format: "%%%02X", u) }
            }
            return out
        }
        return "\(escape(scheme))_\(escape(host))_\(escape(port))"
    }

    private func file(for origin: String) -> URL? {
        directory?.appendingPathComponent(Self.directoryName(for: origin), isDirectory: true)
            .appendingPathComponent(Self.fileName)
    }

    // MARK: Load / save

    private static func decode(_ data: Data, quota: Int?) -> (origin: String?, areas: [String: JeffJSWebStorageArea])? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let areas = obj["areas"] as? [String: Any] else { return nil }
        var out: [String: JeffJSWebStorageArea] = [:]
        for (name, list) in areas {
            guard let list = list as? [[String]] else { continue }
            let pairs = list.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
            let area = JeffJSWebStorageArea(pairs: pairs, quota: quota)   // one quota per area (WebKit)
            if !area.isEmpty { out[name] = area }
        }
        return (obj["origin"] as? String, out)
    }

    private static func encode(origin: String, areas: [String: JeffJSWebStorageArea]) -> Data? {
        var obj: [String: Any] = ["v": 1, "origin": origin]
        var a: [String: Any] = [:]
        for (name, area) in areas where !area.isEmpty { a[name] = area.pairs.map { [$0.0, $0.1] } }
        obj["areas"] = a
        return try? JSONSerialization.data(withJSONObject: obj)
    }

    /// The origin's state, loaded on first use. Caller holds `lock`.
    private func stateLocked(_ origin: String) -> OriginState {
        if let s = loaded[origin] { s.lastUsed = Date(); return s }
        var areas: [String: JeffJSWebStorageArea] = [:]
        var source = "new"
        if let f = file(for: origin), let data = try? Data(contentsOf: f),
           let decoded = Self.decode(data, quota: quotaBytes > 0 ? quotaBytes : nil) {
            areas = decoded.areas
            source = "file \(data.count) B"
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: f.path)
            if diskIndex != nil { diskIndex?[Self.directoryName(for: origin)] = (data.count, Date()) }
        } else if let legacy = claimLegacyLocked(for: origin) {
            areas = legacy
            source = "legacy scope"
        }
        let s = OriginState(areas: areas)
        if source == "legacy scope" { s.dirty = true; scheduleSaveLocked(origin, s) }
        loaded[origin] = s
        if Self.debug { print("[WebStorage] load \(origin) (\(source), \(s.bytes) B)") }
        return s
    }

    /// Account for an origin's current localStorage area without migrating legacy data or touching another origin.
    func localStorageBytes(origin: String) throws -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        if let state = loaded[origin] { return UInt64(clamping: state.areas["local_storage"]?.bytes ?? 0) }
        guard let url = file(for: origin) else { return 0 }
        do {
            let data = try Data(contentsOf: url)
            guard let decoded = Self.decode(data, quota: quotaBytes > 0 ? quotaBytes : nil), decoded.origin == origin else { return 0 }
            return UInt64(clamping: decoded.areas["local_storage"]?.bytes ?? 0)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return 0 }
    }

    private func scheduleSaveLocked(_ origin: String, _ s: OriginState) {
        s.dirty = true
        guard !s.saveScheduled else { return }
        s.saveScheduled = true
        queue.asyncAfter(deadline: .now() + debounce) { [weak self] in self?.save(origin) }
    }

    private func save(_ origin: String) {
        lock.lock()
        guard let s = loaded[origin], s.dirty else { loaded[origin]?.saveScheduled = false; lock.unlock(); return }
        s.saveScheduled = false
        s.dirty = false
        let snapshot = s.areas
        lock.unlock()
        write(origin: origin, areas: snapshot)
        enforceBudget(keeping: origin)
        trimMemory()
    }

    private func write(origin: String, areas: [String: JeffJSWebStorageArea]) {
        guard let f = file(for: origin) else { return }
        let fm = FileManager.default
        let name = Self.directoryName(for: origin)
        if areas.values.allSatisfy({ $0.isEmpty }) {
            try? fm.removeItem(at: f.deletingLastPathComponent())
            lock.lock(); diskIndex?[name] = nil; lock.unlock()
            if Self.debug { print("[WebStorage] save \(origin) (empty, removed)") }
            return
        }
        guard let data = Self.encode(origin: origin, areas: areas) else { return }
        try? fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try data.write(to: f, options: .atomic) } catch {
            print("[WebStorage] save \(origin) failed: \(error.localizedDescription)")
            return
        }
        lock.lock(); diskIndex?[name] = (data.count, Date()); lock.unlock()
        if Self.debug { print("[WebStorage] save \(origin) \(data.count) B") }
    }

    /// Writes every pending origin now (tests; app backgrounding).
    func flush() {
        lock.lock()
        let pending = loaded.filter { $0.value.dirty }.map(\.key)
        lock.unlock()
        for o in pending { save(o) }
        queue.sync {}
    }

    // MARK: Budgets

    private func scanDiskLocked() -> [String: (bytes: Int, lastUsed: Date)] {
        if let diskIndex { return diskIndex }
        var index: [String: (bytes: Int, lastUsed: Date)] = [:]
        if let dir = directory,
           let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for e in entries where e.lastPathComponent != Self.legacyDirName {
                let f = e.appendingPathComponent(Self.fileName)
                guard let v = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
                index[e.lastPathComponent] = (v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)
            }
        }
        diskIndex = index
        return index
    }

    /// Evicts whole origins, least recently used first, until every origin on
    /// disk fits `totalBudgetBytes` (never `keeping`, the one just written).
    private func enforceBudget(keeping origin: String) {
        guard totalBudgetBytes > 0 else { return }
        lock.lock()
        var index = scanDiskLocked()
        for (o, s) in loaded {
            let n = Self.directoryName(for: o)
            if let e = index[n], s.lastUsed > e.lastUsed { index[n] = (e.bytes, s.lastUsed) }
        }
        var total = index.values.reduce(0) { $0 + $1.bytes }
        guard total > totalBudgetBytes else { lock.unlock(); return }
        let keep = Self.directoryName(for: origin)
        var victims: [(String, Int)] = []
        for (name, e) in index.sorted(by: { $0.value.lastUsed < $1.value.lastUsed }) where name != keep {
            guard total > totalBudgetBytes else { break }
            victims.append((name, e.bytes))
            total -= e.bytes
            diskIndex?[name] = nil
            if let o = loaded.first(where: { Self.directoryName(for: $0.key) == name })?.key { loaded[o] = nil }
        }
        lock.unlock()
        for (name, bytes) in victims {
            if let dir = directory { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name, isDirectory: true)) }
            print("[WebStorage] evict \(name) (\(bytes) B, total budget \(totalBudgetBytes) B)")
        }
    }

    /// Drops clean origins past the `keepLoaded` most recently used.
    private func trimMemory() {
        lock.lock(); defer { lock.unlock() }
        guard loaded.count > Self.keepLoaded else { return }
        let ordered = loaded.sorted { $0.value.lastUsed > $1.value.lastUsed }
        for (o, s) in ordered.dropFirst(Self.keepLoaded) where !s.dirty && !s.saveScheduled { loaded[o] = nil }
    }

    // MARK: JeffJSWebStorageStore

    func getItem(_ key: String, origin: String, area: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return stateLocked(origin).areas[area]?.value(for: key)
    }

    func setItem(_ value: String, forKey key: String, origin: String, area: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        let s = stateLocked(origin)
        var a = s.areas[area] ?? JeffJSWebStorageArea()
        let old = try a.set(key, value, quota: quotaBytes > 0 ? quotaBytes : nil)
        s.areas[area] = a
        if old != value { scheduleSaveLocked(origin, s) }
        return old
    }

    func removeItem(_ key: String, origin: String, area: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        let s = stateLocked(origin)
        guard var a = s.areas[area], let old = a.remove(key) else { return nil }
        s.areas[area] = a
        scheduleSaveLocked(origin, s)
        return old
    }

    func clear(origin: String, area: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let s = stateLocked(origin)
        guard var a = s.areas[area], a.removeAll() else { return false }
        s.areas[area] = a
        scheduleSaveLocked(origin, s)
        return true
    }

    func keys(origin: String, area: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return stateLocked(origin).areas[area]?.keys ?? []
    }

    func count(origin: String, area: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return stateLocked(origin).areas[area]?.count ?? 0
    }

    func key(at index: Int, origin: String, area: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return stateLocked(origin).areas[area]?.key(at: index)
    }

    /// Site-data hand-off (HydraSiteDataHandoff.swift): forgets clean loaded origins whose files were
    /// replaced (directory names) and the disk index, so the next read loads the imported file.
    func forgetLoaded(directoryNames names: [String]) {
        guard !names.isEmpty else { return }
        let set = Set(names)
        lock.lock()
        for (origin, state) in loaded where !state.dirty && set.contains(Self.directoryName(for: origin)) {
            loaded[origin] = nil
        }
        diskIndex = nil
        lock.unlock()
    }

    // MARK: Clear Website Data

    /// Every origin's storage, in memory and on disk (settings drawer "Clear
    /// Cookies & Website Data"), plus the in-memory sessionStorage areas.
    func removeAll() {
        lock.lock()
        loaded.removeAll()
        diskIndex = [:]
        lock.unlock()
        queue.sync {}
        if let directory { try? FileManager.default.removeItem(at: directory) }
        print("[WebStorage] cleared all origins")
    }

    // MARK: Legacy UserDefaults migration

    /// The pre-2026-10-01 scope of an origin: the last two host labels (`ScriptEngine.rootDomainScope`), "unknown"
    /// without a host.
    static func legacyScope(of origin: String) -> String {
        guard let url = URL(string: origin.hasSuffix("://") ? origin + "x" : origin),
              let host = url.host?.lowercased(), !host.isEmpty, !origin.hasPrefix("file:") else { return "unknown" }
        let parts = host.split(separator: ".").map(String.init)
        return parts.count >= 2 ? "\(parts[parts.count - 2]).\(parts[parts.count - 1])" : host
    }

    private var legacyDirectory: URL? { directory?.appendingPathComponent(Self.legacyDirName, isDirectory: true) }

    private func legacyFile(scope: String) -> URL? {
        legacyDirectory?.appendingPathComponent(Self.directoryName(for: scope) + ".json")
    }

    /// The first origin of a legacy scope to load takes over its items (then
    /// the legacy file is gone). Caller holds `lock`.
    private func claimLegacyLocked(for origin: String) -> [String: JeffJSWebStorageArea]? {
        guard let f = legacyFile(scope: Self.legacyScope(of: origin)),
              FileManager.default.fileExists(atPath: f.path) else { return nil }
        defer { try? FileManager.default.removeItem(at: f) }
        guard let data = try? Data(contentsOf: f),
              let decoded = Self.decode(data, quota: quotaBytes > 0 ? quotaBytes : nil),
              let local = decoded.areas["local_storage"], !local.isEmpty else { return nil }
        print("[WebStorage] \(origin) took over legacy scope \(Self.legacyScope(of: origin)) (\(local.count) items)")
        return ["local_storage": local]
    }

    /// Moves the old `<scope>.local_storage.<key>` UserDefaults entries into
    /// `HydraLocalStorage/_legacy/<scope>.json` and deletes every old page-data
    /// entry so the preferences plist shrinks. Dropped, not moved: sessionStorage
    /// (never outlives the session), the legacy `cookies` namespace (only read
    /// under `HYDRADOM_COOKIES_LEGACY=1`; cookies live in the site jars since
    /// 2026-09-28) and `chrome_storage_*` (Chrome-UA stubs only).
    @discardableResult
    func migrateLegacyDefaults(_ defaults: UserDefaults = .standard) -> (moved: Int, dropped: Int, bytes: Int) {
        let all = defaults.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? defaults.dictionaryRepresentation()
        var byScope: [String: [String: [(String, String)]]] = [:]
        var removed: [String] = []
        var moved = 0, dropped = 0, bytes = 0
        for (fullKey, value) in all where !fullKey.hasPrefix("render.") {
            var scope = "", area = "", key = ""
            if let r = fullKey.range(of: ".local_storage.") {
                scope = String(fullKey[..<r.lowerBound]); area = "local_storage"; key = String(fullKey[r.upperBound...])
            } else if fullKey.contains(".session_storage.") || fullKey.contains(".cookies.") || fullKey.contains(".chrome_storage_") {
                removed.append(fullKey); dropped += 1; continue
            } else {
                continue
            }
            removed.append(fullKey)
            guard !scope.isEmpty, let s = value as? String else { dropped += 1; continue }
            byScope[scope, default: [:]][area, default: []].append((key, s))
            moved += 1
            bytes += JeffJSWebStorageArea.cost(key) + JeffJSWebStorageArea.cost(s)
        }
        if let dir = legacyDirectory {
            let fm = FileManager.default
            if !byScope.isEmpty { try? fm.createDirectory(at: dir, withIntermediateDirectories: true) }
            for (scope, areas) in byScope {
                guard let f = legacyFile(scope: scope) else { continue }
                var merged: [String: JeffJSWebStorageArea] = [:]
                if let data = try? Data(contentsOf: f), let old = Self.decode(data, quota: nil) { merged = old.areas }
                for (name, pairs) in areas {
                    var a = merged[name] ?? JeffJSWebStorageArea()
                    for (k, v) in pairs.sorted(by: { $0.0 < $1.0 }) { _ = try? a.set(k, v, quota: nil) }
                    merged[name] = a
                }
                if let data = Self.encode(origin: scope, areas: merged) { try? data.write(to: f, options: .atomic) }
            }
            // Unclaimed legacy scopes go after 30 days.
            if let old = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) {
                let cutoff = Date().addingTimeInterval(-30 * 86400)
                for f in old where ((try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) < cutoff {
                    try? fm.removeItem(at: f)
                }
            }
        }
        for k in removed { defaults.removeObject(forKey: k) }
        if !removed.isEmpty {
            print("[WebStorage] migrated \(moved) UserDefaults entries (\(bytes) B) from \(byScope.count) scopes to HydraLocalStorage/_legacy, dropped \(dropped)")
        }
        return (moved, dropped, bytes)
    }
}

import Just

extension HydraWebStorage: JustWebStorageStore {}
