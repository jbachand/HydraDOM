// BlobURLStore.swift
// File API §8.3 "the blob URL store": `URL.createObjectURL(blob)` registers the blob's bytes
// under `blob:<serialized origin>/<uuid>` (§8.3.1 "generate a new blob URL"), `revokeObjectURL`
// removes the entry, and fetching a `blob:` URL (§8.3.3 "resolve a blob URL"; the fragment is
// ignored) returns those bytes with the blob's `type` — or a network error once revoked.
//
// JeffJS and JavaScriptCore register URLs through the app bridge. Just's page host owns a group of
// entries and resolves its module and fetch requests against this store. Other documents' entries
// stay available when a page is torn down or a JeffJS back/forward cache snapshot is restored.

import Foundation

nonisolated enum BlobURLStore {

    struct Entry {
        let bytes: Data
        let type: String
        let owner: UUID?

        init(bytes: Data, type: String, owner: UUID? = nil) {
            self.bytes = bytes
            self.type = type
            self.owner = owner
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [String: Entry] = [:]

    /// HTML §7.1.1 "serialization of an origin": `scheme://host[:port]` for tuple origins,
    /// "null" for opaque ones (`file:`, `about:`, `data:`), which WebKit prints as `blob:null/…`.
    static func serializedOrigin(of url: URL?) -> String {
        guard let url, let scheme = url.scheme?.lowercased(), ["http", "https", "ws", "wss", "ftp"].contains(scheme),
              let host = url.host, !host.isEmpty else { return "null" }
        let defaultPort: Int? = (scheme == "http" || scheme == "ws") ? 80 : (scheme == "https" || scheme == "wss") ? 443 : 21
        if let port = url.port, port != defaultPort { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    static func create(bytes: Data, type: String, documentURL: URL?, owner: UUID? = nil) -> String {
        let url = "blob:\(serializedOrigin(of: documentURL))/\(UUID().uuidString.lowercased())"
        lock.lock(); defer { lock.unlock() }
        entries[url] = Entry(bytes: bytes, type: type, owner: owner)
        return url
    }

    static func revoke(_ url: String) {
        lock.lock(); defer { lock.unlock() }
        entries.removeValue(forKey: url)
    }

    /// The entry for a `blob:` URL, fragment ignored; nil when unknown or revoked.
    static func resolve(_ url: URL) -> Entry? {
        guard url.scheme?.lowercased() == "blob" else { return nil }
        var key = url.absoluteString
        if let hash = key.firstIndex(of: "#") { key = String(key[..<hash]) }
        lock.lock(); defer { lock.unlock() }
        return entries[key]
    }

    /// A new document starts with an empty store (blob URLs die with their document).
    static func reset(owner: UUID? = nil) {
        lock.lock(); defer { lock.unlock() }
        entries = entries.filter { $0.value.owner != owner }
    }

    /// Back/forward cache: a frozen document keeps its blob URLs (BackForwardCache.swift).
    struct Snapshot { fileprivate let entries: [String: Entry] }
    static func exportState() -> Snapshot { lock.lock(); defer { lock.unlock() }; return Snapshot(entries: entries.filter { $0.value.owner == nil }) }
    static func importState(_ s: Snapshot) {
        lock.lock(); defer { lock.unlock() }
        entries.merge(s.entries) { _, new in new }
    }
}
