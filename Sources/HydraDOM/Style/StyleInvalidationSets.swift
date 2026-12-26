import Foundation

// MARK: - Invalidation sets (perf fix: invalidation sets)
//
// Which elements a DOM change can restyle, from what the author selectors say about it, built once per stylesheet set
// (per sheet, merged on the resolver's rule index: `StyleRuleIndex.invalidationSets`). The model's keyed invalidation
// (`KeyedStyleInvalidation`, renderengine.swift) used a single bit per class / id / attribute ("tested left of a
// combinator") and restyled the element's whole subtree for it: a class flip on `<html>` restyled 944 of 1 165 elements
// of a product site fixture, a measuring `<div>` appended to `<html>` 1 149 (`li:last-child span` somewhere makes every
// shifted child's subtree "structural"), a `<span>` appended to `<body>` 983.
//
// Blink's / WebKit's model (`RuleFeatureSet`, `InvalidationSet`): for every
// simple selector K (class, id, attribute name) in a compound that is not the
// subject, record which elements a change of K on an element E can reach —
// the *reach* follows the combinators from K's compound to the subject:
//
//   `.k > x`   children of E            `.k x`, `.k > y x`   descendants of E
//   `.k + x`   following siblings of E  `.k ~ y x`           following siblings' subtrees
//
// — and a *feature* of the subject compound every match must carry (its id,
// else its first class, else an attribute name, else its tag; the union over
// the alternatives of a subject `:is()` / `:where()`; `*` / pseudo-classes only
// = every element in reach, "whole"). A change of K then restyles E (when K is
// tested anywhere, as before) plus the elements in each reach that carry one
// of the features. An element without any of them cannot start or stop
// matching those selectors, whatever K does.
//
// Structural pseudo-classes (`:first-child`, `:nth-*`, `:last-*`, `:only-*`,
// `:empty`) have no key the change touches — the element's *position* moved.
// They are recorded per *anchor feature* (the features of the compound that
// holds the pseudo-class): a child-list change restyles a shifted child only
// when it carries an anchor feature, and only the reach of the matching
// entries (`li:last-child span`: the spans under a shifted `li`, not the whole
// subtree of `<body>` when a `<span>` is appended to it).
//
// A child-list change also gives the elements after it new preceding siblings:
// `siblingCombinator` is every reach that starts at a compound left of a `+` /
// `~`, with its subject features.
//
// Anything inside `:has()` keeps the old handling (the element's subtree plus
// its ancestors, `hasInside`), and keys inside `:nth-child(… of S)` restyle
// every sibling's subtree (`siblingsOfParent`). Case: keys are stored as
// written; quirks-mode documents (ASCII case-insensitive classes / ids) do not
// use the sets (`KeyedStyleInvalidation.Inputs.sets == nil`).

/// Simple-selector features an element must carry for a selector's subject
/// compound to match it (any one of them), or `whole` (every element).
nonisolated struct StyleInvalidationFeatures: Sendable, Equatable {
    var whole = false
    var ids = Set<String>()
    var classes = Set<String>()
    var tags = Set<String>()
    var attributes = Set<String>()

    static let everything: StyleInvalidationFeatures = {
        var f = StyleInvalidationFeatures()
        f.whole = true
        return f
    }()

    var isEmpty: Bool { !whole && ids.isEmpty && classes.isEmpty && tags.isEmpty && attributes.isEmpty }

    mutating func formUnion(_ o: StyleInvalidationFeatures) {
        if whole { return }
        if o.whole { self = .everything; return }
        ids.formUnion(o.ids)
        classes.formUnion(o.classes)
        tags.formUnion(o.tags)
        attributes.formUnion(o.attributes)
    }

    /// Whether `n` carries one of the features.
    func matches(_ n: HNode) -> Bool {
        if whole { return true }
        if !tags.isEmpty, let t = n.lowercasedTagName, tags.contains(t) { return true }
        if !ids.isEmpty, let i = n.attributeValue("id"), ids.contains(i) { return true }
        if !classes.isEmpty, n.attributeValue("class") != nil {
            for c in n.classList where classes.contains(c) { return true }
        }
        if !attributes.isEmpty {
            for name in n.attributes.keys where attributes.contains(name.lowercased()) { return true }
        }
        return false
    }

    /// The features of one compound: its id, else its first class, else its
    /// first attribute name, else its tag; else the union of what every
    /// alternative of an `:is()` / `:where()` subject requires; else `whole`.
    static func of(_ compound: CSSCompoundSelector) -> StyleInvalidationFeatures {
        var id: String?, cls: String?, attr: String?, tag: String?
        var alternatives: [CSSComplexSelector]?
        for component in compound.components {
            switch component {
            case .id(let v): if id == nil { id = v }
            case .className(let c): if cls == nil { cls = c }
            case .attribute(let name, _, _, _): if attr == nil { attr = name.lowercased() }
            case .element(let t): tag = t.lowercased()
            case .pseudoMatchesAny(let list), .pseudoWhere(let list): if alternatives == nil { alternatives = list }
            default: break
            }
        }
        var f = StyleInvalidationFeatures()
        if let id { f.ids.insert(id); return f }
        if let cls { f.classes.insert(cls); return f }
        if let attr { f.attributes.insert(attr); return f }
        if let tag, tag != "*" { f.tags.insert(tag); return f }
        if let alternatives, !alternatives.isEmpty {
            for alt in alternatives {
                guard let subject = alt.parts.last else { return .everything }
                let g = of(subject.selector)
                if g.whole { return .everything }
                f.formUnion(g)
            }
            return f
        }
        return .everything
    }
}

