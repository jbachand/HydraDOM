import Foundation

// MARK: - Rule index (perf fix: persistent resolver)
//
// `StyleResolver` matches an element against the rules of four buckets keyed by the subject compound of each selector
// (tag > class > id > universal). Building those buckets (a `CSSRule` copy with its cascade order, `subjectIndexKeys`,
// a `matchesViewport` per rule) used to happen in `StyleResolver.init`, i.e. on every mutation refresh and every forced
// flush: a page at idle spent 1.8 s per 20 s re-indexing the same 4 553 rules. The index now lives in
// `StyleResolverCache`, one per document, and is only touched when the set of stylesheets or the media environment
// changes.

/// The bucket a rule is filed under (StyleResolver's multi-level index).
nonisolated enum StyleRuleIndexKey: Sendable {
    case tags(Set<String>)
    case classes(Set<String>)
    case ids(Set<String>)
    /// A selector list whose selectors key on different kinds (`div, .x`):
    /// filed under each key; the candidate merge takes it once.
    case mixed(tags: Set<String>, classes: Set<String>, ids: Set<String>)
    case universal

    /// The bucket of a rule, from the subject (rightmost) compound of each of
    /// its selectors: the most selective key of that compound, id > class >
    /// tag (WebKit's `RuleSet` order; the first class of `.a.b`). A selector
    /// list keyed on different kinds (`div, .x`) is filed under each key
    /// (`mixed`, taken once by the candidate merge); one selector without a key
    /// (`*`, `[attr]`, `:hover`) makes the rule universal.
    /// `HYDRADOM_RULE_INDEX_LEGACY=1`: the pre-2026-09-24 index (tag > class > id
    /// keys, candidates concatenated bucket by bucket, unmerged) for A/B.
    static let legacyPriority = ProcessInfo.processInfo.environment["HYDRADOM_RULE_INDEX_LEGACY"] == "1"

    /// `HYDRADOM_STYLE_INDEX_IS_LEGACY=1`: a subject with no key of its own is
    /// universal even when an `:is()` / `:where()` in it has keys (A/B).
    nonisolated(unsafe) static var isKeysLegacy = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_INDEX_IS_LEGACY"] == "1"

    /// The keys a subject compound with no id / class / tag of its own still
    /// requires: `[class~=x]` (= class `x`), or the keys of one `:is()` /
    /// `:where()` in it whose every alternative's subject has a key (each
    /// alternative's best: id > class > tag), as `.id` / `.className` /
    /// `.element` components. Nil when there is none — the rule stays universal.
    static func nestedSubjectKeys(_ compound: CSSCompoundSelector, depth: Int) -> [CSSSelectorComponent]? {
        guard depth < 4 else { return nil }
        for component in compound.components {
            if case .attribute(let name, let op, let value, let cs) = component,
               op == .containsWord, name.lowercased() == "class", cs != .insensitive,
               let value, !value.isEmpty, !value.utf8.contains(where: { $0 == 0x20 || ($0 >= 0x09 && $0 <= 0x0D) }) {
                return [.className(value)]
            }
        }
        for component in compound.components {
            let list: [CSSComplexSelector]
            switch component {
            case .pseudoMatchesAny(let l), .pseudoWhere(let l): list = l
            default: continue
            }
            guard !list.isEmpty else { continue }
            var keys: [CSSSelectorComponent] = []
            var complete = true
            for alternative in list {
                guard alternative.pseudoElement == nil, let subject = alternative.parts.last else { complete = false; break }
                var tag: String?, firstClass: String?, id: String?
                for c in subject.selector.components {
                    switch c {
                    case .element(let t): tag = t.lowercased()
                    case .className(let v): if firstClass == nil { firstClass = v }
                    case .id(let v): id = v
                    default: break
                    }
                }
                if let id { keys.append(.id(id)) }
                else if let firstClass { keys.append(.className(firstClass)) }
                else if let tag { keys.append(.element(tag)) }
                else if let nested = nestedSubjectKeys(subject.selector, depth: depth + 1) { keys.append(contentsOf: nested) }
                else { complete = false; break }
            }
            if complete, !keys.isEmpty { return keys }
        }
        return nil
    }

    static func of(_ rule: CSSRule) -> StyleRuleIndexKey {
        var tags: Set<String> = [], classes: Set<String> = [], ids: Set<String> = []
        for complex in rule.selectorList.selectors {
            guard let subject = complex.parts.last else { continue }
            var tag: String?, firstClass: String?, id: String?
            for component in subject.selector.components {
                switch component {
                case .element(let t): tag = t.lowercased()
                case .className(let c): if firstClass == nil { firstClass = c }
                case .id(let i): id = i
                default: break
                }
            }
            if legacyPriority {
                // `HYDRADOM_RULE_INDEX_LEGACY=1` (A/B): the old tag > class > id order.
                if let tag { tags.insert(tag) } else if let firstClass { classes.insert(firstClass) }
                else if let id { ids.insert(id) } else { return .universal }
                continue
            }
            if let id { ids.insert(id) }
            else if let firstClass { classes.insert(firstClass) }
            else if let tag { tags.insert(tag) }
            else if !isKeysLegacy, let keys = nestedSubjectKeys(subject.selector, depth: 0) {
                // Style perf fix: no key of its own, but an `:is()` / `:where()` whose every alternative has one
                // (Tailwind typography's `.prose :where(p):not(:where(.not-prose *))`), or `[class~=x]`. a retail site
                // had ~2 000 such rules in the universal bucket: 458 candidates per element, a third of its cascade.
                for key in keys {
                    switch key {
                    case .id(let v): ids.insert(v)
                    case .className(let v): classes.insert(v)
                    case .element(let v): tags.insert(v)
                    default: break
                    }
                }
            }
            else { return .universal }
        }
        switch (ids.isEmpty, classes.isEmpty, tags.isEmpty) {
        case (false, true, true): return .ids(ids)
        case (true, false, true): return .classes(classes)
        case (true, true, false): return .tags(tags)
        case (true, true, true): return .universal
        default: return legacyPriority ? .universal : .mixed(tags: tags, classes: classes, ids: ids)
        }
    }
}

