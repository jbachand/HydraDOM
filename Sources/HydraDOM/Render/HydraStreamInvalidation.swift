import Foundation

// HydraStreamInvalidation: what an attribute-only script change restyles on a stream page (`HydraStreamPipeline`), from
// the sheets' invalidation sets (`Style/StyleInvalidationSets.swift`). A port of the browser's keyed invalidation for
// attribute changes (`PageEngine.attributeChangeScope` and `KeyedStyleInvalidation.apply` in renderengine.swift), which
// the package does not compile. The changed element always restyles (the browser marks it only when a rightmost
// compound tests the key; marking it always costs one element); a key tested left of a combinator restyles what its set
// reaches. Child-list and text changes keep the stream's subtree handling. `HYDRADOM_ATTRIBUTE_SETS_LEGACY=1`
// (HydraStreamPage) = every mutated node's subtree.

nonisolated enum HydraStreamInvalidation {
    /// Attributes the UA sheet tests on descendants (`details[open] > summary`, `:lang()`, `:dir()`, `[hidden]`
    /// subtrees): a change restyles the subtree (the browser's `descendantStyleAttributes`).
    static let descendantStyleAttributes: Set<String> = [
        "open", "lang", "xml:lang", "dir", "hidden", "inert", "disabled", "type"
    ]

    static func attributeChange(_ n: HNode, old: [String: String], sets: StyleInvalidationSets,
                                styles: [UUID: ResolvedStyle], mark: (HNode) -> Void,
                                includeSubtree: (HNode) -> Void) {
        let now = n.attributes
        guard old != now else { return }
        mark(n)
        var invalidation: StyleInvalidationSet?
        func take(_ set: StyleInvalidationSet?) {
            guard let set, !set.isEmpty else { return }
            if invalidation == nil { invalidation = set } else { invalidation!.formUnion(set) }
        }
        var subtree = false
        for name in Set(old.keys).union(now.keys) where old[name] != now[name] {
            let lower = name.lowercased()
            switch lower {
            case "class":
                let sep: (Character) -> Bool = { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
                let a = Set((old[name] ?? "").split(whereSeparator: sep).map(String.init))
                let b = Set((now[name] ?? "").split(whereSeparator: sep).map(String.init))
                for c in a.symmetricDifference(b) { take(sets.classes[c]) }
            case "id":
                for v in [old[name], now[name]].compactMap({ $0 }) { take(sets.ids[v]) }
            default:
                let tag = n.tagName?.lowercased()
                let elementOnly = lower == "hidden" || (lower == "disabled" && tag != "fieldset" && tag != "optgroup")
                if (descendantStyleAttributes.contains(lower) && !elementOnly) || lower.hasPrefix("data-rn-") {
                    subtree = true
                }
                take(sets.attributes[lower])
            }
        }
        if subtree { includeSubtree(n) }
        if let set = invalidation { apply(set, at: n, styles: styles, mark: mark, includeSubtree: includeSubtree) }
    }

    /// An attribute change known by name only (no earlier value kept): false when a `class` / `id` change needs the
    /// old value (the caller restyles the subtree); else the element and what the sets reach for each name.
    static func attributeNamesChange(_ n: HNode, names: Set<String>, sets: StyleInvalidationSets,
                                     styles: [UUID: ResolvedStyle], mark: (HNode) -> Void,
                                     includeSubtree: (HNode) -> Void) -> Bool {
        if names.contains("class") || names.contains("id") { return false }
        mark(n)
        var invalidation: StyleInvalidationSet?
        var subtree = false
        let tag = n.tagName?.lowercased()
        for lower in names {
            let elementOnly = lower == "hidden" || (lower == "disabled" && tag != "fieldset" && tag != "optgroup")
            if (descendantStyleAttributes.contains(lower) && !elementOnly) || lower.hasPrefix("data-rn-") { subtree = true }
            if let set = sets.attributes[lower], !set.isEmpty {
                if invalidation == nil { invalidation = set } else { invalidation!.formUnion(set) }
            }
        }
        if subtree { includeSubtree(n) }
        if let set = invalidation { apply(set, at: n, styles: styles, mark: mark, includeSubtree: includeSubtree) }
        return true
    }

    /// A child-list change at element `n` (styled before): new children are unstyled and restyle from the
    /// document walk; here `n` itself (`:empty`, `:has(> …)`), and what the structural sets reach from its element
    /// children (`:nth-child`, `:first-` / `:last-child`, `+` / `~`). The old child list is not kept, so every child
    /// counts as shifted (the browser limits this to the children past the common prefix / suffix).
    ///
    /// `oldChildIDs` (the relayout's child-list record of `n`, HydraStreamRelayout.swift): with it, as the browser,
    /// only the children past the common prefix of the old and new element lists have new preceding siblings
    /// (`:nth-child`, `:first-child`, `+`, `~`) and only those before the common suffix have new following ones
    /// (`:last-child`, `:nth-last-*`). An old id counts as an element when the style map has it. a news site: a `<div>`
    /// appended to `<body>` restyled ~220 elements per forced flush. `HYDRADOM_STRUCTURAL_PREFIX_LEGACY=1` = every
    /// child counts as shifted (old); `HYDRADOM_STRUCTURAL_PREFIX_DEBUG=1` prints `[HydraStructural]` per change.
    static let prefixLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STRUCTURAL_PREFIX_LEGACY"] == "1"
        if on { print("[HydraStructural] every child of a child-list change counts as shifted (HYDRADOM_STRUCTURAL_PREFIX_LEGACY=1)") }
        return on
    }()
    static let prefixDebug = ProcessInfo.processInfo.environment["HYDRADOM_STRUCTURAL_PREFIX_DEBUG"] == "1"

    static func childListChange(_ n: HNode, sets: StyleInvalidationSets, styles: [UUID: ResolvedStyle],
                                oldChildIDs: [UUID]? = nil,
                                mark: (HNode) -> Void, includeSubtree: (HNode) -> Void) {
        mark(n)
        if let e = sets.empty.entry(for: n) { apply(e, at: n, styles: styles, mark: mark, includeSubtree: includeSubtree) }
        let kids = n.children.filter { $0.nodeType == .element }
        let sib = sets.siblingCombinator
        // The browser's common prefix / suffix (PageEngine's keyed invalidation, `oldEl` / `newEl`).
        var fromStart = 0, toEnd = kids.count
        if !prefixLegacy, let old = oldChildIDs {
            let oldEl = old.filter { styles.index(forKey: $0) != nil }
            var p = 0
            while p < oldEl.count, p < kids.count, oldEl[p] == kids[p].id { p += 1 }
            var s = 0
            while s < oldEl.count - p, s < kids.count - p, oldEl[oldEl.count - 1 - s] == kids[kids.count - 1 - s].id { s += 1 }
            fromStart = p
            toEnd = kids.count - s
            if prefixDebug {
                print("[HydraStructural] <\(n.tagName ?? "#")> \(kids.count) element children, shifted from \(p), before \(toEnd)")
            }
        }
        for (i, c) in kids.enumerated() {
            if i >= fromStart, !sets.structuralFromStart.isEmpty, let e = sets.structuralFromStart.entry(for: c) {
                apply(e, at: c, styles: styles, mark: mark, includeSubtree: includeSubtree)
            }
            if i < toEnd, !sets.structuralFromEnd.isEmpty, let e = sets.structuralFromEnd.entry(for: c) {
                apply(e, at: c, styles: styles, mark: mark, includeSubtree: includeSubtree)
            }
            guard i >= fromStart else { continue }
            if !sib.siblings.isEmpty, sib.siblings.matches(c) { mark(c) }
            if !sib.siblingSubtrees.isEmpty {
                var stack = [c]
                while let x = stack.popLast() {
                    let style = styles[x.id]
                    if style == nil || sib.siblingSubtrees.matches(x) { mark(x) }
                    if let style, style.display == .none { continue }
                    for k in x.children where k.nodeType == .element { stack.append(k) }
                }
            }
        }
    }

    /// What `set` reaches from a change on `e` (the browser's `KeyedStyleInvalidation.apply`).
    static func apply(_ set: StyleInvalidationSet, at e: HNode, styles: [UUID: ResolvedStyle],
                      mark: (HNode) -> Void, includeSubtree: (HNode) -> Void) {
        func markMatching(in root: HNode, _ features: StyleInvalidationFeatures, includeRoot: Bool) {
            guard !features.isEmpty else { return }
            var stack: [HNode] = []
            if includeRoot { stack.append(root) } else {
                for k in root.children where k.nodeType == .element { stack.append(k) }
            }
            while let c = stack.popLast() {
                let style = styles[c.id]
                if style == nil || features.matches(c) { mark(c) }
                if let style, style.display == .none, c != root { continue }
                for k in c.children where k.nodeType == .element { stack.append(k) }
            }
        }
        func markRelaxed(in root: HNode, _ selectors: StyleRelaxedSelectors, includeRoot: Bool) {
            guard !selectors.isEmpty else { return }
            var stack: [HNode] = []
            if includeRoot { stack.append(root) } else {
                for k in root.children where k.nodeType == .element { stack.append(k) }
            }
            while let c = stack.popLast() {
                let style = styles[c.id]
                if style == nil || selectors.matches(c) { mark(c) }
                if let style, style.display == .none, c != root { continue }
                for k in c.children where k.nodeType == .element { stack.append(k) }
            }
        }
        if set.hasInside { includeSubtree(e) }
        if set.siblingsOfParent, let p = e.parent {
            for sib in p.children where sib.nodeType == .element { includeSubtree(sib) }
        }
        if set.selfMatch { mark(e) }
        if !set.children.isEmpty {
            for c in e.children where c.nodeType == .element
                && (styles.index(forKey: c.id) == nil || set.children.matches(c)) { mark(c) }
        }
        markMatching(in: e, set.descendants, includeRoot: false)
        if !set.siblings.isEmpty || !set.siblingSubtrees.isEmpty, let parent = e.parent {
            var found = false
            for sib in parent.children where sib.nodeType == .element {
                if sib == e { found = true; continue }
                guard found else { continue }
                if !set.siblings.isEmpty, styles.index(forKey: sib.id) == nil || set.siblings.matches(sib) { mark(sib) }
                markMatching(in: sib, set.siblingSubtrees, includeRoot: true)
            }
        }
        let x = set.exact
        if !x.isEmpty {
            if !x.children.isEmpty {
                for c in e.children where c.nodeType == .element
                    && (styles.index(forKey: c.id) == nil || x.children.matches(c)) { mark(c) }
            }
            markRelaxed(in: e, x.descendants, includeRoot: false)
            if !x.siblings.isEmpty || !x.siblingSubtrees.isEmpty, let parent = e.parent {
                var found = false
                for sib in parent.children where sib.nodeType == .element {
                    if sib == e { found = true; continue }
                    guard found else { continue }
                    if !x.siblings.isEmpty, styles.index(forKey: sib.id) == nil || x.siblings.matches(sib) { mark(sib) }
                    markRelaxed(in: sib, x.siblingSubtrees, includeRoot: true)
                }
            }
        }
    }
}