/// Where a change on element E can make a selector's subject match differently.
nonisolated enum StyleInvalidationReach: Sendable {
    case selfOnly, children, descendants, siblings, siblingSubtrees

    /// Moving one combinator to the right (towards the subject).
    func then(_ c: CSSCombinator?) -> StyleInvalidationReach {
        let sibling = c == .adjacentSibling || c == .generalSibling
        switch self {
        case .selfOnly: return sibling ? .siblings : (c == .child ? .children : .descendants)
        case .children: return sibling ? .children : .descendants
        case .descendants: return .descendants
        case .siblings: return sibling ? .siblings : .siblingSubtrees
        case .siblingSubtrees: return .siblingSubtrees
        }
    }
}

/// The selectors a key K is tested in (top level, not nested), each with K removed from its compound ("relaxed"), filed
/// by their subject feature like the rule index. An element whose matched rules a change of K can alter matches the
/// selector either with K or without it, so it matches the relaxed one; an element that does not cannot change
/// (WebKit's `Invalidator` runs the invalidation `RuleSet` on each candidate the same way). This is what keeps
/// `.client-js body .ambox div` from restyling every `div` of a reference site when `<html>`'s class flips: only divs
/// under an `.ambox` match the relaxed form, and the ancestor filter rejects the rest in O(1).
nonisolated struct StyleRelaxedSelectors: Sendable {
    var any: [CSSComplexSelector] = []
    var byID: [String: [CSSComplexSelector]] = [:]
    var byClass: [String: [CSSComplexSelector]] = [:]
    var byTag: [String: [CSSComplexSelector]] = [:]
    var byAttribute: [String: [CSSComplexSelector]] = [:]
    var isEmpty = true

    mutating func add(_ selector: CSSComplexSelector) {
        guard let subject = selector.parts.last else { return }
        isEmpty = false
        let f = StyleInvalidationFeatures.of(subject.selector)
        if f.whole { any.append(selector); return }
        for k in f.ids { byID[k, default: []].append(selector) }
        for k in f.classes { byClass[k, default: []].append(selector) }
        for k in f.tags { byTag[k, default: []].append(selector) }
        for k in f.attributes { byAttribute[k, default: []].append(selector) }
    }

    mutating func formUnion(_ o: StyleRelaxedSelectors) {
        guard !o.isEmpty else { return }
        isEmpty = false
        any.append(contentsOf: o.any)
        for (k, v) in o.byID { byID[k, default: []].append(contentsOf: v) }
        for (k, v) in o.byClass { byClass[k, default: []].append(contentsOf: v) }
        for (k, v) in o.byTag { byTag[k, default: []].append(contentsOf: v) }
        for (k, v) in o.byAttribute { byAttribute[k, default: []].append(contentsOf: v) }
    }

    /// Some relaxed selector matches `n` (in the current DOM).
    func matches(_ n: HNode) -> Bool {
        guard !isEmpty else { return false }
        func test(_ list: [CSSComplexSelector]?) -> Bool {
            guard let list else { return false }
            for sel in list where CSSSelectorMatcher.matches(sel, node: n) { return true }
            return false
        }
        if test(any) { return true }
        if !byTag.isEmpty, let t = n.lowercasedTagName, test(byTag[t]) { return true }
        if !byID.isEmpty, let i = n.attributeValue("id"), test(byID[i]) { return true }
        if !byClass.isEmpty, n.attributeValue("class") != nil {
            for c in n.classList where test(byClass[c]) { return true }
        }
        if !byAttribute.isEmpty {
            for name in n.attributes.keys where test(byAttribute[name.lowercased()]) { return true }
        }
        return false
    }

    /// `complex` with `component` removed from compound `index` (an empty
    /// compound becomes `*`).
    static func relaxed(_ complex: CSSComplexSelector, compound index: Int,
                        removing keep: (CSSSelectorComponent) -> Bool) -> CSSComplexSelector {
        var parts = complex.parts
        var comps = parts[index].selector.components.filter(keep)
        if comps.isEmpty { comps = [.universal] }
        parts[index] = CSSComplexSelector.Part(combinator: parts[index].combinator,
                                               selector: CSSCompoundSelector(components: comps))
        return CSSComplexSelector(parts: parts, pseudoElement: complex.pseudoElement)
    }
}

