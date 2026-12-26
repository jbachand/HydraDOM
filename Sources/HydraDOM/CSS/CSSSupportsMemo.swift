import Foundation

// MARK: - `@supports` memo (perf fix: @supports memo)
//
// Before: every `@supports` prelude was evaluated where it stood, and a `(property: value)` test with no grammar in
// `CSSValueParser` decided validity by applying the declaration, a garbage value and nothing to three fresh
// `ResolvedStyle`s and comparing their `String(describing:)` (~5–10 ms each on the simulator), for every rule. a
// reference site's `main.css` has ~210 `@supports` rules over 4 distinct `mask-image` conditions: 551 of 658 ms of its
// parse (84 %).
//
// Whether this engine supports a condition does not depend on the page, so the
// answers are memoised: condition text → Bool, (property, value) → Bool, the
// garbage probe per property and the empty probe once. A probe is still a full
// reflection walk of `ResolvedStyle` (~10 ms on the simulator), so the Bool
// answers are also persisted (`Caches/rn-supports-memo.plist`, stamped with the
// executable's size + modification date: any new build starts empty) — a
// later launch evaluates no condition it has seen before. (Since the perf fix
// "value grammars replace the @supports reflection probe" every property has a
// grammar — `Style/CSSPropertyGrammar*.swift` — and a new condition costs
// microseconds; the probe is only a fallback, logged by `HYDRADOM_SUPPORTS_DEBUG=1`.) Lock-protected
// (sheets parse off the main thread); bounded. `HYDRADOM_SUPPORTS_MEMO=0` bypasses it.
nonisolated final class SupportsMemo: @unchecked Sendable {
    static let shared = SupportsMemo()

    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_SUPPORTS_MEMO"] != "0"

    private let lock = NSLock()
    private var conditions: [String: Bool] = [:]
    private var declarations: [String: Bool] = [:]
    private var garbageProbes: [String: String] = [:]
    private var emptyProbe: String?
    private let maxEntries = 4096
    private var loaded = false
    private var saveScheduled = false

    // MARK: Persistence

    private static let fileURL: URL? = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("rn-supports-memo.plist")

    /// The running binary's identity: answers from another build are not reused.
    private static let buildStamp: String = {
        guard let url = Bundle.main.executableURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "" }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let date = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)|\(date)"
    }()

    /// Loads the persisted answers once. Caller holds the lock.
    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let url = Self.fileURL, !Self.buildStamp.isEmpty,
              let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["build"] as? String == Self.buildStamp else { return }
        if let c = plist["conditions"] as? [String: Bool] { conditions.merge(c) { a, _ in a } }
        if let d = plist["declarations"] as? [String: Bool] { declarations.merge(d) { a, _ in a } }
    }

    /// Writes the answers a little later (coalesced). Caller holds the lock.
    private func scheduleSave() {
        guard !saveScheduled, let url = Self.fileURL, !Self.buildStamp.isEmpty else { return }
        saveScheduled = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [self] in
            lock.lock()
            saveScheduled = false
            let plist: [String: Any] = ["build": Self.buildStamp, "conditions": conditions, "declarations": declarations]
            lock.unlock()
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// Memoised `@supports` condition (text already trimmed).
    func condition(_ text: String, evaluate: () -> Bool) -> Bool {
        guard Self.enabled else { return evaluate() }
        lock.lock()
        loadIfNeeded()
        if let hit = conditions[text] { lock.unlock(); return hit }
        lock.unlock()
        // Evaluated outside the lock: a condition's terms re-enter this memo.
        let value = evaluate()
        lock.lock()
        if conditions.count >= maxEntries { conditions.removeAll(keepingCapacity: true) }
        conditions[text] = value
        scheduleSave()
        lock.unlock()
        return value
    }

    /// Memoised `(property: value)` support.
    func declaration(property: String, value: String, evaluate: () -> Bool) -> Bool {
        guard Self.enabled else { return evaluate() }
        let key = property + "\u{1}" + value
        lock.lock()
        loadIfNeeded()
        if let hit = declarations[key] { lock.unlock(); return hit }
        lock.unlock()
        let result = evaluate()
        lock.lock()
        if declarations.count >= maxEntries { declarations.removeAll(keepingCapacity: true) }
        declarations[key] = result
        scheduleSave()
        lock.unlock()
        return result
    }

    /// The serialised style of `property: <garbage>` (per property).
    func garbageProbe(property: String, compute: () -> String) -> String {
        guard Self.enabled else { return compute() }
        lock.lock()
        if let hit = garbageProbes[property] { lock.unlock(); return hit }
        lock.unlock()
        let value = compute()
        lock.lock()
        garbageProbes[property] = value
        lock.unlock()
        return value
    }

    /// The serialised initial style (no declaration applied).
    func initialProbe(compute: () -> String) -> String {
        guard Self.enabled else { return compute() }
        lock.lock()
        if let hit = emptyProbe { lock.unlock(); return hit }
        lock.unlock()
        let value = compute()
        lock.lock()
        emptyProbe = value
        lock.unlock()
        return value
    }
}