/// Tag / class / id / universal rule buckets. Every bucket is ordered by
/// `sourceOrder` (what a full build produces), which the incremental updates
/// below preserve — `::placeholder` / `::marker` ties are decided by candidate
/// order, so bucket order is observable.
nonisolated struct StyleRuleIndex: Sendable {
    var rulesByTag: [String: [CSSRule]] = [:]
    var rulesByClass: [String: [CSSRule]] = [:]
    var rulesByID: [String: [CSSRule]] = [:]
    var universalRules: [CSSRule] = []
    /// perf fix (invalidation sets): what a class / id / attribute change or a
    /// child-list change can restyle, for these rules
    /// (`Style/StyleInvalidationSets.swift`). Kept current by `append` /
    /// `insert`; after a `remove` the owner re-merges it from its sheets.
    var invalidationSets = StyleInvalidationSets()

    init() {}

    /// The index of one sheet's viewport-matched rules, their cascade order
    /// already assigned (`base + position in the sheet`).
    struct SheetRules: Sendable {
        var rules: [(rule: CSSRule, key: StyleRuleIndexKey)] = []
        /// The cascade-order range the sheet's rules occupy.
        var orders: Range<Int>
        /// perf fix (invalidation sets): the sheet's invalidation sets.
        var invalidation = StyleInvalidationSets()
    }

    /// Full build: `sourceOrder` = the rule's index in `stylesheets.allRules`
    /// (the pre-cache `StyleResolver.init`, unchanged).
    init(stylesheets: CSSStyleSheetCollection, viewport: CSSViewport) {
        var order = 0
        for sheet in stylesheets.sheets {
            let indexed = Self.sheetRules(sheet.rules, base: order, viewport: viewport)
            order += sheet.rules.count
            append(indexed)
        }
    }

    /// The viewport-matched rules of one sheet with cascade orders `base + i`.
    static func sheetRules(_ rules: [CSSRule], base: Int, viewport: CSSViewport) -> SheetRules {
        var out = SheetRules(orders: base..<(base + rules.count))
        out.rules.reserveCapacity(rules.count)
        let normalizeClassWords = !StyleClassWordSelectors.legacy && !CSSValueParser.documentQuirksMode
        for (i, rule) in rules.enumerated() {
            guard rule.matchesViewportSkippingContainerQueries(viewport) else { continue }
            let selectors = normalizeClassWords ? StyleClassWordSelectors.normalized(rule.selectorList) : rule.selectorList
            let ordered = CSSRule(selectorList: selectors, declarations: rule.declarations,
                                  mediaQueries: rule.mediaQueries, sourceOrder: base + i)
            out.rules.append((ordered, StyleRuleIndexKey.of(ordered)))
            out.invalidation.add(ordered)
        }
        return out
    }

    /// Adds a sheet whose orders come after every indexed rule (a plain append).
    private mutating func append(_ sheet: SheetRules) {
        invalidationSets.formUnion(sheet.invalidation)
        for (rule, key) in sheet.rules {
            switch key {
            case .tags(let tags): for t in tags { rulesByTag[t, default: []].append(rule) }
            case .classes(let classes): for c in classes { rulesByClass[c, default: []].append(rule) }
            case .ids(let ids): for i in ids { rulesByID[i, default: []].append(rule) }
            case .mixed(let tags, let classes, let ids):
                for t in tags { rulesByTag[t, default: []].append(rule) }
                for c in classes { rulesByClass[c, default: []].append(rule) }
                for i in ids { rulesByID[i, default: []].append(rule) }
            case .universal: universalRules.append(rule)
            }
        }
    }

    /// Adds a sheet anywhere in cascade order: its rules go in as one run at
    /// their sorted position in every bucket they touch.
    mutating func insert(_ sheet: SheetRules) {
        guard !sheet.rules.isEmpty else { return }
        invalidationSets.formUnion(sheet.invalidation)
        var tagRuns: [String: [CSSRule]] = [:], classRuns: [String: [CSSRule]] = [:], idRuns: [String: [CSSRule]] = [:]
        var universalRun: [CSSRule] = []
        for (rule, key) in sheet.rules {
            switch key {
            case .tags(let tags): for t in tags { tagRuns[t, default: []].append(rule) }
            case .classes(let classes): for c in classes { classRuns[c, default: []].append(rule) }
            case .ids(let ids): for i in ids { idRuns[i, default: []].append(rule) }
            case .mixed(let tags, let classes, let ids):
                for t in tags { tagRuns[t, default: []].append(rule) }
                for c in classes { classRuns[c, default: []].append(rule) }
                for i in ids { idRuns[i, default: []].append(rule) }
            case .universal: universalRun.append(rule)
            }
        }
        let first = sheet.orders.lowerBound
        for (k, run) in tagRuns { Self.insertRun(run, at: first, into: &rulesByTag[k, default: []]) }
        for (k, run) in classRuns { Self.insertRun(run, at: first, into: &rulesByClass[k, default: []]) }
        for (k, run) in idRuns { Self.insertRun(run, at: first, into: &rulesByID[k, default: []]) }
        if !universalRun.isEmpty { Self.insertRun(universalRun, at: first, into: &universalRules) }
    }

    /// Removes every rule of a sheet (its cascade-order range) from the buckets it touched.
    mutating func remove(_ sheet: SheetRules) {
        guard !sheet.rules.isEmpty else { return }
        var tags = Set<String>(), classes = Set<String>(), ids = Set<String>()
        var universal = false
        for (_, key) in sheet.rules {
            switch key {
            case .tags(let t): tags.formUnion(t)
            case .classes(let c): classes.formUnion(c)
            case .ids(let i): ids.formUnion(i)
            case .mixed(let t, let c, let i): tags.formUnion(t); classes.formUnion(c); ids.formUnion(i)
            case .universal: universal = true
            }
        }
        let range = sheet.orders
        func strip(_ bucket: inout [String: [CSSRule]], _ keys: Set<String>) {
            for k in keys {
                bucket[k]?.removeAll { range.contains($0.sourceOrder) }
                if bucket[k]?.isEmpty == true { bucket[k] = nil }
            }
        }
        strip(&rulesByTag, tags)
        strip(&rulesByClass, classes)
        strip(&rulesByID, ids)
        if universal { universalRules.removeAll { range.contains($0.sourceOrder) } }
    }

    /// Inserts `run` (consecutive orders starting at `first`) into a bucket
    /// sorted by `sourceOrder`.
    private static func insertRun(_ run: [CSSRule], at first: Int, into bucket: inout [CSSRule]) {
        if bucket.last.map({ $0.sourceOrder < first }) ?? true {
            bucket.append(contentsOf: run)
            return
        }
        var lo = 0, hi = bucket.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if bucket[mid].sourceOrder < first { lo = mid + 1 } else { hi = mid }
        }
        bucket.insert(contentsOf: run, at: lo)
    }
}

