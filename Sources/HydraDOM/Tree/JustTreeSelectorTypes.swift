// JustTreeSelectorTypes.swift — the selector matcher's non-node types for `HYDRADOM_JUST_TREE` builds, where
// JeffJS's DOMNode+SelectorCache.swift is not in the package. Copied verbatim (lines 51-172) from
// Vendor/JeffJS/Sources/JeffJS/DOM/DOMNode+SelectorCache.swift; keep them in step.

import Foundation

/// A 512-bit Bloom filter of identifier hashes (tag names, ids, classes and
/// primary language subtags), two bits per key. "May contain" can be a false
/// positive, never a false negative, so it only ever *rejects* selectors.
nonisolated public struct DOMAncestorFilter: Sendable, Equatable {
    var bits = SIMD8<UInt64>(repeating: 0)

    public init() {}

    @inline(__always)
    mutating func insert(_ hash: UInt32) {
        let a = Int(hash & 511), b = Int((hash >> 9) & 511)
        bits[a >> 6] |= 1 << UInt64(a & 63)
        bits[b >> 6] |= 1 << UInt64(b & 63)
    }

    @inline(__always)
    func mayContain(_ hash: UInt32) -> Bool {
        let a = Int(hash & 511), b = Int((hash >> 9) & 511)
        return bits[a >> 6] & (1 << UInt64(a & 63)) != 0
            && bits[b >> 6] & (1 << UInt64(b & 63)) != 0
    }
}

/// Identifier hashes shared by the filter's two sides (the element and the
/// selector): FNV-1a over the UTF-8 bytes, salted by kind, then an avalanche
/// so both 9-bit slices are well mixed.
nonisolated enum DOMSelectorKeyHash {
    static let tagKind: UInt8 = 0x74      // "t"
    static let idKind: UInt8 = 0x69       // "i"
    static let classKind: UInt8 = 0x63    // "c"
    static let langKind: UInt8 = 0x6C     // "l"
    static let attributeKind: UInt8 = 0x61  // "a" (query ancestor chains only)

    /// Hash of an attribute name, ASCII-lowercased: a selector's `[Name]` is
    /// looked up lowercased, and the element side hashes every stored key the
    /// same way, so the two sides agree for HTML and for case-preserved
    /// foreign-content names alike (their lowercase alias is also a key).
    @inline(__always)
    static func attributeNameHash(_ name: String) -> UInt32 {
        var h: UInt32 = (2_166_136_261 ^ UInt32(attributeKind)) &* 16_777_619
        for byte in name.utf8 {
            if byte >= 0x80 { return hash(attributeKind, name.lowercased()) }
            let lowered = (byte >= 0x41 && byte <= 0x5A) ? byte | 0x20 : byte
            h = (h ^ UInt32(lowered)) &* 16_777_619
        }
        h ^= h >> 16
        h &*= 0x85EB_CA6B
        h ^= h >> 13
        h &*= 0xC2B2_AE35
        h ^= h >> 16
        return h
    }

    @inline(__always)
    static func hash<S: StringProtocol>(_ kind: UInt8, _ string: S) -> UInt32 {
        var h: UInt32 = (2_166_136_261 ^ UInt32(kind)) &* 16_777_619
        for byte in string.utf8 { h = (h ^ UInt32(byte)) &* 16_777_619 }
        h ^= h >> 16
        h &*= 0x85EB_CA6B
        h ^= h >> 13
        h &*= 0xC2B2_AE35
        h ^= h >> 16
        return h
    }

    /// The primary subtag of a (lowercased) language tag or range.
    @inline(__always)
    static func primarySubtag(_ tag: String) -> Substring {
        if let dash = tag.firstIndex(of: "-") { return tag[..<dash] }
        return tag[...]
    }
}

/// Interned lowercased language tags, so a node caches its language as an
/// integer.
/// IDs 0 and 1 are reserved: no language, and "unknown" (`lang=""`).
nonisolated final class DOMLanguageTable: @unchecked Sendable {
    static let shared = DOMLanguageTable()

    static let none: UInt32 = 0
    static let unknown: UInt32 = 1
    /// The table is full: resolve the language without the cache.
    static let uncached: UInt32 = .max

    private let lock = NSLock()
    private var ids: [String: UInt32] = [:]
    private let capacity = 1 << 14
    /// Written once per slot, under the lock, before its ID is handed out;
    /// read without the lock afterwards (a reader got the ID through the
    /// lock, or through a node's lock taken after this one was released).
    private let tags: UnsafeMutablePointer<String>
    private let primaryHashes: UnsafeMutablePointer<UInt32>
    private var count: UInt32 = 2

    private init() {
        tags = .allocate(capacity: capacity)
        primaryHashes = .allocate(capacity: capacity)
        tags.initialize(to: "")
        (tags + 1).initialize(to: "")
        primaryHashes[0] = 0
        primaryHashes[1] = 0
    }

    func id(forLowercased tag: String) -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        if let existing = ids[tag] { return existing }
        guard Int(count) < capacity else { return Self.uncached }
        let id = count
        (tags + Int(id)).initialize(to: tag)
        primaryHashes[Int(id)] = DOMSelectorKeyHash.hash(DOMSelectorKeyHash.langKind,
                                                         DOMSelectorKeyHash.primarySubtag(tag))
        count += 1
        ids[tag] = id
        return id
    }

    /// The lowercased tag of a real language ID (>= 2, not `uncached`).
    @inline(__always) func tag(_ id: UInt32) -> String { tags[Int(id)] }
    @inline(__always) func primaryHash(_ id: UInt32) -> UInt32 { primaryHashes[Int(id)] }
}