/// What a relaxed selector set reaches from E: elements in each reach that
/// match one of the reach's relaxed selectors.
nonisolated struct StyleRelaxedReaches: Sendable {
    var children = StyleRelaxedSelectors()
    var descendants = StyleRelaxedSelectors()
    var siblings = StyleRelaxedSelectors()
    var siblingSubtrees = StyleRelaxedSelectors()

    var isEmpty: Bool { children.isEmpty && descendants.isEmpty && siblings.isEmpty && siblingSubtrees.isEmpty }

    mutating func add(_ reach: StyleInvalidationReach, _ selector: CSSComplexSelector) {
        switch reach {
        case .selfOnly: break
        case .children: children.add(selector)
        case .descendants: descendants.add(selector)
        case .siblings: siblings.add(selector)
        case .siblingSubtrees: siblingSubtrees.add(selector)
        }
    }

    mutating func formUnion(_ o: StyleRelaxedReaches) {
        guard !o.isEmpty else { return }
        children.formUnion(o.children)
        descendants.formUnion(o.descendants)
        siblings.formUnion(o.siblings)
        siblingSubtrees.formUnion(o.siblingSubtrees)
    }
}

/// What a change on E restyles besides E: the elements in each reach that carry
/// one of the features, or (`exact`) match a relaxed selector of the reach.
nonisolated struct StyleInvalidationSet: Sendable {
    /// E itself can be the subject (structural sets; keyed sets mark E anyway).
    var selfMatch = false
    var children = StyleInvalidationFeatures()
    var descendants = StyleInvalidationFeatures()
    var siblings = StyleInvalidationFeatures()
    var siblingSubtrees = StyleInvalidationFeatures()
    /// Tested inside `:has()`: E's subtree (and, by the caller, its ancestors).
    var hasInside = false
    /// Tested inside `:nth-child(… of S)`: every sibling's subtree.
    var siblingsOfParent = false
    /// Top-level selectors (K in a compound of the selector itself): matched
    /// in their relaxed form instead of by feature.
    var exact = StyleRelaxedReaches()

    var isEmpty: Bool {
        !selfMatch && !hasInside && !siblingsOfParent && children.isEmpty && descendants.isEmpty
            && siblings.isEmpty && siblingSubtrees.isEmpty && exact.isEmpty
    }

    mutating func add(_ reach: StyleInvalidationReach, _ f: StyleInvalidationFeatures) {
        switch reach {
        case .selfOnly: selfMatch = true
        case .children: children.formUnion(f)
        case .descendants: descendants.formUnion(f)
        case .siblings: siblings.formUnion(f)
        case .siblingSubtrees: siblingSubtrees.formUnion(f)
        }
    }

    mutating func formUnion(_ o: StyleInvalidationSet) {
        selfMatch = selfMatch || o.selfMatch
        hasInside = hasInside || o.hasInside
        siblingsOfParent = siblingsOfParent || o.siblingsOfParent
        children.formUnion(o.children)
        descendants.formUnion(o.descendants)
        siblings.formUnion(o.siblings)
        siblingSubtrees.formUnion(o.siblingSubtrees)
        exact.formUnion(o.exact)
    }
}

