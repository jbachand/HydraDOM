import Foundation
import Just

/// The rule lists of `<style>` sheets that script changed through the CSSOM
/// (`sheet.insertRule` / `deleteRule`, CSSOM §6.1.2), so the cascade sees them.
///
/// CSSOM keeps a sheet's rules apart from the element's text: `insertRule` never
/// touches `textContent`, and replacing the child text re-creates the sheet from
/// the new text (HTML §4.2.6 "update a style block"), dropping the CSSOM edits.
/// So an entry holds the text the sheet was parsed from (`baseText`) and the rule
/// list since; it applies only while the element's text is still that text.
///
/// CSS-in-JS libraries in production ("speedy") mode insert every rule this way — emotion (a media site),
/// styled-components, JSS. Before this store the polyfill rebuilt a throw-away sheet on every `document.styleSheets`
/// read and dropped the inserted rule.
///
/// The JS half is `documentAPIsPolyfill`'s CSSOM section; it seeds an entry with
/// `reset` (+ one `insert` per existing rule) on the first edit of a sheet and then
/// forwards each edit (`__rnForm(el, 'sheetReset' | 'sheetInsert' | 'sheetDelete', …)`).
nonisolated final class CSSOMSheetOverrides: @unchecked Sendable {
    static let shared = CSSOMSheetOverrides()

    fileprivate struct Entry {
        @HWeakRef var node: HNode?
        var baseText: String
        var rules: [String]
        var joined: String?
        var disabled = false
    }

    private var entries: [HNodeKey: Entry] = [:]
    struct AdoptedSheet: Hashable {
        let text: String
        let base: URL?

        func parse() -> CSSStyleSheet { CSSParser.parse(text, sourceURL: base) }
    }

    fileprivate struct AdoptedScope {
        @HWeakRef var root: HNode?
        let sheets: [AdoptedSheet]
        let revision: UInt64
    }

    fileprivate struct ShadowAdoption {
        @HWeakRef var document: HNode?
        let revision: UInt64
    }

    private var adopted: [HNodeKey: AdoptedScope] = [:]
    private var shadowAdoptions: [HNodeKey: ShadowAdoption] = [:]
    private var adoptionRevision: UInt64 = 0
    private let lock = NSLock()
    private var generationValue: UInt64 = 0
    /// Bumped by every change to an override or adopted sheet: a host that caches its sheet signature re-reads it
    /// only when this moved (or the DOM's style / link elements changed).
    var generation: UInt64 { lock.lock(); defer { lock.unlock() }; return generationValue }

    func adoptedSheets(in root: HNode) -> [AdoptedSheet] {
        adoptedSheetState(in: root).sheets
    }

    func adoptedSheetState(in root: HNode) -> (sheets: [AdoptedSheet], revision: UInt64) {
        lock.withLock {
            let key = root.hkey
            guard let scope = adopted[key], scope.root == root else { return ([], 0) }
            return (scope.sheets, scope.revision)
        }
    }

    /// The document cascade includes shadow scopes that are absent from its sheet collection.
    func shadowAdoptionRevision(in document: HNode) -> UInt64 {
        lock.withLock {
            guard let entry = shadowAdoptions[document.hkey], entry.document == document else { return 0 }
            return entry.revision
        }
    }

    @discardableResult
    func setAdoptedSheets(_ sheets: [AdoptedSheet], in root: HNode, document: HNode) -> Bool {
        lock.withLock {
            let key = root.hkey
            let previous = adopted[key].flatMap { $0.root == root ? $0.sheets : nil } ?? []
            guard previous != sheets else { return false }
            generationValue &+= 1
            adoptionRevision &+= 1
            adopted = adopted.filter { $0.value.root != nil }
            adopted[key] = sheets.isEmpty ? nil : AdoptedScope(root: root, sheets: sheets, revision: adoptionRevision)
            if root != document {
                shadowAdoptions = shadowAdoptions.filter { $0.value.document != nil }
                shadowAdoptions[document.hkey] = ShadowAdoption(document: document, revision: adoptionRevision)
            }
            return true
        }
    }

    /// The CSS a `<style>` element contributes to the cascade: its CSSOM rule list
    /// when script edited the sheet (and its text is unchanged since), else its text.
    static func cssText(ofStyleElement node: HNode) -> String {
        let raw = node.rawTextDescendants
        return shared.overrideText(for: node, raw: raw) ?? raw
    }

    private func overrideText(for node: HNode, raw: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if entries.isEmpty { return nil }
        let key = node.hkey
        guard var entry = entries[key] else { return nil }
        guard entry.node == node, entry.baseText == raw else {
            // The element's text changed (or the node is gone): the sheet was
            // re-created from the text.
            entries[key] = nil
            return nil
        }
        if entry.disabled { return "" }
        if let joined = entry.joined { return joined }
        let joined = entry.rules.joined(separator: "\n")
        entry.joined = joined
        entries[key] = entry
        return joined
    }

    /// Starts (or restarts) the CSSOM rule list of `node`'s sheet, parsed from `baseText`.
    func reset(_ node: HNode, baseText: String) {
        replace(node, baseText: baseText, rules: [])
    }

    func replace(_ node: HNode, baseText: String, rules: [String]) {
        lock.lock(); defer { lock.unlock() }
        let key = node.hkey
        let disabled = entries[key]?.node == node && entries[key]?.baseText == baseText && entries[key]?.disabled == true
        if let e = entries[key], e.node == node, e.baseText == baseText, e.rules == rules, e.disabled == disabled { return }
        generationValue &+= 1
        entries[key] = Entry(node: node, baseText: baseText, rules: rules, joined: nil, disabled: disabled)
    }

    func setDisabled(_ node: HNode, _ disabled: Bool) {
        let raw = node.rawTextDescendants
        lock.lock(); defer { lock.unlock() }
        generationValue &+= 1
        let key = node.hkey
        if entries[key]?.node != node || entries[key]?.baseText != raw {
            entries[key] = Entry(node: node, baseText: raw, rules: [raw], joined: raw)
        }
        entries[key]?.disabled = disabled
    }

    func remove(_ node: HNode) {
        lock.lock(); defer { lock.unlock() }
        generationValue &+= 1
        entries[node.hkey] = nil
    }

    /// Inserts `rule` at `index` (clamped). Returns false when `node` has no entry.
    @discardableResult
    func insert(_ node: HNode, rule: String, at index: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        generationValue &+= 1
        let key = node.hkey
        guard let count = entries[key]?.rules.count, entries[key]?.node == node else { return false }
        entries[key]?.rules.insert(rule, at: max(0, min(index, count)))
        entries[key]?.joined = nil
        return true
    }

    /// Removes the rule at `index`. Returns false when there is nothing to remove.
    @discardableResult
    func delete(_ node: HNode, at index: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        generationValue &+= 1
        let key = node.hkey
        guard let count = entries[key]?.rules.count, entries[key]?.node == node,
              index >= 0, index < count else { return false }
        entries[key]?.rules.remove(at: index)
        entries[key]?.joined = nil
        return true
    }

    /// New document: no sheet of the previous page survives.
    func reset() {
        lock.lock(); defer { lock.unlock() }
        generationValue &+= 1
        entries.removeAll()
        adopted.removeAll()
        shadowAdoptions.removeAll()
    }

    /// Back/forward cache (BackForwardCache.swift): a frozen page's CSSOM rule lists (CSS-in-JS
    /// `insertRule`s) leave with it and come back at its restore.
    struct Snapshot {
        fileprivate let entries: [HNodeKey: Entry]
        fileprivate let adopted: [HNodeKey: AdoptedScope]
        fileprivate let shadowAdoptions: [HNodeKey: ShadowAdoption]
    }
    func exportState() -> Snapshot {
        lock.withLock { Snapshot(entries: entries, adopted: adopted, shadowAdoptions: shadowAdoptions) }
    }
    func importState(_ s: Snapshot) {
        lock.lock(); defer { lock.unlock() }
        generationValue &+= 1
        for (k, e) in s.entries where e.node != nil { entries[k] = e }
        for (k, scope) in s.adopted where scope.root != nil { adopted[k] = scope }
        for (k, entry) in s.shadowAdoptions where entry.document != nil { shadowAdoptions[k] = entry }
    }
}

nonisolated extension CSSOMSheetOverrides {
    @discardableResult
    func setConstructedStyleSheets(_ changes: [JustAdoptedSheetSnapshot], in root: HNode, document: HNode) -> Bool {
        let sheets = changes.map { sheet in
            let css = sheet.rules.joined(separator: "\n")
            let text = sheet.media.isEmpty ? css : "@media \(sheet.media) {\n\(css)\n}"
            return AdoptedSheet(text: text, base: sheet.baseURL.flatMap { URL(string: $0) })
        }
        return setAdoptedSheets(sheets, in: root, document: document)
    }
}
