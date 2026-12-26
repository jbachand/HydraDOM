import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Parsed stylesheet cache (perf fix: stylesheet cache)
//
// Before: the same sheet text was parsed again by every caller that needed it — the render-blocking loader, the
// `<style>` re-extraction after any inline-style change, `@import`s shared by several sheets, nested browsing contexts,
// a reload / back navigation of the same page (a reference site `main.css` ×2–4, a product site `gallery.css` ×2,
// 70–340 ms per parse).
//
// Now `CSSParser.parse` answers from this cache when it has seen the *same
// bytes* for the same sheet URL in the same parse mode. A parsed `CSSStyleSheet`
// is an immutable value (copy-on-write arrays), so every caller shares one.
// The key is the decoded text itself (charset differences are already in it),
// the sheet URL (relative `url()`s are absolutised against it) and the quirks
// mode (quirky declarations are kept or dropped at parse time); the `media` of a
// `<link>`/`@import` is applied by the cascade, not the parser, so it is not
// part of the key. HTTP caching decides whether the bytes are refetched; when
// they come back identical they are not re-parsed.
//
// Thread-safe (stylesheets are parsed off the main thread): one lock around the
// table, and a parse already running for a key is waited for, not repeated.
// Bounded LRU (entries + source bytes); cleared on a memory warning and by
// "clear all caches". `HYDRADOM_CSS_PARSE_CACHE=0` bypasses it (A/B).
nonisolated final class CSSParsedSheetCache: @unchecked Sendable {
    static let shared = CSSParsedSheetCache()

    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_CSS_PARSE_CACHE"] != "0"

    struct Key: Hashable, Sendable {
        let text: String
        let sourceURL: String
        let quirks: Bool
    }

    /// One parse: the sheet plus the side effects to replay on every use
    /// (`@property` registrations; `@font-face`/`@keyframes` travel on the sheet).
    struct Entry: Sendable {
        let sheet: CSSStyleSheet
        let propertyRegistrations: [CSSRegisteredProperty]
    }

    private struct Slot {
        var entry: Entry
        var lastUse: UInt64
        let cost: Int
    }

    private let condition = NSCondition()
    private var slots: [Key: Slot] = [:]
    private var inFlight: Set<Key> = []
    private var clock: UInt64 = 0
    private var totalCost = 0
    /// perf fix (keyed refresh on the frame clock): 512, was 64 — a CSS-in-JS page has more `<style>` blocks than that
    /// (a media site: 126), and every re-extraction then re-parsed most of them; `maxCost` still bounds it.
    private let maxEntries = 512
    /// UTF-8 bytes of source text. Parsed sheets are several times their source; the watch (300 MB process limit) keeps
    /// 1.5 MB — about the current page's sheets — instead of 6 MB of earlier pages' too. `HYDRADOM_CSS_PARSE_CACHE_KB`
    /// overrides.
    private let maxCost: Int = {
        if let kb = ProcessInfo.processInfo.environment["HYDRADOM_CSS_PARSE_CACHE_KB"].flatMap(Int.init) { return kb * 1024 }
        #if os(watchOS)
        return 1536 * 1024
        #else
        return 6 * 1024 * 1024
        #endif
    }()

    private init() {
        #if canImport(UIKit) && !os(watchOS)
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil, queue: nil) { [weak self] _ in
            self?.removeAll()
        }
        #endif
    }

    /// The cached parse for `key`, or `parse()`'s result (stored). Concurrent
    /// callers for the same key wait for the first one's parse.
    func entry(for key: Key, parse: () -> Entry) -> Entry {
        guard Self.enabled else { return parse() }
        condition.lock()
        while true {
            if var slot = slots[key] {
                clock += 1
                slot.lastUse = clock
                slots[key] = slot
                condition.unlock()
                if PerfTrace.enabled { PerfTrace.count("css.parser.cacheHit", ms: 0) }
                return slot.entry
            }
            if !inFlight.contains(key) { break }
            condition.wait()
        }
        inFlight.insert(key)
        condition.unlock()

        let start = PerfTrace.enabled ? CFAbsoluteTimeGetCurrent() : 0
        let entry = parse()
        if PerfTrace.enabled { PerfTrace.count("css.parser.parseMiss", ms: (CFAbsoluteTimeGetCurrent() - start) * 1000) }

        condition.lock()
        inFlight.remove(key)
        let cost = key.text.utf8.count
        if cost <= maxCost / 2 {
            clock += 1
            if let old = slots[key] { totalCost -= old.cost }
            slots[key] = Slot(entry: entry, lastUse: clock, cost: cost)
            totalCost += cost
            evictIfNeeded()
        }
        condition.broadcast()
        condition.unlock()
        return entry
    }

    /// Least recently used first, until both bounds hold. Caller holds the lock.
    private func evictIfNeeded() {
        guard slots.count > maxEntries || totalCost > maxCost else { return }
        let ordered = slots.sorted { $0.value.lastUse < $1.value.lastUse }
        for (key, slot) in ordered {
            guard slots.count > maxEntries || totalCost > maxCost else { break }
            slots[key] = nil
            totalCost -= slot.cost
        }
    }

    func removeAll() {
        condition.lock()
        slots.removeAll()
        totalCost = 0
        condition.unlock()
    }

    /// `entries=… sourceKB=…` for the PerfTrace summary.
    var perfDescription: String {
        condition.lock(); defer { condition.unlock() }
        return "entries=\(slots.count) sourceKB=\(totalCost / 1024)"
    }
}