/// Invalidation sets keyed by the anchor's features (structural pseudo-classes):
/// an element's entry is the union of the sets of every feature it carries.
nonisolated struct StyleAnchoredInvalidationSets: Sendable {
    var any = StyleInvalidationSet()
    var byID: [String: StyleInvalidationSet] = [:]
    var byClass: [String: StyleInvalidationSet] = [:]
    var byTag: [String: StyleInvalidationSet] = [:]
    var byAttribute: [String: StyleInvalidationSet] = [:]
    var isEmpty = true

    mutating func add(anchor: StyleInvalidationFeatures, _ build: (inout StyleInvalidationSet) -> Void) {
        isEmpty = false
        if anchor.whole { build(&any); return }
        for k in anchor.ids { build(&byID[k, default: StyleInvalidationSet()]) }
        for k in anchor.classes { build(&byClass[k, default: StyleInvalidationSet()]) }
        for k in anchor.tags { build(&byTag[k, default: StyleInvalidationSet()]) }
        for k in anchor.attributes { build(&byAttribute[k, default: StyleInvalidationSet()]) }
    }

    mutating func formUnion(_ o: StyleAnchoredInvalidationSets) {
        guard !o.isEmpty else { return }
        isEmpty = false
        any.formUnion(o.any)
        for (k, v) in o.byID { byID[k, default: StyleInvalidationSet()].formUnion(v) }
        for (k, v) in o.byClass { byClass[k, default: StyleInvalidationSet()].formUnion(v) }
        for (k, v) in o.byTag { byTag[k, default: StyleInvalidationSet()].formUnion(v) }
        for (k, v) in o.byAttribute { byAttribute[k, default: StyleInvalidationSet()].formUnion(v) }
    }

    /// The union of the entries `n` matches (nil: none).
    func entry(for n: HNode) -> StyleInvalidationSet? {
        guard !isEmpty else { return nil }
        var out: StyleInvalidationSet? = any.isEmpty ? nil : any
        func take(_ s: StyleInvalidationSet?) {
            guard let s else { return }
            if out == nil { out = s } else { out!.formUnion(s) }
        }
        if !byTag.isEmpty, let t = n.lowercasedTagName { take(byTag[t]) }
        if !byID.isEmpty, let i = n.attributeValue("id") { take(byID[i]) }
        if !byClass.isEmpty, n.attributeValue("class") != nil { for c in n.classList { take(byClass[c]) } }
        if !byAttribute.isEmpty { for name in n.attributes.keys { take(byAttribute[name.lowercased()]) } }
        return out
    }
}

