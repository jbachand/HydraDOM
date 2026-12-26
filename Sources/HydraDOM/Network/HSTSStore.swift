import Foundation

// MARK: - HTTP Strict Transport Security (RFC 6797) — HSTS fix, 2026-09-30
//
// A host that sent `Strict-Transport-Security` over https (or is on the preload list)
// is only ever contacted over https: every `http://` URL for it — a navigation (typed,
// link, `location`), a subresource, a redirect target, a JSC `fetch()` — is rewritten to
// `https://` before the request is made (§8.3: port 80 → the default https port, other
// explicit ports kept), as Safari does. Known-host entries are per host (§8.1): `max-age`
// (0 deletes the entry), `includeSubDomains`; only the first header of a secure response
// from a non-IP host counts (§8.1, §8.1.1), plain-http responses are ignored (§8.1).
// Persisted to `Library/Cookies/HydraHSTS.json` (debounced, expired entries dropped).
//
// The preload seed is the browsers' all-HTTPS top-level domains; every other host is learned from its own header on the
// first https response.
//
// `HYDRADOM_HSTS=0`: no upgrades, nothing recorded (A/B). `HYDRADOM_NET_DEBUG=1` prints `[HSTS] …`.
nonisolated enum HSTSStore {
    static let disabled = ProcessInfo.processInfo.environment["HYDRADOM_HSTS"] == "0"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_NET_DEBUG"] == "1"
        || ProcessInfo.processInfo.environment["HYDRADOM_HSTS_DEBUG"] == "1"

    struct Entry: Codable, Equatable {
        var expiry: TimeInterval      // since 1970
        var includeSubDomains: Bool
    }

    /// host → includeSubDomains (preload list, mode force-https).
    static let preload: [String: Bool] = [
        // whole top-level domains that are HTTPS-only
        "google": true, "day": true, "dev": true, "app": true, "page": true, "new": true, "foo": true,
    ]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded = false
    nonisolated(unsafe) private static var entries: [String: Entry] = [:]
    nonisolated(unsafe) private static var saveScheduled = false

    static var file: URL? {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Cookies/HydraHSTS.json")
    }

    private static func loadIfNeeded() {   // under lock
        guard !loaded else { return }
        loaded = true
        guard let f = file, let data = try? Data(contentsOf: f),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else { return }
        let now = Date().timeIntervalSince1970
        entries = decoded.filter { $0.value.expiry > now }
    }

    /// Is `host` a known HSTS host (§8.2: a congruent match, or a superdomain match whose
    /// entry has includeSubDomains)?
    static func isKnownHost(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty, !isIPLiteral(host) else { return false }
        let now = Date().timeIntervalSince1970
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        var labels = host.split(separator: ".")
        var first = true
        while !labels.isEmpty {
            let candidate = labels.joined(separator: ".")
            if let e = entries[candidate], e.expiry > now, first || e.includeSubDomains { return true }
            if let sub = preload[candidate], first || sub { return true }
            first = false
            labels.removeFirst()
        }
        return false
    }

    /// `url` with `https` if it is `http` to a known HSTS host (§8.3), else `url`.
    static func upgrade(_ url: URL) -> URL {
        guard !disabled, url.scheme?.lowercased() == "http", let host = url.host, isKnownHost(host),
              var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        c.scheme = "https"
        if c.port == 80 { c.port = nil }
        guard let upgraded = c.url else { return url }
        if debug { print("[HSTS] upgrade \(url.absoluteString) -> \(upgraded.absoluteString)") }
        return upgraded
    }

    /// Records the `Strict-Transport-Security` header of a response received over https.
    static func noteResponse(_ response: URLResponse?) {
        guard !disabled, let http = response as? HTTPURLResponse, let url = http.url,
              url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), !isIPLiteral(host),
              let header = http.value(forHTTPHeaderField: "Strict-Transport-Security") else { return }
        guard let (maxAge, includeSub) = parse(header) else { return }
        lock.lock()
        loadIfNeeded()
        let old = entries[host]
        if maxAge == 0 {
            entries[host] = nil
        } else {
            entries[host] = Entry(expiry: Date().timeIntervalSince1970 + maxAge, includeSubDomains: includeSub)
        }
        // Re-stamping the same policy every response is not worth a disk write unless the
        // entry is new/changed or its expiry moved by more than a day.
        let changed = old?.includeSubDomains != entries[host]?.includeSubDomains
            || abs((old?.expiry ?? 0) - (entries[host]?.expiry ?? 0)) > 86_400
        lock.unlock()
        if changed {
            if debug { print("[HSTS] store \(host) max-age=\(Int(maxAge)) includeSubDomains=\(includeSub)") }
            scheduleSave()
        }
    }

    /// RFC 6797 §6.1 grammar: directives separated by `;`, names case-insensitive, values
    /// token or quoted-string; `max-age` is required and every directive may appear once.
    static func parse(_ header: String) -> (maxAge: TimeInterval, includeSubDomains: Bool)? {
        var maxAge: TimeInterval?
        var includeSub = false
        var seen = Set<String>()
        for raw in header.split(separator: ";", omittingEmptySubsequences: true) {
            let part = raw.trimmingCharacters(in: .whitespaces)
            if part.isEmpty { continue }
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            let name = kv[0].lowercased()
            if seen.contains(name) { return nil }   // §6.1: a repeated directive invalidates the header
            seen.insert(name)
            switch name {
            case "max-age":
                guard kv.count == 2 else { return nil }
                var v = kv[1]
                if v.hasPrefix("\""), v.hasSuffix("\""), v.count >= 2 { v = String(v.dropFirst().dropLast()) }
                guard !v.isEmpty, v.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
                maxAge = TimeInterval(v) ?? TimeInterval(Int32.max)
            case "includesubdomains":
                if kv.count == 2 { return nil }
                includeSub = true
            default:
                continue   // unknown directives (preload, …) are ignored
            }
        }
        guard let m = maxAge else { return nil }
        return (m, includeSub)
    }

    private static func isIPLiteral(_ host: String) -> Bool {
        if host.contains(":") { return true }
        let parts = host.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }

    private static func scheduleSave() {
        lock.lock()
        if saveScheduled { lock.unlock(); return }
        saveScheduled = true
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            lock.lock()
            saveScheduled = false
            let now = Date().timeIntervalSince1970
            let snapshot = entries.filter { $0.value.expiry > now }
            lock.unlock()
            guard let f = file, let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: f, options: .atomic)
        }
    }

    /// Forget every dynamic entry (tests / "clear website data").
    static func removeAll() {
        lock.lock(); entries.removeAll(); loaded = true; lock.unlock()
        if let f = file { try? FileManager.default.removeItem(at: f) }
    }
}
