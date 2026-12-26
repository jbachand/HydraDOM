import Foundation
import Synchronization

/// Form control state that is not a content attribute (HTML §4.10.5.4 "dirty value flag", §4.10.5.1.15 "checkedness" /
/// "dirty checkedness flag", §4.10.10.1 option "selectedness" / "dirtiness").
///
/// **The model.** Every native reader of a control — the renderer (text field text, checkbox glyph, select label), the
/// selector engine (`:checked`, `:placeholder-shown`, `:default`, `Vendor/JeffJS` `CSSSelector.matchesChecked`), the
/// host's form submission (`PageEngine.collectFormControls`) — reads `node.attributes["value" | "checked" |
/// "selected"]`. Those three entries therefore hold the control's **state** (current value, checkedness, selectedness).
/// As long as the state equals the content attribute nothing else exists. When they diverge (script set `.value` /
/// `.checked`, the user typed, a radio in the group got checked) the true **content attribute** moves into
/// `shadow[name]` here, and the page-visible attribute APIs (`getAttribute`, `hasAttribute`, `getAttributeNames`, the
/// JSC serialiser) read it from there (`contentAttribute`). The JS side of the IDL (`interactionPolyfill` in
/// `ScriptEngine.swift`) reaches this store through `__rnForm(el, op, …)` on both engines.
///
/// A `<textarea>` keeps its raw value (once dirty) in `attributes["value"]` (what the
/// renderer already reads before the child text), with the `value` content attribute
/// — which a textarea does not have — shadowed as absent.
///
/// **Just's tree (`HYDRADOM_JUST_TREE`, the HydraDOM package's default build).** There a node's attributes *are* the
/// live tree's content attributes, which Just's own DOM reads (`getAttribute`, `defaultValue`, `defaultChecked`,
/// reset), and Just keeps the control state itself. So the state is never written into the node: `setState` keeps
/// it in `Entry.overlay`, and the renderer-facing reads of the Just-tree `HNode` (`attributes`, `attributeValue`,
/// `hasAttributeValue`, JustTree/JustTreeNode.swift) answer "value" / "checked" / "selected" from the overlay while
/// one exists. Attribute selectors (`[value]`) and `:default` read the content attribute (`contentAttributeValue`),
/// as WebKit; `:checked` / `:placeholder-shown` read the state. The overlay lives until `resetControl` (Just's state
/// stays dirty until its reset too) or, for a clean control, a content write (`afterContentWrite`). Hot path:
/// `overlayCount` (an atomic, nodes with an overlay) is read before any lock, and only the three names look further.
/// `HYDRADOM_JUSTTREE_FORM_OVERLAY_LEGACY=1` = the DOMNode model on Just's tree (state written into the attributes).
nonisolated final class FormControlState {
    static let shared = FormControlState()

    struct TextSelectionUpdate {
        let offsets: NSRange
        let value: String
        let revision: UInt64
    }

    struct Entry {
        var textSelection: TextSelectionUpdate?

        /// name → the content attribute while the state entry in `attributes` differs
        /// (`nil` value = attribute absent).
        var shadow: [String: String?] = [:]
        /// Names whose dirty flag is set ("value", "checked", "selected").
        var dirty: Set<String> = []
        /// A select whose selection lives in the page's engine (Just): the option the control shows
        /// (`.some(nil)` = none). Set from `formValueDidChange`, so no option attribute is rewritten.
        var shownOption: UUID?? = nil
        /// Just's tree only (`usesOverlay`): name → the control's state (`nil` value = absent), read in place of
        /// the node's content attribute by the Just-tree `HNode`'s renderer-facing reads.
        var overlay: [String: String?] = [:]
        /// A select whose selection lives in the page's engine (Just): every option it has selected, for an option's
        /// `:checked` (`isSelected(_:in:)`). Set from `formValueDidChange` with `shownOption`; cleared by reset.
        var selectedOptions: Set<UUID>? = nil

        var isEmpty: Bool {
            shadow.isEmpty && dirty.isEmpty && textSelection == nil && shownOption == nil && overlay.isEmpty
                && selectedOptions == nil
        }
    }

    private var entries: [UUID: Entry] = [:]
    private var selectionRevision: UInt64 = 0
    fileprivate let lock = NSLock()

    /// The names whose state lives in `attributes`.
    static let stateNames: Set<String> = ["value", "checked", "selected"]

    /// Nodes with a non-empty `Entry.overlay` (Just's tree). Read without the lock by the node's attribute reads:
    /// zero = no overlay anywhere, the read goes straight to the tree.
    static let overlayCount = Atomic<Int>(0)
    /// Selects with a recorded `selectedOptions` (read without the lock by the selector matcher's option `:checked`).
    static let selectionCount = Atomic<Int>(0)

    /// `HYDRADOM_JUST_OPTION_CHECKED_LEGACY=1`: an option's `:checked` reads only its `selected` attribute (old; a selection
    /// script made on a Just page did not move it).
    static let optionCheckedLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUST_OPTION_CHECKED_LEGACY"] == "1"
        if on { print("[JustForms] option :checked reads the selected attribute only (HYDRADOM_JUST_OPTION_CHECKED_LEGACY=1)") }
        return on
    }()

    /// Records every option a select has selected (Just pages; see `Entry.selectedOptions`). Returns whether it changed.
    @discardableResult
    func setSelectedOptions(_ options: [HNode], of select: HNode) -> Bool {
        guard !Self.optionCheckedLegacy else { return false }
        let ids = Set(options.map(\.id))
        let id = select.id
        lock.lock(); defer { lock.unlock() }
        var e = entries[id] ?? Entry()
        if e.selectedOptions == ids { return false }
        e.selectedOptions = ids
        putLocked(id, e)
        return true
    }

    /// An option's selectedness as the page's engine reported it for `select`; nil when nothing was recorded (the
    /// `selected` attribute answers). Lock-free when no select has a record.
    @inline(__always) static func isSelected(_ option: HNode, in select: HNode) -> Bool? {
        guard selectionCount.load(ordering: .relaxed) != 0 else { return nil }
        let sid = select.id, oid = option.id
        shared.lock.lock(); defer { shared.lock.unlock() }
        return shared.entries[sid]?.selectedOptions.map { $0.contains(oid) }
    }

    /// State beside the attributes (see the type's doc). `HYDRADOM_JUSTTREE_FORM_OVERLAY_LEGACY=1`: written into them.
    static let usesOverlay: Bool = {
        let legacy = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_FORM_OVERLAY_LEGACY"] == "1"
        if legacy { print("[JustTree] form control state written into the content attributes (HYDRADOM_JUSTTREE_FORM_OVERLAY_LEGACY=1)") }
        return !legacy
    }()

    /// One of "value" / "checked" / "selected" (byte compare, no hashing: the attribute-read hot path).
    @inline(__always) static func isStateName(_ name: String) -> Bool {
        name == "value" || name == "checked" || name == "selected"
    }

    /// The overlay state for `name` (`.none` = no overlay: read the content attribute). Takes the lock only when
    /// some node has an overlay and `name` is a state name.
    @inline(__always) func overlayValue(_ node: HNode, _ name: String) -> String?? {
        Self.overlay(node, name)
    }
    /// `overlayValue` without touching `shared` first (the node's attribute reads).
    @inline(__always) static func overlay(_ node: HNode, _ name: String) -> String?? {
        guard overlayCount.load(ordering: .relaxed) != 0, isStateName(name) else { return .none }
        return shared.overlayValueSlow(node, name)
    }
    private func overlayValueSlow(_ node: HNode, _ name: String) -> String?? {
        let id = node.id
        lock.lock(); defer { lock.unlock() }
        guard let v = entries[id]?.overlay[name] else { return .none }
        return .some(v)
    }

    /// Applies the node's overlay to its content-attribute dictionary (the Just-tree `HNode.attributes`).
    @inline(__always) func applyOverlay(_ node: HNode, to attributes: inout [String: String]) {
        guard Self.overlayCount.load(ordering: .relaxed) != 0 else { return }
        let id = node.id
        lock.lock()
        let overlay = entries[id]?.overlay
        lock.unlock()
        guard let overlay, !overlay.isEmpty else { return }
        for (k, v) in overlay {
            if let v { attributes[k] = v } else { attributes.removeValue(forKey: k) }
        }
    }

    /// Writes (or removes, `nil`) the entry for `id`, keeping `overlayCount`. Lock held.
    private func putLocked(_ id: UUID, _ e: Entry?) {
        let had = !(entries[id]?.overlay.isEmpty ?? true)
        let hadSelection = entries[id]?.selectedOptions != nil
        if let e, !e.isEmpty { entries[id] = e } else { entries.removeValue(forKey: id) }
        let has = !(e?.overlay.isEmpty ?? true)
        if had != has { Self.overlayCount.add(has ? 1 : -1, ordering: .relaxed) }
        let hasSelection = entries[id]?.selectedOptions != nil
        if hadSelection != hasSelection { Self.selectionCount.add(hasSelection ? 1 : -1, ordering: .relaxed) }
    }

    private func recountLocked() {
        Self.overlayCount.store(entries.values.reduce(0) { $0 + ($1.overlay.isEmpty ? 0 : 1) }, ordering: .relaxed)
        Self.selectionCount.store(entries.values.reduce(0) { $0 + ($1.selectedOptions == nil ? 0 : 1) }, ordering: .relaxed)
    }

    func reset() {
        lock.lock(); entries.removeAll(); recountLocked(); lock.unlock()
    }

    /// Back/forward cache (BackForwardCache.swift): a frozen page's control states leave with it
    /// and come back at its restore (entries are keyed by node, so pages never collide).
    struct Snapshot { fileprivate let entries: [UUID: Entry] }
    func exportState() -> Snapshot { lock.lock(); defer { lock.unlock() }; return Snapshot(entries: entries) }
    func importState(_ s: Snapshot) {
        lock.lock(); entries.merge(s.entries) { _, new in new }; recountLocked(); lock.unlock()
    }

    private func entry(_ node: HNode) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return entries[node.id]
    }

    private func store(_ node: HNode, _ e: Entry?) {
        let id = node.id
        lock.lock()
        if var e {
            e.textSelection = entries[id]?.textSelection
            if e.shownOption == nil { e.shownOption = entries[id]?.shownOption }
            if e.selectedOptions == nil { e.selectedOptions = entries[id]?.selectedOptions }
            putLocked(id, e)
        } else {
            putLocked(id, nil)
        }
        lock.unlock()
    }

    func textSelection(of node: HNode, value: String, revision: UInt64? = nil) -> TextSelectionUpdate? {
        guard let update = entry(node)?.textSelection, revision == nil || revision == update.revision,
              update.value.utf16.elementsEqual(value.utf16) else { return nil }
        return update
    }

    @discardableResult
    func setTextSelection(_ selection: NSRange, value: String, for node: HNode) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        selectionRevision &+= 1
        entries[node.id, default: Entry()].textSelection = .init(offsets: selection, value: value, revision: selectionRevision)
        return selectionRevision
    }

    func clearTextSelection(for node: HNode) {
        lock.lock()
        defer { lock.unlock() }
        guard var state = entries[node.id], state.textSelection != nil else { return }
        state.textSelection = nil
        putLocked(node.id, state)
    }

    /// `.some(content)` when the content attribute `name` is shadowed (differs from
    /// the state), `.none` when `attributes[name]` is the content attribute.
    func contentAttribute(_ node: HNode, _ name: String) -> String?? {
        guard let e = entry(node), let v = e.shadow[name] else { return .none }
        return .some(v)
    }

    /// The attributes as the page sees them (content attributes, state removed).
    func contentAttributes(of node: HNode, _ attributes: [String: String]) -> [String: String] {
        guard let e = entry(node), !e.shadow.isEmpty else { return attributes }
        var out = attributes
        for (k, v) in e.shadow {
            if let v { out[k] = v } else { out.removeValue(forKey: k) }
        }
        return out
    }

    /// Records the option a select shows (Just pages; see `Entry.shownOption`). Returns whether it changed.
    @discardableResult
    func setShownOption(_ option: HNode?, of select: HNode) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let id: UUID?? = .some(option?.id)
        var e = entries[select.id] ?? Entry()
        if let old = e.shownOption, old == option?.id { return false }
        e.shownOption = id
        entries[select.id] = e
        return true
    }

    /// The option a select draws: the recorded one when the page's engine reported it, else the last
    /// option with the selected attribute (state), else the first.
    func displayedOption(of select: HNode, options: [HNode]) -> HNode? {
        if case .some(let shown) = entry(select)?.shownOption {
            guard let shown else { return nil }
            if let o = options.first(where: { $0.id == shown }) { return o }
        }
        return options.first(where: { $0.attributes["selected"] != nil }) ?? options.first
    }

    func isDirty(_ node: HNode, _ name: String) -> Bool {
        entry(node)?.dirty.contains(name) ?? false
    }

    func setDirty(_ node: HNode, _ name: String, _ dirty: Bool) {
        var e = entry(node) ?? Entry()
        if dirty { e.dirty.insert(name) } else { e.dirty.remove(name) }
        store(node, e)
    }

    /// Writes the state `value` (nil = absent) for `name`, keeping the content
    /// attribute in the shadow. Returns whether `attributes` changed.
    @discardableResult
    func setState(_ node: HNode, _ name: String, _ value: String?) -> Bool {
        if Self.usesOverlay { return setOverlay(node, name, value) }
        var e = entry(node) ?? Entry()
        if e.shadow[name] == nil {
            // First divergence: the current entry *is* the content attribute.
            e.shadow[name] = .some(node.attributes[name])
        }
        let changed = node.attributes[name] != value
        if let value { node.setAttribute(name: name, value: value) } else { node.removeAttribute(name: name) }
        // Converged again (and not a textarea, whose `value` is never its content attribute).
        if let content = e.shadow[name], content == value, !(name == "value" && node.tagName == "textarea") {
            e.shadow.removeValue(forKey: name)
        }
        store(node, e)
        return changed
    }

    /// Just's tree: the state goes in the overlay, the node is not written. Returns whether the drawn state changed.
    private func setOverlay(_ node: HNode, _ name: String, _ value: String?) -> Bool {
        let shown: String? = { if case .some(let s) = overlayValue(node, name) { return s }; return node.contentAttributeValue(name) }()
        let id = node.id
        lock.lock()
        var e = entries[id] ?? Entry()
        e.overlay[name] = .some(value)
        putLocked(id, e)
        lock.unlock()
        return shown != value
    }

    /// Called right after a page write of the content attribute `name` (setAttribute /
    /// removeAttribute / toggleAttribute through the DOM bridge, which wrote
    /// `attributes[name]`). `previousState` is what `attributes[name]` held before.
    /// A dirty control keeps its state (the write only changes the content attribute);
    /// a clean one follows the content attribute. Returns whether the state changed.
    @discardableResult
    func afterContentWrite(_ node: HNode, _ name: String, previousState: String?) -> Bool {
        if Self.usesOverlay {
            // The write went to the content attribute (the node); a dirty control's overlay keeps its state, a clean
            // one follows the content attribute (overlay dropped).
            guard let e = entry(node), e.overlay[name] != nil,
                  !(e.dirty.contains(name) || (name == "value" && node.tagName == "textarea")) else { return false }
            let id = node.id
            lock.lock()
            if var cur = entries[id] { cur.overlay.removeValue(forKey: name); putLocked(id, cur) }
            lock.unlock()
            return true
        }
        let written = node.attributes[name]
        var e = entry(node) ?? Entry()
        let keepsState = e.dirty.contains(name) || (name == "value" && node.tagName == "textarea")
        if keepsState {
            e.shadow[name] = .some(written)
            if let previousState { node.setAttribute(name: name, value: previousState) } else { node.removeAttribute(name: name) }
            if written == previousState, !(name == "value" && node.tagName == "textarea") { e.shadow.removeValue(forKey: name) }
            store(node, e)
            return false
        }
        e.shadow.removeValue(forKey: name)
        store(node, e)
        return written != previousState
    }

    /// `form.reset()` / the reset algorithm of one control: state back to the
    /// content attributes, dirty flags cleared. Returns whether anything changed.
    @discardableResult
    func resetControl(_ node: HNode) -> Bool {
        guard let e = entry(node) else { return false }
        if Self.usesOverlay {
            // Just's tree: the content attributes were never touched; dropping the overlay is the reset.
            store(node, nil)
            return !e.overlay.isEmpty
        }
        var changed = false
        for (k, v) in e.shadow {
            if node.attributes[k] != v { changed = true }
            if let v { node.setAttribute(name: k, value: v) } else { node.removeAttribute(name: k) }
        }
        store(node, nil)
        return changed
    }

    /// HTML cloning steps for input/textarea/option: the clone gets the same state and
    /// dirty flags (its `attributes` were copied from the state already).
    func copyState(from source: HNode, to clone: HNode) {
        guard let e = entry(source) else { return }
        store(clone, e)
    }
}
