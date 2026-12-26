import Foundation
import Synchronization

// MARK: - Shadow DOM style scoping (CSS Scoping 1 §3, Cascade 4 §6.1 "Context")
//
// Shadow roots are engine nodes (`Vendor/JeffJS/.../DOM/DOMNode+Shadow.swift`); the cascade walks the flat tree. This
// file decides which rules reach an element:
//
// * An element in a **shadow tree** S matches only S's own style sheets (the
//   `<style>` elements in S, in tree order) — never the document's. Its
//   selectors match inside S (`CSSMatchContext.shadowHost` = S's host: `:host`,
//   `:host(...)`, `:host-context(...)` reach the host from inside, combinators
//   stop at the host).
// * A **shadow host** H also gets the `:host`-subject rules of its own shadow
//   root, and a **slotted** element N the `::slotted(...)` rules of every slot N
//   is (transitively) assigned to — both from an *inner* context: for normal
//   declarations the outer context wins whatever the specificity, for
//   `!important` ones the inner (Cascade 4 §6.1). They are merged by
//   `mergeInner` in `StyleResolver.computeResolvedStyle` (one-line hooks there).
// * Inheritance follows the flat tree (the resolver's walk), so a slotted
//   element inherits from its slot and a shadow tree's top from its host.
//
// A tree's sheets are parsed once per text (`CSSParser.parse` is memoised) and
// indexed once per distinct set of texts (`StyleRuleIndex`, the same buckets the
// document uses): every Lit instance of a component carries identical `<style>`
// copies. `::part()` and `::before`/`::after` scoping still need dedicated handling
// rules from shadow sheets, `@font-face` / `@keyframes` inside shadow sheets.

/// One shadow tree's rules.
nonisolated final class ShadowStyleScope: @unchecked Sendable {
    let index: StyleRuleIndex
    /// Rules with a selector whose subject compound is `:host`-family (they can
    /// only match the host), with that selector.
    let hostSelectors: [(CSSComplexSelector, CSSRule)]
    /// `::slotted()` selectors (pseudoElement `.slotted`), with their rule.
    let slottedSelectors: [(CSSComplexSelector, CSSRule)]

    init(sheets: [CSSStyleSheet], viewport: CSSViewport) {
        let index = StyleRuleIndex(stylesheets: CSSStyleSheetCollection(sheets: sheets), viewport: viewport)
        self.index = index
        var host: [(CSSComplexSelector, CSSRule)] = []
        var slotted: [(CSSComplexSelector, CSSRule)] = []
        var seen = Set<Int>()
        let all = index.universalRules + index.rulesByTag.values.flatMap { $0 }
            + index.rulesByClass.values.flatMap { $0 } + index.rulesByID.values.flatMap { $0 }
        for rule in all where seen.insert(rule.sourceOrder).inserted {
            for selector in rule.selectorList.selectors {
                if selector.pseudoElement == .slotted { slotted.append((selector, rule)); continue }
                guard selector.pseudoElement == nil, let subject = selector.parts.last?.selector else { continue }
                if subject.components.contains(where: {
                    switch $0 { case .pseudoHost, .pseudoHostContext: return true; default: return false }
                }) { host.append((selector, rule)) }
            }
        }
        self.hostSelectors = host
        self.slottedSelectors = slotted
    }

    /// The tree's rules that can match `node` (id / class / tag / universal
    /// buckets), in cascade order.
    func candidates(for node: HNode) -> [CSSRule] {
        var out: [CSSRule] = []
        if let id = node.idAttribute, let r = index.rulesByID[id] { out.append(contentsOf: r) }
        for cls in node.classList { if let r = index.rulesByClass[cls] { out.append(contentsOf: r) } }
        if let r = index.rulesByTag[node.lowercasedTagName ?? ""] { out.append(contentsOf: r) }
        out.append(contentsOf: index.universalRules)
        // One entry per rule (a rule filed under two of the node's classes), in order.
        var seen = Set<Int>()
        out = out.filter { seen.insert($0.sourceOrder).inserted }
        out.sort { $0.sourceOrder < $1.sourceOrder }
        return out
    }
}

/// What `computeResolvedStyle` needs for one element.
nonisolated struct ShadowScopedRules {
    /// The element is in a shadow tree: these replace the document candidates.
    var treeCandidates: [CSSRule]?
    /// The match context for the element's own tree's rules.
    var treeContext: CSSMatchContext = .none
    /// `:host` / `::slotted()` declarations (inner context), sorted by
    /// (specificity, order) within themselves.
    var innerNormal: [(CSSSpecificity, Int, CSSDeclaration)] = []
    var innerImportant: [(CSSSpecificity, Int, CSSDeclaration)] = []

    /// Cascade 4 §6.1: normal — inner context first (lowest); important —
    /// inner context last (highest).
    func mergeInner(normal: inout [(CSSSpecificity, Int, CSSDeclaration)],
                    important: inout [(CSSSpecificity, Int, CSSDeclaration)]) {
        if !innerNormal.isEmpty { normal = innerNormal + normal }
        if !innerImportant.isEmpty { important += innerImportant }
    }
}

