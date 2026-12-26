import Foundation

// MARK: - Stylesheet delta invalidation (perf fix: invalidation sets)
//
// A change of the stylesheet collection — a `<link>` that arrived after the first paint, a script-inserted `<style>`, a
// CSSOM `insertRule` / `deleteRule` batch (emotion / styled-components on a media site re-parse the edited `<style>`) —
// used to restyle the whole document. A style rule only styles its *subject* elements, so the elements whose matched
// rules can differ between two collections are the ones matching a rule that is in one and not the other: every such
// element carries a feature of that rule's subject compound (`StyleInvalidationFeatures.of`). WebKit does the same per
// added sheet (`Style::Invalidator` with the new sheet's `RuleSet`).
//
// Anything a changed sheet does beyond style rules that the cascade reads — `@keyframes` — or a selector with no
// subject feature makes the caller cascade in full.

nonisolated enum StyleSheetDelta {

    /// The union of the subject features of every style rule in one collection
    /// and not the other, and how many rules that is; nil when the change can
    /// reach beyond them (whole-document restyle).
    static func changedSubjects(from old: CSSStyleSheetCollection, to new: CSSStyleSheetCollection,
                                maxChangedRules: Int = 6000) -> (features: StyleInvalidationFeatures, rules: Int)? {
        let a = old.sheets, b = new.sheets
        func same(_ x: CSSStyleSheet, _ y: CSSStyleSheet) -> Bool {
            x.rules.count == y.rules.count
                && x.rules.withUnsafeBufferPointer { px in y.rules.withUnsafeBufferPointer { py in px.baseAddress == py.baseAddress } }
        }
        var p = 0
        while p < a.count, p < b.count, same(a[p], b[p]) { p += 1 }
        var s = 0
        while s < a.count - p, s < b.count - p, same(a[a.count - 1 - s], b[b.count - 1 - s]) { s += 1 }
        let oldMid = a[p..<(a.count - s)], newMid = b[p..<(b.count - s)]
        // `@keyframes` are looked up by name at resolve time.
        func keyframeNames(_ sheets: ArraySlice<CSSStyleSheet>) -> [String] {
            sheets.flatMap { $0.keyframes.map { "\($0)" } }.sorted()
        }
        if keyframeNames(oldMid) != keyframeNames(newMid) { return nil }
        var counts: [Int: Int] = [:]
        var byPrint: [Int: CSSRule] = [:]
        for sheet in oldMid { for rule in sheet.rules { let f = fingerprint(rule); counts[f, default: 0] += 1; byPrint[f] = rule } }
        for sheet in newMid { for rule in sheet.rules { let f = fingerprint(rule); counts[f, default: 0] -= 1; byPrint[f] = rule } }
        var features = StyleInvalidationFeatures()
        var changed = 0
        for (f, n) in counts where n != 0 {
            changed += abs(n)
            if changed > maxChangedRules { return nil }
            guard let rule = byPrint[f] else { return nil }
            for complex in rule.selectorList.selectors {
                guard let subject = complex.parts.last else { return nil }
                let g = StyleInvalidationFeatures.of(subject.selector)
                if g.whole { return nil }
                features.formUnion(g)
            }
        }
        return (features, changed)
    }

    // MARK: Precise delta
    //
    // search results page inserts `<style>` blocks (with `@keyframes`) all through its life: 8 full cascades of 1 100–2
    // 700 elements (1.6 s) in 25 s, plus 68 ms for a delta of zero rules. `compute` instead reports
    //  * the subject features of the changed rules, as before;
    //  * the changed rules with no subject feature, whose elements the caller
    //    finds by matching them (≤ `maxWholeSelectors` selectors);
    //  * the `@keyframes` names whose definition changed — an element's style
    //    depends on a keyframes block only through its `animation-name`. `HYDRADOM_STYLE_SHEET_DELTA_LEGACY=1` =
    //    `changedSubjects` (A/B).

    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_SHEET_DELTA_LEGACY"] == "1"

    struct Delta {
        var features = StyleInvalidationFeatures()
        var rules = 0
        /// Changed rules' selectors with no subject feature (pseudo-element dropped).
        var wholeSelectors: [CSSComplexSelector] = []
        /// Lowercased names of `@keyframes` whose definition differs.
        var keyframeNames = Set<String>()
    }

    enum Outcome {
        case delta(Delta)
        /// The change can reach beyond what `Delta` describes: cascade everything.
        case full(String)
    }

    static func compute(from old: CSSStyleSheetCollection, to new: CSSStyleSheetCollection,
                        maxChangedRules: Int = 6000, maxWholeSelectors: Int = 64) -> Outcome {
        let a = old.sheets, b = new.sheets
        func same(_ x: CSSStyleSheet, _ y: CSSStyleSheet) -> Bool {
            x.rules.count == y.rules.count
                && x.rules.withUnsafeBufferPointer { px in y.rules.withUnsafeBufferPointer { py in px.baseAddress == py.baseAddress } }
                && x.keyframes.count == y.keyframes.count
        }
        var p = 0
        while p < a.count, p < b.count, same(a[p], b[p]) { p += 1 }
        var s = 0
        while s < a.count - p, s < b.count - p, same(a[a.count - 1 - s], b[b.count - 1 - s]) { s += 1 }
        let oldMid = a[p..<(a.count - s)], newMid = b[p..<(b.count - s)]
        var out = Delta()
        // `@keyframes`: (lowercased name, content) multisets.
        var frames: [String: [Int: Int]] = [:]
        for sheet in oldMid { for k in sheet.keyframes { frames[k.name.lowercased(), default: [:]][keyframesFingerprint(k), default: 0] += 1 } }
        for sheet in newMid { for k in sheet.keyframes { frames[k.name.lowercased(), default: [:]][keyframesFingerprint(k), default: 0] -= 1 } }
        for (name, counts) in frames where counts.values.contains(where: { $0 != 0 }) { out.keyframeNames.insert(name) }
        var counts: [Int: Int] = [:]
        var byPrint: [Int: CSSRule] = [:]
        for sheet in oldMid {
            let prints = FingerprintMemo.shared.prints(of: sheet.rules)
            for (i, f) in prints.enumerated() { counts[f, default: 0] += 1; byPrint[f] = sheet.rules[i] }
        }
        for sheet in newMid {
            let prints = FingerprintMemo.shared.prints(of: sheet.rules)
            for (i, f) in prints.enumerated() { counts[f, default: 0] -= 1; byPrint[f] = sheet.rules[i] }
        }
        for (f, n) in counts where n != 0 {
            out.rules += abs(n)
            if out.rules > maxChangedRules { return .full("\(out.rules)+ changed rules") }
            guard let rule = byPrint[f] else { return .full("lost rule") }
            for complex in rule.selectorList.selectors {
                guard let subject = complex.parts.last else { return .full("empty selector") }
                let g = StyleInvalidationFeatures.of(subject.selector)
                if g.whole {
                    out.wholeSelectors.append(CSSComplexSelector(parts: complex.parts, pseudoElement: nil))
                    if out.wholeSelectors.count > maxWholeSelectors {
                        return .full("\(out.wholeSelectors.count)+ changed selectors without a subject feature")
                    }
                } else {
                    out.features.formUnion(g)
                }
            }
        }
        return .delta(out)
    }

    static func keyframesFingerprint(_ k: CSSKeyframes) -> Int {
        var h = Hasher()
        h.combine(k.frames.count)
        for f in k.frames {
            h.combine(f.offset)
            h.combine(f.declarations.count)
            for d in f.declarations { h.combine(d.property); h.combine(d.value); h.combine(d.isImportant) }
        }
        return h.finalize()
    }

    /// Entries hold the array, so a cached buffer address cannot be reused by another array while it is cached. Locked
    /// (deltas run on main and on the style threads).
    final class FingerprintMemo: @unchecked Sendable {
        static let shared = FingerprintMemo()
        private let lock = NSLock()
        private var entries: [UnsafeRawPointer: (rules: [CSSRule], prints: [Int], tick: Int)] = [:]
        private var tick = 0
        private let capacity = 256

        /// A navigation: the previous page's rule buffers are not needed (entries hold the whole arrays).
        func removeAll() { lock.lock(); entries.removeAll(); lock.unlock() }

        func prints(of rules: [CSSRule]) -> [Int] {
            guard let base = rules.withUnsafeBufferPointer({ $0.baseAddress.map(UnsafeRawPointer.init) }) else { return [] }
            lock.lock()
            tick += 1
            if let e = entries[base], e.rules.count == rules.count {
                entries[base]?.tick = tick
                lock.unlock()
                return e.prints
            }
            lock.unlock()
            let prints = rules.map { StyleSheetDelta.fingerprint($0) }
            lock.lock()
            if entries.count >= capacity, let oldest = entries.min(by: { $0.value.tick < $1.value.tick })?.key {
                entries.removeValue(forKey: oldest)
            }
            entries[base] = (rules, prints, tick)
            lock.unlock()
            return prints
        }
    }

    static func fingerprint(_ rule: CSSRule) -> Int {
        var h = Hasher()
        h.combine(rule.selectorList.selectors.count)
        h.combine(rule.selectorList.isValid)
        for c in rule.selectorList.selectors { hash(c, into: &h) }
        h.combine(rule.declarations.count)
        for d in rule.declarations {
            h.combine(d.property)
            h.combine(d.value)
            h.combine(d.isImportant)
        }
        if !rule.mediaQueries.isEmpty { h.combine(String(describing: rule.mediaQueries)) }
        return h.finalize()
    }

    private static func hash(_ c: CSSComplexSelector, into h: inout Hasher) {
        h.combine(c.parts.count)
        for part in c.parts {
            switch part.combinator {
            case nil: h.combine(0)
            case .descendant?: h.combine(1)
            case .child?: h.combine(2)
            case .adjacentSibling?: h.combine(3)
            case .generalSibling?: h.combine(4)
            }
            h.combine(part.selector.components.count)
            for component in part.selector.components { hash(component, into: &h) }
        }
        h.combine(c.pseudoElement.map { "\($0)" } ?? "")
    }

    private static func hash(_ c: CSSSelectorComponent, into h: inout Hasher) {
        switch c {
        case .element(let t): h.combine(1); h.combine(t)
        case .className(let v): h.combine(2); h.combine(v)
        case .id(let v): h.combine(3); h.combine(v)
        case .attribute(let name, let op, let value, let cs):
            h.combine(4); h.combine(name); h.combine(op.map { "\($0)" } ?? ""); h.combine(value ?? "\u{0}")
            h.combine("\(cs)")
        case .pseudoMatchesAny(let list): h.combine(5); list.forEach { hash($0, into: &h) }
        case .pseudoWhere(let list): h.combine(6); list.forEach { hash($0, into: &h) }
        case .pseudoNot(let list): h.combine(7); list.forEach { hash($0, into: &h) }
        case .pseudoHas(let has): h.combine(8); has.selectors.forEach { hash($0, into: &h) }
        case .pseudoNthChild(let a, let b, let of):
            h.combine(9); h.combine(a); h.combine(b); h.combine(of?.count ?? -1); of?.forEach { hash($0, into: &h) }
        case .pseudoNthLastChild(let a, let b, let of):
            h.combine(10); h.combine(a); h.combine(b); h.combine(of?.count ?? -1); of?.forEach { hash($0, into: &h) }
        case .pseudoNthOfType(let a, let b): h.combine(11); h.combine(a); h.combine(b)
        case .pseudoNthLastOfType(let a, let b): h.combine(12); h.combine(a); h.combine(b)
        case .pseudoLang(let list): h.combine(13); h.combine(list)
        case .pseudoDir(let v): h.combine(14); h.combine(v)
        case .unsupported(let v): h.combine(15); h.combine(v)
        default: h.combine(16); h.combine("\(c)")
        }
    }
}
