// JustTreeNode+Selector.swift — the members the selector matcher (Engine/CSSSelector.swift) reads beyond the node
// interface (DOM/HNodeProbe+selector.swift), on the Just tree.
//
// CACHE: what DOMNode's `refreshSelectorCacheSlow` / `computeSelectorCache` keep per node (the inclusive ancestor
// Bloom filter and the interned language) is kept per tree in `JustTreeReadCache`, the tree's
// `embedderStorage`, one entry per arena slot stamped with (node raw id, `HNode.selectorEpoch`). Every read and fill
// runs inside `tree.withLock`, so it is serialized with the tree's writes (which move the epoch) and with the other
// readers (cascade, build and layout workers). A stale entry is recomputed from the nearest fresh ancestor down, so
// a cascade over n elements costs O(n) instead of O(n x depth) per rule. `HYDRADOM_JUSTTREE_SELECTOR_CACHE_LEGACY=1` =
// the old uncached parent walk on every call.

import Foundation
import Just

nonisolated extension HNode {

    /// The element's own `lang` (else `xml:lang`) value, if it declares one (DOMNode's `declaredLanguage`).
    private func declaredLanguage(_ id: JustLiveID) -> String? {
        guard tree.nodeType(id) == .element else { return nil }
        return tree.attribute(id, "lang") ?? tree.attribute(id, "xml:lang")
    }

    /// The inherited `lang` resolved without a cache (lowercased; "" = explicitly unknown; nil = none declared).
    func uncachedLanguage() -> String? {
        tree.withLock {
            var cur: JustLiveID? = lid
            while let c = cur {
                if let v = declaredLanguage(c) { return v.lowercased() }
                cur = tree.linkedParent(c)
            }
            return nil
        }
    }

    /// The node's interned language id (`DOMLanguageTable.none` / `.unknown` / `.uncached` or a table id). `epoch` is
    /// accepted for the interface; nothing is cached against it yet.
    func selectorLanguageID(_ epoch: UInt64) -> UInt32 {
        if !JustTreeReadCache.legacy {
            return tree.withLock { JustTreeReadCache.of(tree).entry(lid, tree: tree).languageID }
        }
        switch uncachedLanguage() {
        case nil: return DOMLanguageTable.none
        case ""?: return DOMLanguageTable.unknown
        case let tag?: return DOMLanguageTable.shared.id(forLowercased: tag)
        }
    }

    /// Bloom filter of every element ancestor's tag / id / class / primary-language identifiers (not the node's own).
    func ancestorFilterForMatching() -> DOMAncestorFilter {
        if !JustTreeReadCache.legacy {
            return tree.withLock {
                let cache = JustTreeReadCache.of(tree)
                // The matcher asks once per candidate rule: the element being styled repeats, so the last answer
                // is kept (stamped like the entries; `HYDRADOM_JUSTTREE_FILTER_MEMO_LEGACY=1` = look it up every time).
                let epoch = HNode.selectorEpoch
                if !JustTreeReadCache.filterMemoLegacy, cache.memoRaw == lid.raw, cache.memoEpoch == epoch {
                    return cache.memoFilter
                }
                let filter: DOMAncestorFilter
                if let p = tree.linkedParent(lid) { filter = cache.entry(p, tree: tree).inclusiveFilter }
                else { filter = DOMAncestorFilter() }
                cache.memoRaw = lid.raw; cache.memoEpoch = epoch; cache.memoFilter = filter
                return filter
            }
        }
        return tree.withLock {
            // Ancestors, nearest first (explicit loop: depth never becomes stack).
            var chain: [JustLiveID] = []
            var cur = tree.linkedParent(lid)
            while let c = cur { chain.append(c); cur = tree.linkedParent(c) }
            var filter = DOMAncestorFilter()
            var languageID = DOMLanguageTable.none
            var language: String?
            for node in chain.reversed() {
                guard tree.nodeType(node) == .element else { continue }
                let n = HNode(tree: tree, id: node)
                if let declared = declaredLanguage(node) {
                    let lower = declared.lowercased()
                    language = lower
                    languageID = lower.isEmpty ? DOMLanguageTable.unknown : DOMLanguageTable.shared.id(forLowercased: lower)
                }
                if let tag = n.lowercasedTagName {
                    filter.insert(DOMSelectorKeyHash.hash(DOMSelectorKeyHash.tagKind, tag))
                }
                if let id = n.idAttribute {
                    filter.insert(DOMSelectorKeyHash.hash(DOMSelectorKeyHash.idKind, id))
                }
                for cls in n.classNames {
                    filter.insert(DOMSelectorKeyHash.hash(DOMSelectorKeyHash.classKind, cls))
                }
                if languageID >= 2 && languageID != DOMLanguageTable.uncached {
                    filter.insert(DOMLanguageTable.shared.primaryHash(languageID))
                } else if languageID == DOMLanguageTable.uncached, let language, !language.isEmpty {
                    filter.insert(DOMSelectorKeyHash.hash(DOMSelectorKeyHash.langKind,
                                                          DOMSelectorKeyHash.primarySubtag(language)))
                }
            }
            return filter
        }
    }
}
/// Per-tree read caches (see CACHE; also `HNode.attributes`, JustTreeNode.swift). Only touched under the tree's lock.
nonisolated final class JustTreeReadCache {
    struct Entry {
        var raw: UInt64 = 0
        var epoch: UInt64 = 0
        var languageID: UInt32 = DOMLanguageTable.none
        /// The ancestors' identifiers plus the node's own.
        var inclusiveFilter = DOMAncestorFilter()
    }

    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_SELECTOR_CACHE_LEGACY"] == "1"
        HydraConsole.banner(on, "[JustTree] selector cache \(on ? "off (HYDRADOM_JUSTTREE_SELECTOR_CACHE_LEGACY=1: uncached parent walks)" : "on")")
        return on
    }()

    /// Indexed by the arena slot (`JustLiveID.index`). Only touched under the tree's lock, which also serializes
    /// every access: no dynamic exclusivity check (`@exclusivity(unchecked)`, here and below).
    @exclusivity(unchecked) private var entries: [Entry] = []

    /// `ancestorFilterForMatching`'s last answer: the node (raw id), the epoch, the filter.
    @exclusivity(unchecked) var memoRaw: UInt64 = 0
    @exclusivity(unchecked) var memoEpoch: UInt64 = 0
    @exclusivity(unchecked) var memoFilter = DOMAncestorFilter()
    static let filterMemoLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_FILTER_MEMO_LEGACY"] == "1"
        if on { print("[JustTree] ancestor filter memo off (HYDRADOM_JUSTTREE_FILTER_MEMO_LEGACY=1)") }
        return on
    }()

    // MARK: attribute dictionaries (`HNode.attributes`), valid for one tree attribute version

    static let attributesLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_ATTR_CACHE_LEGACY"] == "1"
        HydraConsole.banner(on, "[JustTree] attribute dictionary cache \(on ? "off (HYDRADOM_JUSTTREE_ATTR_CACHE_LEGACY=1)" : "on")")
        return on
    }()
    @exclusivity(unchecked) private var attributeVersion: UInt64 = 0
    @exclusivity(unchecked) private var attributeDicts: [UInt64: [String: String]] = [:]

    /// `HYDRADOM_JUSTTREE_ATTR_VERSION_LEGACY=1`: the dictionaries are dropped on every tree write (`version`), not only
    /// on attribute writes (`attributeVersion`).
    static let attrVersionLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_ATTR_VERSION_LEGACY"] == "1"
        HydraConsole.banner(on, "[JustTree] attribute dictionaries valid per \(on ? "tree version (HYDRADOM_JUSTTREE_ATTR_VERSION_LEGACY=1)" : "attribute version")")
        return on
    }()

    /// The node's `attributes` dictionary as of the tree's current attribute version, built by `make` on a miss.
    /// Call under the lock (the tree's writes move the version under it, so the version read here matches the
    /// tree being read). Keyed by the node's raw id: a reused slot has a new generation, so it never hits; dead
    /// nodes' entries go when the dictionary outgrows the live nodes.
    func attributes(_ id: JustLiveID, tree: JustLiveTree, make: () -> [String: String]) -> [String: String] {
        let v = JustTreeReadCache.attrVersionLegacy ? tree.version : tree.attributeVersion
        if v != attributeVersion { attributeDicts.removeAll(keepingCapacity: true); attributeVersion = v }
        if let hit = attributeDicts[id.raw] { return hit }
        if attributeDicts.count > 2 * tree.liveNodeCount + 64 { attributeDicts.removeAll(keepingCapacity: true) }
        let d = make()
        attributeDicts[id.raw] = d
        return d
    }

    // MARK: child arrays (`HNode.children`), valid for one selector epoch (tree writes and synthetic links move it)

    static let childCacheLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_CHILD_CACHE_LEGACY"] == "1"
        HydraConsole.banner(on, "[JustTree] children arrays \(on ? "built per call (HYDRADOM_JUSTTREE_CHILD_CACHE_LEGACY=1)" : "kept per selector epoch")")
        return on
    }()
    @exclusivity(unchecked) private var childEpoch: UInt64 = 0
    @exclusivity(unchecked) private var childArrays: [UInt64: [HNode]] = [:]

    /// The node's children as of the current epoch, built by `make` on a miss (empty lists are not stored).
    func children(_ id: JustLiveID, make: () -> [HNode]) -> [HNode] {
        let e = HNode.selectorEpoch
        if e != childEpoch { childArrays.removeAll(keepingCapacity: true); childEpoch = e }
        if let hit = childArrays[id.raw] { return hit }
        let k = make()
        if !k.isEmpty { childArrays[id.raw] = k }
        return k
    }

    // MARK: character data strings (`HNode.textContent`), valid for one tree version

    static let textCacheLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_TEXT_CACHE_LEGACY"] == "1"
        HydraConsole.banner(on, "[JustTree] text data \(on ? "converted per call (HYDRADOM_JUSTTREE_TEXT_CACHE_LEGACY=1)" : "kept per tree version")")
        return on
    }()
    @exclusivity(unchecked) private var textVersion: UInt64 = 0
    @exclusivity(unchecked) private var texts: [UInt64: String?] = [:]

    func text(_ id: JustLiveID, tree: JustLiveTree, make: () -> String?) -> String? {
        let v = tree.version
        if v != textVersion { texts.removeAll(keepingCapacity: true); textVersion = v }
        if let hit = texts[id.raw] { return hit }
        let t = make()
        texts[id.raw] = t
        return t
    }

    /// The tree's cache, made on first use. Call under `tree.withLock`.
    static func of(_ tree: JustLiveTree) -> JustTreeReadCache {
        // Only this file sets the tree's embedder storage: no dynamic cast.
        if let c = tree.embedderStorage { return unsafeDowncast(c, to: JustTreeReadCache.self) }
        let c = JustTreeReadCache()
        tree.embedderStorage = c
        return c
    }

    @inline(__always) private func fresh(_ id: JustLiveID, _ epoch: UInt64) -> Entry? {
        let i = Int(id.index)
        guard i < entries.count else { return nil }
        let e = entries[i]
        return e.raw == id.raw && e.epoch == epoch ? e : nil
    }

    /// The node's entry at the current epoch, refreshing it (and any stale ancestor) first. Call under the lock.
    func entry(_ id: JustLiveID, tree: JustLiveTree) -> Entry {
        let epoch = HNode.selectorEpoch
        if let hit = fresh(id, epoch) { return hit }
        // The stale part of the chain, nearest first (explicit loop: depth never becomes stack).
        var chain: [JustLiveID] = [id]
        var above: Entry?
        var cur = tree.linkedParent(id)
        while let c = cur {
            if let hit = fresh(c, epoch) { above = hit; break }
            chain.append(c)
            cur = tree.linkedParent(c)
        }
        for n in chain.reversed() { above = compute(n, parent: above, epoch: epoch, tree: tree) }
        return above.unsafelyUnwrapped
    }

    private func compute(_ id: JustLiveID, parent: Entry?, epoch: UInt64, tree: JustLiveTree) -> Entry {
        var e = Entry(raw: id.raw, epoch: epoch, languageID: parent?.languageID ?? DOMLanguageTable.none,
                      inclusiveFilter: parent?.inclusiveFilter ?? DOMAncestorFilter())
        if tree.nodeType(id) == .element {
            if let declared = tree.attribute(id, "lang") ?? tree.attribute(id, "xml:lang") {
                e.languageID = declared.isEmpty
                    ? DOMLanguageTable.unknown
                    : DOMLanguageTable.shared.id(forLowercased: declared.lowercased())
            }
            if let tag = tree.lowercasedLocalName(id) {
                e.inclusiveFilter.insert(DOMSelectorKeyHash.hash(DOMSelectorKeyHash.tagKind, tag))
            }
            if let v = tree.idAttribute(id) {
                e.inclusiveFilter.insert(DOMSelectorKeyHash.hash(DOMSelectorKeyHash.idKind, v))
            }
            for cls in tree.classNames(id) {
                e.inclusiveFilter.insert(DOMSelectorKeyHash.hash(DOMSelectorKeyHash.classKind, cls))
            }
            if e.languageID >= 2 && e.languageID != DOMLanguageTable.uncached {
                e.inclusiveFilter.insert(DOMLanguageTable.shared.primaryHash(e.languageID))
            } else if e.languageID == DOMLanguageTable.uncached,
                      let language = HNode(tree: tree, id: id).uncachedLanguage(), !language.isEmpty {
                e.inclusiveFilter.insert(DOMSelectorKeyHash.hash(DOMSelectorKeyHash.langKind,
                                                                 DOMSelectorKeyHash.primarySubtag(language)))
            }
        }
        let i = Int(id.index)
        if i >= entries.count {
            entries.reserveCapacity(max(i + 1, entries.count * 2, 1024))
            entries.append(contentsOf: repeatElement(Entry(), count: i + 1 - entries.count))
        }
        entries[i] = e
        return e
    }
}
