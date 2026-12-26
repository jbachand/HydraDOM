//
//  HydraPageStorage.swift
//
//  One browser session's web storage for Just pages (moved out of BrowserNavigationSession.swift so the
//  watch target, which has no browser session view, compiles it too).
//

import Foundation

import Just

/// Owned by one browser session, including documents kept in its back-forward cache.
nonisolated final class HydraPageStorage: Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static let sessions = NSHashTable<JustMemoryWebStorage>.weakObjects()
    static let databases: JustFileIndexedDB? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first.map {
        JustFileIndexedDB(directory: $0.appendingPathComponent("HydraDOM/IndexedDB", isDirectory: true))
    }
    let host: JustWebStorageHost

    init() {
        let session = JustMemoryWebStorage()
        host = JustWebStorageHost(store: HydraWebStorage.shared, sessionStore: session)
        Self.lock.lock(); Self.sessions.add(session); Self.lock.unlock()
    }

    func estimateStorage(origin: String) throws -> JustStorageEstimate {
        let local = try HydraWebStorage.shared.localStorageBytes(origin: origin)
        let localLimit = HydraWebStorage.shared.quotaBytes
        if let databases = Self.databases {
            return JustStorageEstimate(usage: local + (try databases.bytes(origin: origin)))
        }
        return JustStorageEstimate(usage: local, quota: localLimit > 0 ? UInt64(localLimit) : nil)
    }

    static func clearWebsiteData() {
        lock.lock(); let live = sessions.allObjects; lock.unlock()
        for session in live { session.removeAll() }
        do { try databases?.removeAllDatabases() }
        catch { print("[Just] clearing IndexedDB failed: \(error)") }
    }
}