// MARK: - Persistent resolver

/// One document's style resolver, kept while its inputs are unchanged
/// (perf fix: persistent resolver).
///
/// * Hit: the same stylesheets (by identity: the `rules` buffer of each sheet,
///   in order) and the same media environment (viewport, color scheme,
///   `prefers-*`, device pixel ratio, layout viewport) → the resolver built for
///   them is returned as is. `StyleResolver` is an immutable value, so a
///   resolver handed out earlier stays valid while this cache moves on.
/// * A sheet added / removed (a `<link>` arrived, a script inserted or removed
///   a `<style>`): only that sheet's rules are indexed / dropped. Cascade order
///   is kept with sparse per-sheet order ranges (`sheetStride` apart): a new
///   sheet between two others gets orders inside the gap; when a gap is used
///   up, or most sheets changed, or the media environment changed, the index is
///   rebuilt.
/// * `contentSignature(of:)`: the stylesheet content hash the model keys its
///   caches on (`stylesheetCollectionSignature`), memoised per sheet identity
///   instead of hashing every declaration of every sheet on every refresh.
///
/// Thread-safe (one lock around every entry point): the forced flush uses it on
/// the main thread, the refresh's style task off it.
nonisolated final class StyleResolverCache: @unchecked Sendable {
    /// Identity of a sheet's rule list: its buffer address (kept alive by the
    /// cache's own reference, so it cannot be reused while recorded) and count.
    struct SheetIdentity: Hashable {
        let address: Int
        let count: Int
        init(_ rules: [CSSRule]) {
            address = rules.withUnsafeBufferPointer { Int(bitPattern: $0.baseAddress) }
            count = rules.count
        }
    }

    /// The media environment the rule index's `@media` filtering and the
    /// value parser's viewport units saw.
    struct MediaKey: Equatable {
        let width: Double, height: Double
        let colorScheme: CSSViewport.ColorScheme
        let prefersReducedMotion: Bool
        let devicePixelRatio: Double
        let layoutWidth: Double, layoutHeight: Double
        init(_ v: CSSViewport) {
            width = v.width; height = v.height; colorScheme = v.colorScheme
            prefersReducedMotion = v.prefersReducedMotion; devicePixelRatio = v.devicePixelRatio
            layoutWidth = v.layoutWidth; layoutHeight = v.layoutHeight
        }
    }

    private struct IndexedSheet {
        let rules: [CSSRule]
        let identity: SheetIdentity
        let indexed: StyleRuleIndex.SheetRules
    }

    /// Distance between the cascade-order bases of consecutive sheets after a
    /// full build.
    static let sheetStride = 1 << 32

    /// `HYDRADOM_RESOLVER_LEGACY=1`: a new resolver (full rule index) for every call
    /// and a full content hash for every signature, as before this cache (A/B).
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_RESOLVER_LEGACY"] == "1"

    private let lock = NSLock()
    /// Guards `sheetHashes` only: a signature lookup on the main thread never
    /// waits for an index build running on the style task.
    private let hashLock = NSLock()
    private var media: MediaKey?
    private var sheets: [IndexedSheet] = []
    private var index = StyleRuleIndex()
    private var current: StyleResolver?
    private var sheetHashes: [SheetIdentity: (rules: [CSSRule], hash: Int)] = [:]

    /// Counters (read by the perf trace).
    private(set) var fullBuilds = 0
    private(set) var incrementalUpdates = 0
    private(set) var hits = 0

    init() {}

    /// Forget the document (navigation / teardown).
    func reset() {
        lock.lock(); defer { lock.unlock() }
        media = nil
        sheets = []
        index = StyleRuleIndex()
        current = nil
        hashLock.lock(); sheetHashes = [:]; hashLock.unlock()
    }

    /// The resolver for `stylesheets` under `viewport`.
    /// First-paint prefix (TTFB / first-paint work, 2026-10-16): while set, `resolveAll` of the resolvers
    /// handed out styles these elements as `display: none` and leaves their descendants unstyled. Set by the
    /// model around the document's first paint only; empty otherwise.
    private var _skipSubtreeRoots: Set<UUID> = []
    var skipSubtreeRoots: Set<UUID> {
        get { lock.lock(); defer { lock.unlock() }; return _skipSubtreeRoots }
        set { lock.lock(); _skipSubtreeRoots = newValue; lock.unlock() }
    }

    func resolver(for stylesheets: CSSStyleSheetCollection, viewport: CSSViewport) -> StyleResolver {
        var r = unskippedResolver(for: stylesheets, viewport: viewport)
        r.skipSubtreeRoots = skipSubtreeRoots
        return r
    }

    private func unskippedResolver(for stylesheets: CSSStyleSheetCollection, viewport: CSSViewport) -> StyleResolver {
        if Self.legacy {
            let start = CFAbsoluteTimeGetCurrent()
            let resolver = StyleResolver(stylesheets: stylesheets, viewport: viewport)
            PerfTrace.count("style.resolverBuild", ms: (CFAbsoluteTimeGetCurrent() - start) * 1000)
            return resolver
        }
        lock.lock(); defer { lock.unlock() }
        let start = CFAbsoluteTimeGetCurrent()
        let mediaKey = MediaKey(viewport)
        let newSheets = stylesheets.sheets
        let identities = newSheets.map { SheetIdentity($0.rules) }
        if let current, media == mediaKey, identities.elementsEqual(sheets.lazy.map(\.identity)) {
            hits += 1
            return current
        }
        let kind: String
        if media == mediaKey, current != nil, update(to: newSheets, identities: identities, viewport: viewport) {
            incrementalUpdates += 1
            kind = "style.resolverIncremental"
        } else {
            rebuild(newSheets, identities: identities, viewport: viewport)
            media = mediaKey
            fullBuilds += 1
            kind = "style.resolverBuild"
        }
        let resolver = StyleResolver(stylesheets: stylesheets, viewport: viewport, index: index)
        current = resolver
        PerfTrace.count(kind, ms: (CFAbsoluteTimeGetCurrent() - start) * 1000)
        return resolver
    }

    private func rebuild(_ newSheets: [CSSStyleSheet], identities: [SheetIdentity], viewport: CSSViewport) {
        var built = StyleRuleIndex()
        var records: [IndexedSheet] = []
        records.reserveCapacity(newSheets.count)
        for (i, sheet) in newSheets.enumerated() {
            let indexed = StyleRuleIndex.sheetRules(sheet.rules, base: (i + 1) * Self.sheetStride, viewport: viewport)
            built.insert(indexed)
            records.append(IndexedSheet(rules: sheet.rules, identity: identities[i], indexed: indexed))
        }
        index = built
        sheets = records
    }

    /// Applies the difference between the indexed sheets and `newSheets` as one
    /// removed run and one inserted run between their common prefix and suffix.
    /// Returns false when a full rebuild is the better (or only) option.
    private func update(to newSheets: [CSSStyleSheet], identities: [SheetIdentity], viewport: CSSViewport) -> Bool {
        let old = sheets
        var prefix = 0
        while prefix < old.count, prefix < identities.count, old[prefix].identity == identities[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < identities.count - prefix,
              old[old.count - 1 - suffix].identity == identities[identities.count - 1 - suffix] { suffix += 1 }
        let removed = old[prefix..<(old.count - suffix)]
        let insertedRange = prefix..<(identities.count - suffix)
        // Most of the document's sheets changed: rebuild.
        if removed.count + insertedRange.count > max(4, (old.count + identities.count) / 2) { return false }

        // Cascade orders for the inserted sheets: inside the gap between the
        // sheet before and the sheet after them.
        let lower = prefix > 0 ? old[prefix - 1].indexed.orders.upperBound : 0
        let upper = suffix > 0 ? old[old.count - suffix].indexed.orders.lowerBound
            : lower + (insertedRange.count + 1) * Self.sheetStride
        let needed = insertedRange.reduce(0) { $0 + newSheets[$1].rules.count }
        let slack = upper - lower - needed
        guard slack > insertedRange.count else { return false }
        let step = slack / (insertedRange.count + 1)

        var next = index
        for sheet in removed { next.remove(sheet.indexed) }
        let removedAny = removed.contains { !$0.indexed.rules.isEmpty }
        var inserted: [IndexedSheet] = []
        var base = lower
        for i in insertedRange {
            base += step
            let indexed = StyleRuleIndex.sheetRules(newSheets[i].rules, base: base, viewport: viewport)
            next.insert(indexed)
            inserted.append(IndexedSheet(rules: newSheets[i].rules, identity: identities[i], indexed: indexed))
            base += newSheets[i].rules.count
        }
        sheets = Array(old[..<prefix]) + inserted + Array(old[(old.count - suffix)...])
        if removedAny {
            // perf fix (invalidation sets): a union cannot drop a sheet's part.
            var merged = StyleInvalidationSets()
            for sheet in sheets { merged.formUnion(sheet.indexed.invalidation) }
            next.invalidationSets = merged
        }
        index = next
        return true
    }

    /// Content hash of a stylesheet collection (what `stylesheetCollectionSignature`
    /// computed by hashing every declaration each time), memoised per sheet.
    func contentSignature(of stylesheets: CSSStyleSheetCollection) -> Int {
        if Self.legacy {
            var hasher = Hasher()
            hasher.combine(stylesheets.sheets.count)
            for sheet in stylesheets.sheets { hasher.combine(Self.contentHash(of: sheet.rules)) }
            return hasher.finalize()
        }
        hashLock.lock(); defer { hashLock.unlock() }
        var hasher = Hasher()
        hasher.combine(stylesheets.sheets.count)
        var seen: [SheetIdentity: (rules: [CSSRule], hash: Int)] = [:]
        for sheet in stylesheets.sheets {
            let id = SheetIdentity(sheet.rules)
            let h: Int
            if let known = sheetHashes[id] ?? seen[id] {
                h = known.hash
            } else {
                h = Self.contentHash(of: sheet.rules)
            }
            seen[id] = (sheet.rules, h)
            hasher.combine(h)
        }
        // Keep the current sheets and (bounded) the ones seen before, so two
        // alternating collections do not re-hash each other's sheets.
        if sheetHashes.count > 4 * max(seen.count, 16) { sheetHashes = seen } else { sheetHashes.merge(seen) { _, new in new } }
        return hasher.finalize()
    }

    private static func contentHash(of rules: [CSSRule]) -> Int {
        var hasher = Hasher()
        hasher.combine(rules.count)
        for rule in rules {
            hasher.combine(rule.selectorList.selectors.count)
            hasher.combine(rule.declarations.count)
            hasher.combine(rule.mediaQueries.count)
            for decl in rule.declarations {
                hasher.combine(decl.property)
                hasher.combine(decl.value)
                hasher.combine(decl.isImportant)
            }
        }
        return hasher.finalize()
    }
}

// MARK: - `[class~=x]` is `.x`
//
// Selectors 4 §6.5 / §6.6: in a no-quirks document `[class~=x]` and `.x` match exactly the same elements (the class
// attribute's ASCII-white-space-separated words, case-sensitively) and have the same specificity. Tailwind's typography
// plugin writes `:not(:where([class~=not-prose], [class~=not-prose] *))` into ~700 a retail site rules: as an attribute
// test the engine splits the class attribute of the element and of every ancestor into words for each rule and element
// (`HNode.splitASCIIWhitespace`, 13 % of a retail site's cascade), and the ancestor Bloom filter cannot reject it. As a
// class it is a set lookup, the filter rejects `[class~=not-prose] *` at once, and the rule index and the invalidation
// sets key it like any class. Rewritten when the resolver indexes a sheet (quirks documents keep the attribute: class
// selectors are ASCII case-insensitive there, `[class~=]` is not). `HYDRADOM_STYLE_CLASS_WORD_LEGACY=1` keeps the attribute
// test (A/B).
nonisolated enum StyleClassWordSelectors {
    nonisolated(unsafe) static var legacy = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_CLASS_WORD_LEGACY"] == "1"

    /// `list` with every `[class~=x]` (x one non-empty word, case-sensitive or
    /// default) as `.x`, at any nesting depth; `list` itself when there is none.
    static func normalized(_ list: CSSSelectorList) -> CSSSelectorList {
        guard list.selectors.contains(where: mentionsClassWord) else { return list }
        return CSSSelectorList(selectors: list.selectors.map(normalized), isValid: list.isValid)
    }

    private static func isClassWord(_ c: CSSSelectorComponent) -> String? {
        guard case .attribute(let name, let op, let value, let cs) = c, op == .containsWord, cs != .insensitive,
              let value, !value.isEmpty, name.lowercased() == "class",
              !value.utf8.contains(where: { $0 == 0x20 || ($0 >= 0x09 && $0 <= 0x0D) }) else { return nil }
        return value
    }

    private static func mentionsClassWord(_ complex: CSSComplexSelector) -> Bool {
        complex.parts.contains { part in
            part.selector.components.contains { c in
                if isClassWord(c) != nil { return true }
                switch c {
                case .pseudoMatchesAny(let l), .pseudoWhere(let l), .pseudoNot(let l): return l.contains(where: mentionsClassWord)
                case .pseudoHas(let h): return h.selectors.contains(where: mentionsClassWord)
                case .pseudoNthChild(_, _, let of?), .pseudoNthLastChild(_, _, let of?): return of.contains(where: mentionsClassWord)
                default: return false
                }
            }
        }
    }

    static func normalized(_ complex: CSSComplexSelector) -> CSSComplexSelector {
        guard mentionsClassWord(complex) else { return complex }
        let parts = complex.parts.map { part in
            CSSComplexSelector.Part(combinator: part.combinator,
                                    selector: CSSCompoundSelector(components: part.selector.components.map(normalized)))
        }
        return CSSComplexSelector(parts: parts, pseudoElement: complex.pseudoElement)
    }

    private static func normalized(_ c: CSSSelectorComponent) -> CSSSelectorComponent {
        if let word = isClassWord(c) { return .className(word) }
        switch c {
        case .pseudoMatchesAny(let l): return .pseudoMatchesAny(l.map(normalized))
        case .pseudoWhere(let l): return .pseudoWhere(l.map(normalized))
        case .pseudoNot(let l): return .pseudoNot(l.map(normalized))
        case .pseudoHas(let h):
            return h.selectors.contains(where: mentionsClassWord) ? .pseudoHas(CSSHasSelector(selectors: h.selectors.map(normalized))) : c
        case .pseudoNthChild(let a, let b, let of?): return .pseudoNthChild(a, b, of.map(normalized))
        case .pseudoNthLastChild(let a, let b, let of?): return .pseudoNthLastChild(a, b, of.map(normalized))
        default: return c
        }
    }
}