nonisolated enum ShadowStyleScopes {
    private struct ViewportKey: Hashable {
        let width: Double
        let height: Double
        let layoutWidth: Double
        let layoutHeight: Double
        let dark: Bool
        let reducedMotion: Bool
        let scale: Double

        init(_ viewport: CSSViewport) {
            width = viewport.width
            height = viewport.height
            layoutWidth = viewport.layoutWidth
            layoutHeight = viewport.layoutHeight
            dark = viewport.colorScheme == .dark
            reducedMotion = viewport.prefersReducedMotion
            scale = viewport.devicePixelRatio
        }
    }

    /// Scopes by the texts of their sheets (+ viewport).
    private static let byText = Mutex<[Int: ShadowStyleScope]>([:])
    private static let byRoot = Mutex<[UUID: (epoch: UInt64, adoption: UInt64, viewport: ViewportKey, key: Int)]>([:])

    /// The `<style>` texts of a shadow tree, in tree order (not entering nested
    /// shadow roots, which are separate trees). Iterative.
    static func styleTexts(of root: HNode) -> [String] {
        var texts: [String] = []
        var stack: [HNode] = root.children.reversed()
        while let n = stack.popLast() {
            if n.nodeType == .element, n.tagName == "style", n.isHTMLNamespace {
                texts.append(CSSOMSheetOverrides.cssText(ofStyleElement: n))
                continue
            }
            let kids = n.children
            if !kids.isEmpty { stack.append(contentsOf: kids.reversed()) }
        }
        return texts
    }

    static func scope(for root: HNode, viewport: CSSViewport) -> ShadowStyleScope? {
        let epoch = HNode.selectorEpoch
        let adopted = CSSOMSheetOverrides.shared.adoptedSheetState(in: root)
        let viewportKey = ViewportKey(viewport)
        if let hit = byRoot.withLock({ $0[root.id] }), hit.epoch == epoch, hit.adoption == adopted.revision,
           hit.viewport == viewportKey,
           let scope = byText.withLock({ $0[hit.key] }) {
            return scope
        }
        let texts = styleTexts(of: root)
        var h = Hasher()
        h.combine(texts)
        h.combine(adopted.sheets)
        h.combine(viewportKey)
        let key = h.finalize()
        byRoot.withLock { $0[root.id] = (epoch, adopted.revision, viewportKey, key) }
        if let scope = byText.withLock({ $0[key] }) { return scope }
        let sheets = texts.map { CSSParser.parse($0) } + adopted.sheets.map { $0.parse() }
        let scope = ShadowStyleScope(sheets: sheets, viewport: viewport)
        byText.withLock {
            if $0.count > 256 { $0.removeAll(keepingCapacity: true) }
            $0[key] = scope
        }
        return scope
    }

    /// Navigation / teardown.
    static func reset() {
        byText.withLock { $0.removeAll() }
        byRoot.withLock { $0.removeAll() }
    }
}

extension StyleResolver {

    /// The shadow-scoping part of `node`'s cascade (nil: a document-tree
    /// element that is neither a host nor slotted — the plain path).
    func shadowScopedRules(for node: HNode) -> ShadowScopedRules? {
        guard HNode.anyShadowRoots, node.nodeType == .element else { return nil }
        let viewport = scopingViewport
        var result = ShadowScopedRules()
        var touched = false

        // Its own tree.
        if let root = node.containingShadowRoot {
            touched = true
            if let scope = ShadowStyleScopes.scope(for: root, viewport: viewport) {
                result.treeCandidates = scope.candidates(for: node)
            } else {
                result.treeCandidates = []
            }
            result.treeContext = CSSMatchContext(scope: nil, shadowHost: root.shadowHost)
        }

        // `:host` rules of its own shadow root.
        if let own = node.shadowRoot, let scope = ShadowStyleScopes.scope(for: own, viewport: viewport),
           !scope.hostSelectors.isEmpty {
            touched = true
            let context = CSSMatchContext(scope: nil, shadowHost: node)
            for (selector, rule) in scope.hostSelectors
            where CSSSelectorMatcher.matches(selector, node: node, context: context)
                && (!rule.hasContainerQueries || containerQueriesMatch(rule, node: node)) {
                Self.appendScoped(rule, selector, into: &result)
            }
        }

        // `::slotted()` rules of each slot it is (transitively) assigned to.
        var slot = node.assignedSlotNode
        var hops = 0
        while let l = slot, hops < 32 {
            hops += 1
            touched = true
            if let tree = l.containingShadowRoot, let scope = ShadowStyleScopes.scope(for: tree, viewport: viewport),
               !scope.slottedSelectors.isEmpty {
                let slotContext = CSSMatchContext(scope: nil, shadowHost: tree.shadowHost)
                for (selector, rule) in scope.slottedSelectors {
                    guard let subject = selector.parts.last?.selector else { continue }
                    var argument: [CSSComplexSelector] = []
                    for c in subject.components { if case .slottedArgument(let a) = c { argument = a } }
                    guard argument.contains(where: { CSSSelectorMatcher.matches($0, node: node) }),
                          CSSSelectorMatcher.matches(selector, node: l, context: slotContext),
                          !rule.hasContainerQueries || containerQueriesMatch(rule, node: node) else { continue }
                    Self.appendScoped(rule, selector, into: &result)
                }
            }
            slot = l.assignedSlotNode
        }

        guard touched else { return nil }
        result.innerNormal.sort { ($0.0, $0.1) < ($1.0, $1.1) }
        result.innerImportant.sort { ($0.0, $0.1) < ($1.0, $1.1) }
        return result
    }

    private static func appendScoped(_ rule: CSSRule, _ selector: CSSComplexSelector, into result: inout ShadowScopedRules) {
        let specificity = CSSSpecificity.calculate(for: selector)
        for decl in rule.declarations {
            if decl.isImportant { result.innerImportant.append((specificity, rule.sourceOrder, decl)) }
            else { result.innerNormal.append((specificity, rule.sourceOrder, decl)) }
        }
    }
}