/// The invalidation sets of a set of rules (see the file comment).
nonisolated struct StyleInvalidationSets: Sendable {
    var classes: [String: StyleInvalidationSet] = [:]
    var ids: [String: StyleInvalidationSet] = [:]
    /// Lowercased attribute names.
    var attributes: [String: StyleInvalidationSet] = [:]
    /// `:first-child`, `:nth-child`, `:*-of-type` from the start, `:only-*`.
    var structuralFromStart = StyleAnchoredInvalidationSets()
    /// `:last-child`, `:nth-last-*`, `:last-of-type`, `:only-*`.
    var structuralFromEnd = StyleAnchoredInvalidationSets()
    var empty = StyleAnchoredInvalidationSets()
    /// Reaches starting at a compound left of `+` / `~` (a child-list change
    /// gives the elements after it new preceding siblings).
    var siblingCombinator = StyleInvalidationSet()
    /// Inside some `:has()` argument: `:empty` (a text-only child change can
    /// flip it) / an interaction pseudo-class (`:hover`, `:focus-visible`,
    /// `:target`, …: host state) / any other pseudo-class (`:checked`,
    /// `:disabled`, `:lang()`, `:link`, …: they read attributes). Classes, ids
    /// and attribute names inside `:has()` are `hasInside` in their keyed sets.
    var hasUsesEmpty = false
    var hasUsesInteraction = false
    var hasUsesState = false

    init() {}

    init(rules: [CSSRule]) {
        for rule in rules { add(rule) }
    }

    mutating func formUnion(_ o: StyleInvalidationSets) {
        for (k, v) in o.classes { classes[k, default: StyleInvalidationSet()].formUnion(v) }
        for (k, v) in o.ids { ids[k, default: StyleInvalidationSet()].formUnion(v) }
        for (k, v) in o.attributes { attributes[k, default: StyleInvalidationSet()].formUnion(v) }
        structuralFromStart.formUnion(o.structuralFromStart)
        structuralFromEnd.formUnion(o.structuralFromEnd)
        empty.formUnion(o.empty)
        siblingCombinator.formUnion(o.siblingCombinator)
        hasUsesEmpty = hasUsesEmpty || o.hasUsesEmpty
        hasUsesState = hasUsesState || o.hasUsesState
        hasUsesInteraction = hasUsesInteraction || o.hasUsesInteraction
    }

    mutating func add(_ rule: CSSRule) {
        for complex in rule.selectorList.selectors {
            scan(complex, then: [], subject: nil, anchorFallback: nil, context: .plain, topLevel: true)
        }
    }

    private enum Context { case plain, has, nthOf }

    /// The attributes a state pseudo-class reads (`StyleResolver` /
    /// `CSSSelectorMatcher`: form-control state lives in the attributes).
    static func attributesRead(by c: CSSSelectorComponent) -> [String] {
        switch c {
        case .pseudoDisabled, .pseudoEnabled: return ["disabled"]
        case .pseudoChecked: return ["checked", "selected"]
        case .pseudoRequired, .pseudoOptional: return ["required"]
        case .pseudoReadOnly, .pseudoReadWrite: return ["readonly", "disabled", "contenteditable"]
        case .pseudoPlaceholderShown: return ["placeholder", "value"]
        case .pseudoLink, .pseudoAnyLink: return ["href"]
        default: return []
        }
    }

    static func sameKind(_ a: CSSSelectorComponent, _ b: CSSSelectorComponent) -> Bool {
        String(describing: a) == String(describing: b)
    }

    /// Attributes whose change the sets cover through `attributesRead`.
    static let pseudoClassKeyedAttributes: Set<String> = [
        "disabled", "checked", "selected", "required", "readonly", "contenteditable", "placeholder", "value", "href"
    ]

    /// `then`: the combinators from this (nested) complex's subject to the
    /// outermost subject. `subject`: the outermost subject's features when
    /// known (nil: this complex's subject is the outermost subject and no
    /// outer feature narrows it — use its own subject compound's).
    /// `HYDRADOM_STYLE_HAS_STRUCTURAL_LEGACY=1`: a structural pseudo-class inside a
    /// subject-compound `:has()` restyles each shifted child's subtree, as before (A/B).
    nonisolated(unsafe) static var hasStructuralLegacy = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_HAS_STRUCTURAL_LEGACY"] == "1"

    /// `hasAtSubject`: inside a `:has()` argument whose `:has()` sits in the
    /// outermost subject compound (its anchors are the elements it styles).
    private mutating func scan(_ complex: CSSComplexSelector, then: [CSSCombinator?],
                               subject: StyleInvalidationFeatures?,
                               anchorFallback: StyleInvalidationFeatures?, context: Context,
                               topLevel: Bool = false, hasAtSubject: Bool = false) {
        let parts = complex.parts
        guard let last = parts.last else { return }
        let f = subject ?? StyleInvalidationFeatures.of(last.selector)
        for (i, part) in parts.enumerated() {
            // Reach from an element matched by compound i to the outermost subject.
            var reach = StyleInvalidationReach.selfOnly
            var rightCombinators: [CSSCombinator?] = []
            if i < parts.count - 1 { for p in parts[(i + 1)...] { rightCombinators.append(p.combinator) } }
            rightCombinators.append(contentsOf: then)
            for c in rightCombinators { reach = reach.then(c) }
            let atOuterSubject = rightCombinators.isEmpty
            var anchor = StyleInvalidationFeatures.of(part.selector)
            if anchor.whole, i == parts.count - 1, let anchorFallback { anchor = anchorFallback }
            // Nested complexes: their subject is the element compound i matches.
            let nestedThen = rightCombinators
            let nestedSubject: StyleInvalidationFeatures? = atOuterSubject ? (f.whole ? nil : f) : f
            let nestedAnchor: StyleInvalidationFeatures? = anchor.whole ? nil : anchor
            func keyed(_ table: inout [String: StyleInvalidationSet], _ key: String,
                       _ keep: (CSSSelectorComponent) -> Bool) {
                switch context {
                case .has: table[key, default: StyleInvalidationSet()].hasInside = true
                case .nthOf: table[key, default: StyleInvalidationSet()].siblingsOfParent = true
                case .plain:
                    if reach == .selfOnly {
                        if table[key] == nil { table[key] = StyleInvalidationSet() }
                    } else if topLevel {
                        table[key, default: StyleInvalidationSet()].exact.add(
                            reach, StyleRelaxedSelectors.relaxed(complex, compound: i, removing: keep))
                    } else {
                        table[key, default: StyleInvalidationSet()].add(reach, f)
                    }
                }
            }
            func structural(_ table: inout StyleAnchoredInvalidationSets) {
                // Style perf fix: a structural pseudo-class inside a `:has()` of the subject compound (search results
                // page: `.dF3vjf:has(>:only-child>.Jd31eb)`) can only flip that `:has()` on an ancestor of the shifted
                // child, and the anchor *is* the styled element: `KeyedStyleInvalidation` already marks the changed
                // parent and its ancestors for `:has()` (`includeHasAncestors`). Recording `hasInside` restyled every
                // shifted child's whole subtree — a `<script>` appended to `<body>` restyled 975–1 267 elements per
                // forced flush.
                if context == .has, hasAtSubject, !Self.hasStructuralLegacy { return }
                table.add(anchor: anchor) { set in
                    switch context {
                    case .has, .nthOf: set.hasInside = true
                    case .plain: set.add(reach, f)
                    }
                }
            }
            if i < parts.count - 1, let next = parts[i + 1].combinator,
               next == .adjacentSibling || next == .generalSibling, context == .plain {
                siblingCombinator.add(reach, f)
            }
            for component in part.selector.components {
                switch component {
                case .className(let c):
                    keyed(&classes, c) { if case .className(let x) = $0, x == c { return false }; return true }
                case .id(let v):
                    keyed(&ids, v) { if case .id(let x) = $0, x == v { return false }; return true }
                case .attribute(let name, _, _, _):
                    let lower = name.lowercased()
                    keyed(&attributes, lower) {
                        if case .attribute(let x, _, _, _) = $0, x.lowercased() == lower { return false }
                        return true
                    }
                case .pseudoMatchesAny(let list), .pseudoWhere(let list), .pseudoNot(let list):
                    for inner in list {
                        scan(inner, then: nestedThen, subject: nestedSubject, anchorFallback: nestedAnchor, context: context,
                             hasAtSubject: hasAtSubject)
                    }
                case .pseudoHas(let has):
                    for inner in has.selectors {
                        scan(inner, then: nestedThen, subject: nestedSubject, anchorFallback: nil, context: .has,
                             hasAtSubject: context == .plain && nestedThen.isEmpty)
                    }
                case .pseudoNthChild(_, _, let of):
                    structural(&structuralFromStart)
                    of?.forEach { scan($0, then: nestedThen, subject: nestedSubject, anchorFallback: nil, context: .nthOf) }
                case .pseudoNthLastChild(_, _, let of):
                    structural(&structuralFromEnd)
                    of?.forEach { scan($0, then: nestedThen, subject: nestedSubject, anchorFallback: nil, context: .nthOf) }
                case .pseudoFirstChild, .pseudoFirstOfType, .pseudoNthOfType:
                    structural(&structuralFromStart)
                case .pseudoLastChild, .pseudoLastOfType, .pseudoNthLastOfType:
                    structural(&structuralFromEnd)
                case .pseudoOnlyChild, .pseudoOnlyOfType:
                    structural(&structuralFromStart)
                    structural(&structuralFromEnd)
                case .pseudoEmpty:
                    structural(&empty)
                    if context == .has { hasUsesEmpty = true }
                case .element, .universal, .pseudoElementMarker, .neverMatches, .unsupported, .pseudoScope:
                    break
                case .pseudoHover, .pseudoActive, .pseudoFocus, .pseudoFocusVisible, .pseudoFocusWithin,
                     .pseudoTarget, .pseudoTargetWithin:
                    if context == .has { hasUsesInteraction = true }
                default:
                    if context == .has { hasUsesState = true }
                    // Pseudo-classes that read an attribute are keyed on it
                    // (`button:disabled .icon`, `:checked + label`), so a change
                    // of that attribute reaches their subjects like `[disabled]`.
                    for name in Self.attributesRead(by: component) {
                        keyed(&attributes, name) { !Self.sameKind($0, component) }
                    }
                }
            }
        }
    }
}
