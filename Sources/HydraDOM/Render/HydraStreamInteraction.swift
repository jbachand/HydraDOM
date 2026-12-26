#if canImport(UIKit) && !os(watchOS)
import Foundation
import Just
import UIKit

// MARK: - Interaction state on stream pages
//
// The browser's host interaction state (`PageEngine.handleRendererTap` / `handleRendererFocusChange` /
// `onScriptFocusChange`, `InteractionState` + `KeyedStyleInvalidation`'s state path in renderengine.swift), ported to
// `HydraStreamPage`:
//
//   * A tap holds `:hover` (until the next tap, as Mobile Safari does) and `:active` (for the click's dispatch);
//     a native or script focus moves `:focus` / `:focus-within` / `:focus-visible`; a fragment link moves `:target`.
//     Before, nothing set `HNode.hoveredNode` / `activeNode` / `focusedNode` on stream pages: no `:hover` menu, focus
//     ring, `:focus-within` search box or `:target` section ever matched in a browser app.
//   * The next render restyles what the state change can reach (`HydraStreamInteractionTracker.marks`): the old and
//     new state elements' subtrees, their ancestors (`:hover`, `:active`, `:focus-within`, `:target-within` match
//     ancestors), and the subtree (and, for `+` / `~`, the following siblings' subtrees) of an ancestor whose features
//     an interaction compound left of a combinator carries (`.menu:hover .flyout`, `li:hover > ul`).
//   * A script `focus()` raises the keyboard inside a user gesture, or moves it while a page control has it; a blur
//     followed by a focus in the same task keeps it (the browser's `onScriptFocusChange`).
//
// `HYDRADOM_INTERACTION_STATE_LEGACY=1` = none of it (old). `HYDRADOM_INTERACTION_DEBUG=1` prints `[HydraInteraction]`.

nonisolated enum HydraStreamInteraction {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_INTERACTION_STATE_LEGACY"] == "1"
        if on { print("[HydraInteraction] no :hover / :active / :focus / :target on stream pages (HYDRADOM_INTERACTION_STATE_LEGACY=1)") }
        return on
    }()
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_INTERACTION_DEBUG"] == "1"

    static func log(_ s: @autoclosure () -> String) {
        if debug { print("[HydraInteraction] " + s()) }
    }

    static func label(_ n: HNode?) -> String {
        guard let n else { return "nil" }
        let cls = n.attributeValue("class")?.split(separator: " ").first.map { "." + $0 } ?? ""
        return "<\(n.lowercasedTagName ?? "#")\(cls)>"
    }

    /// `:focus-visible` after a focus (WebKit's heuristic): a text-entry control always shows it; another element
    /// does when a script focused it outside a user gesture (a pointer focus does not).
    /// `HYDRADOM_FOCUS_CHAIN_LEGACY=1`: only a focus inside the tap's task raises the keyboard (old). Otherwise a
    /// focus that moves on from a tap-focused element without going back to the body also does, within
    /// `HYDRADOM_FOCUS_CHAIN_SECONDS` (default 30).
    nonisolated static let focusChainLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_FOCUS_CHAIN_LEGACY"] == "1"
        if on { print("[HydraInteraction] focus chain off (HYDRADOM_FOCUS_CHAIN_LEGACY=1)") }
        return on
    }()
    nonisolated static let focusChainSeconds: Double =
        ProcessInfo.processInfo.environment["HYDRADOM_FOCUS_CHAIN_SECONDS"].flatMap(Double.init) ?? 30
    /// When the user's tap last focused an element (0 = no chain); main thread only.
    @MainActor static var focusChainAt: CFAbsoluteTime = 0

    /// `HYDRADOM_SCRIPT_SELECTION_LEGACY=1`: script selection changes on the focused field stay in the page (old: the
    /// native caret never followed `setSelectionRange` / `select()`).
    nonisolated static let scriptSelectionLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SCRIPT_SELECTION_LEGACY"] == "1"
        if on { print("[HydraInteraction] script selection not applied to the editor (HYDRADOM_SCRIPT_SELECTION_LEGACY=1)") }
        return on
    }()

    static func focusVisible(for node: HNode, pointer: Bool) -> Bool {
        TextEntryControl.isTextEntryControl(node) || !pointer
    }
}

/// What the stream pipeline styled with last, and the restyle a change since needs. Confined to the pipeline's thread.
nonisolated final class HydraStreamInteractionTracker {
    struct Snapshot: Equatable {
        var hover: HNode?
        var active: HNode?
        var focus: HNode?
        var focusVisible = true
        var target: String?

        static var current: Snapshot {
            Snapshot(hover: HNode.hoveredNode, active: HNode.activeNode, focus: HNode.focusedNode,
                     focusVisible: HNode.focusVisible, target: HNode.targetFragment)
        }
    }

    /// Features of the compounds that test an interaction pseudo-class left of a combinator.
    struct Anchors {
        struct Entry {
            /// Features of the compound that tests the interaction pseudo-class.
            var anchor: StyleInvalidationFeatures
            /// Features of the selector's subject (what can change style).
            var subject: StyleInvalidationFeatures
            /// The compound is left of a `+` / `~`.
            var siblings: Bool
        }
        var entries: [Entry] = []
        var isEmpty: Bool { entries.isEmpty }
    }

    private var last = Snapshot()
    private var anchors: (signature: Int, value: Anchors)?

    /// The full cascade ran: everything saw the current state.
    func noteFullCascade() {
        guard !HydraStreamInteraction.legacy else { return }
        last = .current
    }

    /// The elements to restyle for the state change since the last render (nothing when unchanged). Reads the tree:
    /// call inside a read batch.
    func marks(document: HNode, collection: CSSStyleSheetCollection?, signature: Int?) -> (Set<UUID>, [UUID: HNode]) {
        guard !HydraStreamInteraction.legacy else { return ([], [:]) }
        let now = Snapshot.current
        guard now != last else { return ([], [:]) }
        let before = last
        last = now
        let anchors = anchorsFor(collection, signature: signature)
        var ids = Set<UUID>()
        var nodes: [UUID: HNode] = [:]
        func add(_ n: HNode) { if n.nodeType == .element, ids.insert(n.id).inserted { nodes[n.id] = n } }
        func addSubtree(_ n: HNode) {
            var stack = [n]
            while let c = stack.popLast() { add(c); stack.append(contentsOf: c.children) }
        }
        var seeds: [HNode] = []
        if now.hover != before.hover { seeds += [before.hover, now.hover].compactMap { $0 } }
        if now.active != before.active { seeds += [before.active, now.active].compactMap { $0 } }
        if now.focus != before.focus || now.focusVisible != before.focusVisible {
            seeds += [before.focus, now.focus].compactMap { $0 }
        }
        if now.target != before.target {
            let names = Set([before.target, now.target].compactMap { $0 }.filter { !$0.isEmpty })
            if !names.isEmpty { seeds += Self.fragmentTargets(names, in: document) }
        }
        var chainSeen = Set<UUID>()
        var subjects = StyleInvalidationFeatures()
        var outermost: HNode?
        var siblingRoots: [HNode] = []
        for seed in seeds {
            // The element's ancestors up to this page's document (another page's node, or a removed one, is skipped).
            var chain: [HNode] = []
            var cur: HNode? = seed
            var top: HNode = seed
            while let c = cur {
                if c.nodeType == .element { chain.append(c) }
                top = c
                cur = c.parent
            }
            guard top == document, !chain.isEmpty else { continue }
            addSubtree(seed)
            for e in chain where chainSeen.insert(e.id).inserted {
                add(e)
                for entry in anchors.entries where entry.anchor.matches(e) {
                    subjects.formUnion(entry.subject)
                    outermost = e
                    if entry.siblings { siblingRoots.append(e) }
                }
            }
        }
        // The anchored rules' subjects inside the outermost anchored ancestor (a superset of each anchor's own
        // subtree), and in the following siblings of a `+` / `~` anchor.
        func addMatching(in root: HNode) {
            if subjects.whole { addSubtree(root); return }
            var stack = [root]
            while let c = stack.popLast() {
                if c.nodeType == .element, subjects.matches(c) { add(c) }
                stack.append(contentsOf: c.children)
            }
        }
        if let outermost, !subjects.isEmpty { addMatching(in: outermost) }
        for e in siblingRoots {
            var next = e.elementSibling(forward: true)
            while let sib = next { addMatching(in: sib); next = sib.elementSibling(forward: true) }
        }
        HydraStreamInteraction.log("restyle \(ids.count) for hover=\(HydraStreamInteraction.label(now.hover)) active=\(HydraStreamInteraction.label(now.active)) focus=\(HydraStreamInteraction.label(now.focus)) target=\(now.target ?? "nil") anchors=\(anchors.entries.count) subjects=\(subjects.whole ? "whole" : "\(subjects.classes.count)c/\(subjects.ids.count)i/\(subjects.tags.count)t/\(subjects.attributes.count)a")")
        return (ids, nodes)
    }

    private func anchorsFor(_ collection: CSSStyleSheetCollection?, signature: Int?) -> Anchors {
        if let a = anchors, let signature, a.signature == signature { return a.value }
        var out = Anchors()
        for sheet in collection?.sheets ?? [] {
            for rule in sheet.rules {
                for complex in rule.selectorList.selectors { Self.scan(complex, subject: nil, into: &out) }
            }
        }
        if let signature { anchors = (signature, out) }
        return out
    }

    /// `subject`: the outermost selector's subject features (nil: this complex is the outermost).
    private static func scan(_ complex: CSSComplexSelector, subject: StyleInvalidationFeatures?, into out: inout Anchors) {
        let parts = complex.parts
        guard let last = parts.last else { return }
        let subjectFeatures = subject ?? StyleInvalidationFeatures.of(last.selector)
        for (i, part) in parts.enumerated() {
            let components = part.selector.components
            // Nested selector lists: their own non-subject compounds anchor too.
            for c in components {
                for list in nestedLists(c) { for inner in list { scan(inner, subject: subjectFeatures, into: &out) } }
            }
            guard i < parts.count - 1, testsInteraction(components) else { continue }
            let next = parts[i + 1].combinator
            out.entries.append(Anchors.Entry(anchor: StyleInvalidationFeatures.of(part.selector), subject: subjectFeatures,
                                             siblings: next == .adjacentSibling || next == .generalSibling))
        }
    }

    private static func nestedLists(_ c: CSSSelectorComponent) -> [[CSSComplexSelector]] {
        switch c {
        case .pseudoMatchesAny(let l), .pseudoWhere(let l), .pseudoNot(let l): return [l]
        case .pseudoHas(let has): return [has.anchored]
        default: return []
        }
    }

    private static func testsInteraction(_ components: [CSSSelectorComponent]) -> Bool {
        for c in components {
            switch c {
            case .pseudoHover, .pseudoActive, .pseudoFocus, .pseudoFocusVisible, .pseudoFocusWithin,
                 .pseudoTarget, .pseudoTargetWithin:
                return true
            default:
                for list in nestedLists(c) {
                    for inner in list where inner.parts.contains(where: { testsInteraction($0.selector.components) }) {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// Elements a fragment names (`id`, or a legacy `<a name>`).
    static func fragmentTargets(_ names: Set<String>, in document: HNode) -> [HNode] {
        var out: [HNode] = []
        var stack = [document]
        while let n = stack.popLast() {
            if n.nodeType == .element {
                if let id = n.attributeValue("id"), names.contains(id) { out.append(n) }
                else if n.lowercasedTagName == "a", let name = n.attributeValue("name"), names.contains(name) { out.append(n) }
            }
            stack.append(contentsOf: n.children)
        }
        return out
    }

    /// The first element `fragment` names, in tree order (HTML "find a potential indicated element").
    static func fragmentTarget(_ fragment: String, in document: HNode) -> HNode? {
        var byName: HNode?
        var stack = [document]
        while let n = stack.popLast() {
            if n.nodeType == .element {
                if n.attributeValue("id") == fragment { return n }
                if byName == nil, n.lowercasedTagName == "a", n.attributeValue("name") == fragment { byName = n }
            }
            stack.append(contentsOf: n.children.reversed())
        }
        return byName
    }
}

// MARK: - Main-thread side (HydraStreamHost)

extension HydraStreamHost {
    /// A tap: `:hover` moves to the node and `:active` holds for the dispatch (`PageEngine.handleRendererTap`).
    func interactionTapBegan(_ node: HNode) {
        guard !HydraStreamInteraction.legacy, let page else { return }
        HNode.hoveredNode = node
        HNode.activeNode = node
        HydraStreamInteraction.log("tap \(HydraStreamInteraction.label(node))")
        page.markDirtyFromHost()
    }

    /// The click was dispatched: `:active` is released (`:hover` stays until the next tap).
    func interactionTapEnded(_ node: HNode) {
        guard !HydraStreamInteraction.legacy, let page else { return }
        if HNode.activeNode == node { HNode.activeNode = nil }
        page.markDirtyFromHost()
    }

    /// The native editor took or gave up a control (`PageEngine.handleRendererFocusChange`).
    func interactionNativeFocus(_ node: HNode, focused: Bool) {
        guard !HydraStreamInteraction.legacy, let page else { return }
        if focused {
            HNode.focusedNode = node
            HNode.focusVisible = HydraStreamInteraction.focusVisible(for: node, pointer: true)
        } else if HNode.focusedNode == node {
            HNode.focusedNode = nil
        }
        HydraStreamInteraction.log("native focus \(focused) \(HydraStreamInteraction.label(node))")
        page.markDirtyFromHost()
    }

    /// A script `focus()` / `blur()` (Just's `justFocusChanged`): the state, and the keyboard as the browser's
    /// `onScriptFocusChange` moves it. Port of the browser app's `onScriptTextSelectionChange`: the page moved the
    /// focused field's selection (the store holds it at `revision`); the native editor re-reads it when it is that
    /// field's.
    func interactionScriptSelection(_ node: HNode, revision: UInt64) {
        guard let renderView = attachedRenderView, renderView.textEditor.node == node, HNode.focusedNode == node else { return }
        HydraStreamInteraction.log("script selection \(HydraStreamInteraction.label(node)) revision \(revision)")
        renderView.textEditor.syncFocusedTextSelection(for: node, revision: revision)
        if HydraStreamInteraction.debug, let input = renderView.textEditor.control as? any UITextInput {
            HydraStreamInteraction.log("editor selection now \(TextControlEditorSelection.read(input).map { "\($0)" } ?? "-")")
        }
    }

    func interactionScriptFocus(_ node: HNode, focused: Bool, userGesture: Bool) {
        guard !HydraStreamInteraction.legacy, let page else { return }
        if focused {
            HNode.focusedNode = node
            HNode.focusVisible = HydraStreamInteraction.focusVisible(for: node, pointer: userGesture)
        } else if HNode.focusedNode == node {
            HNode.focusedNode = nil
        }
        page.markDirtyFromHost()
        guard let renderView = attachedRenderView else {
            HydraStreamInteraction.log("script focus \(focused) \(HydraStreamInteraction.label(node)): no render view")
            return
        }
        let kb = KeyboardViewport.shared
        // Outside a user gesture a script focus does not raise the keyboard, but while a page control has it the
        // keyboard moves to the newly focused control (WebKit keeps it up across focus changes).
        let keyboardUp = renderView.textEditor.node != nil && kb.keyboardFrame != nil
        kb.scriptFocusSequence &+= 1
        let justLost = CFAbsoluteTimeGetCurrent() - kb.editorLostByRenderAt < 1.5
        if HydraStreamInteraction.debug { HydraStreamInteraction.log("script focus target attributes \(node.attributes)") }
        HydraStreamInteraction.log("script focus \(focused) \(HydraStreamInteraction.label(node)) gesture=\(userGesture) keyboardUp=\(keyboardUp) justLost=\(justLost)")
        // Focus chain (Mobile Safari): focus a page moves on from an element the user's tap focused keeps the tap's
        // keyboard rights, however late it comes (a mobile theme focuses a hidden input in the tap, then its search box
        // once the overlay module has loaded). The chain ends when focus goes back to the body.
        let now = CFAbsoluteTimeGetCurrent()
        if focused && userGesture { HydraStreamInteraction.focusChainAt = now }
        let chained = focused && !userGesture && !HydraStreamInteraction.focusChainLegacy
            && HydraStreamInteraction.focusChainAt > 0
            && now - HydraStreamInteraction.focusChainAt < HydraStreamInteraction.focusChainSeconds
        if chained { HydraStreamInteraction.log("script focus \(HydraStreamInteraction.label(node)) continues the tap's focus chain") }
        if focused && !userGesture && !keyboardUp && !justLost && !chained { return }
        if !focused {
            // A blur the same task follows with a focus (a page re-focusing its search box) must not drop the
            // keyboard: the resign waits a moment and is skipped when a later script focus change came.
            let seq = kb.scriptFocusSequence
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak renderView] in
                guard KeyboardViewport.shared.scriptFocusSequence == seq else { return }
                HydraStreamInteraction.focusChainAt = 0
                renderView?.setNativeFocus(node, focused: false)
            }
            return
        }
        renderView.setNativeFocus(node, focused: true)
    }
}
// MARK: - Fragment navigation (a `#section` link on the same document)

extension HydraStreamPage {
    /// `HYDRADOM_FRAGMENT_NAV_LEGACY=1`: a same-document fragment link does nothing (old: no scroll, no `:target`,
    /// no `hashchange`, `location.hash` unchanged).
    nonisolated static let fragmentNavigationLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_FRAGMENT_NAV_LEGACY"] == "1"
        if on { print("[HydraInteraction] fragment links do nothing (HYDRADOM_FRAGMENT_NAV_LEGACY=1)") }
        return on
    }()

    /// The browser's fragment navigation (`PageEngine.scrollToFragment` + `notifyFragmentNavigation`): the page's
    /// `location` / history / `hashchange` follow (Just's Location-object navigate, which only takes the fragment step
    /// for a same-document URL), `:target` moves, and the view scrolls to the indicated element (the top for an empty
    /// fragment or `#top` with no such element).
    func navigateToFragment(_ url: URL) {
        let raw = url.fragment ?? ""
        let fragment = raw.removingPercentEncoding ?? raw
        HydraStreamInteraction.log("fragment navigation #\(fragment)")
        if scriptsRunning, let data = try? JSONSerialization.data(withJSONObject: [url.absoluteString]),
           let literal = String(data: data, encoding: .utf8) {
            evaluate("location.assign(\(literal)[0])", echo: false)
        }
        if !HydraStreamInteraction.legacy { HNode.targetFragment = fragment.isEmpty ? nil : fragment }
        markDirtyFromHost()
        scrollToFragment(fragment)
    }

    /// Scrolls the hosting scroll view to the element `fragment` names (HTML "scroll to the fragment").
    private func scrollToFragment(_ fragment: String, attempt: Int = 0) {
        guard let view = host.attachedRenderView, let scroller = RenderScrollGeometry.hostingScrollView(of: view) else { return }
        var docY: CGFloat?
        if fragment.isEmpty {
            docY = 0
        } else if let target = HydraStreamInteractionTracker.fragmentTarget(fragment, in: document) {
            docY = frame?.rects[target.id]?.minY
            if docY == nil, attempt < 10 {   // not laid out yet: the next frame
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.scrollToFragment(fragment, attempt: attempt + 1) }
                return
            }
        } else if fragment.lowercased() == "top" {
            docY = 0
        }
        guard let docY else { HydraStreamInteraction.log("fragment #\(fragment): no element"); return }
        let doc = RenderScrollGeometry.documentView(of: view)
        let p = scroller.convert(CGPoint(x: 0, y: max(0, docY)), from: doc)
        let inset = scroller.adjustedContentInset
        let maxY = max(-inset.top, scroller.contentSize.height + inset.bottom - scroller.bounds.height)
        let y = min(max(-inset.top, p.y - inset.top), maxY)
        HydraStreamInteraction.log("fragment #\(fragment): scroll to doc y \(Int(docY)) (offset \(Int(y)))")
        scroller.setContentOffset(CGPoint(x: scroller.contentOffset.x, y: y), animated: false)
    }
}
// MARK: - Enter in a single-line field: implicit submission

extension HydraStreamHost {
    /// `HYDRADOM_IMPLICIT_SUBMIT_LEGACY=1`: Enter / Go in a text field is an ordinary edit (old: keydown / keypress /
    /// beforeinput `insertLineBreak` only, no form submission, so a search box's Go did nothing unless the page
    /// listened for the key itself).
    nonisolated static let implicitSubmitLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_IMPLICIT_SUBMIT_LEGACY"] == "1"
        if on { print("[HydraInteraction] Enter does not submit forms on stream pages (HYDRADOM_IMPLICIT_SUBMIT_LEGACY=1)") }
        return on
    }()

    /// The browser's `handleRendererTextInput` Enter branch (`dispatchImplicitSubmission`): Enter / Go in an
    /// `<input>` is keydown / keypress / keyup and HTML implicit submission (`JustPageInput.implicitSubmit`), not an
    /// edit. Returns whether it took the key.
    func implicitSubmission(_ node: HNode, key: String?, inputType: String?) -> Bool {
        guard !Self.implicitSubmitLegacy, key == "Enter", inputType == "insertLineBreak",
              node.lowercasedTagName == "input", let page else { return false }
        nonisolated(unsafe) let n = node
        let core = page.core
        core.onPage { script in
            core.bridge.noteUserInput()
            let before = HydraStreamInteraction.debug ? (script.context?.formControlValue(n.host) ?? "nil") : ""
            let result = script.input.implicitSubmit(n)
            HydraStreamInteraction.log("Enter -> implicit submission: \(result) (value \"\(before)\")")
        }
        return true
    }
}
// MARK: - Scripted typing (simulator checks)

/// `HYDRADOM_TEST_TYPE=<text>` (+ `HYDRADOM_TEST_TYPE_DELAY=<s>`, default 6 s after the page view appears): types
/// the text into the focused native editor one character at a time through UIKit's text input (the delegate path a
/// keyboard takes); a trailing `\n` (written `\\n` in the variable) is the Go key. Pair with `HYDRADOM_TAP_AT` to focus.
@MainActor
enum HydraStreamInteractionTest {
    private static var started = false
    private static var evalStarted = false
    /// `HYDRADOM_TEST_EVAL=<js>` (+ `HYDRADOM_TEST_EVAL_DELAY=<s>`, default 12; `HYDRADOM_TEST_EVAL_REPEAT=<n>` every 2 s):
    /// evaluates the source in the page's realm and prints `[HydraInteraction] eval -> <completion value>`.
    static func startEval(_ host: HydraStreamHost) {
        guard !evalStarted, let src = ProcessInfo.processInfo.environment["HYDRADOM_TEST_EVAL"] else { return }
        evalStarted = true
        let env = ProcessInfo.processInfo.environment
        let delay = env["HYDRADOM_TEST_EVAL_DELAY"].flatMap(Double.init) ?? 12
        let repeats = env["HYDRADOM_TEST_EVAL_REPEAT"].flatMap(Int.init) ?? 1
        for i in 0..<max(1, repeats) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 2 * Double(i)) { [weak host] in
                host?.page?.evaluate(src, echo: false) { print("[HydraInteraction] eval -> \($0)") }
            }
        }
    }
    private static var tapStarted = false
    /// `HYDRADOM_TEST_TAP_SELECTOR=<css>` (+ `HYDRADOM_TEST_TAP_DELAY=<s>`, default 12): taps the centre of the first
    /// matching element with a box (a finger tap through `scriptedTap`), so a test needs no coordinates.
    static func startSelectorTap(_ host: HydraStreamHost) {
        guard !tapStarted, let sel = ProcessInfo.processInfo.environment["HYDRADOM_TEST_TAP_SELECTOR"] else { return }
        tapStarted = true
        let delay = ProcessInfo.processInfo.environment["HYDRADOM_TEST_TAP_DELAY"].flatMap(Double.init) ?? 12
        let json = (try? JSONSerialization.data(withJSONObject: [sel])).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let src = "(function(){var l=document.querySelectorAll(\(json)[0]);for(var i=0;i<l.length;i++){var r=l[i].getBoundingClientRect();"
            + "if(r.width>0&&r.height>0)return (r.x+r.width/2)+','+(r.y+r.height/2);}return ''})()"
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak host] in
            host?.page?.evaluate(src, echo: false) { value in
                let parts = value.split(separator: ",").compactMap { Double($0) }
                print("[HydraInteraction] test tap \(sel) -> \(value.isEmpty ? "no box" : value)")
                guard parts.count == 2 else { return }
                DispatchQueue.main.async { [weak host] in
                    host?.attachedRenderView?.scriptedTap(viewportPoint: CGPoint(x: parts[0], y: parts[1]))
                }
            }
        }
    }
    static func start(_ host: HydraStreamHost) {
        startEval(host)
        startSelectorTap(host)
        guard !started, let raw = ProcessInfo.processInfo.environment["HYDRADOM_TEST_TYPE"] else { return }
        started = true
        let delay = ProcessInfo.processInfo.environment["HYDRADOM_TEST_TYPE_DELAY"].flatMap(Double.init) ?? 6
        var text = raw.replacingOccurrences(of: "\\n", with: "\n")
        let go = text.hasSuffix("\n")
        if go { text.removeLast() }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak host] in
            guard let view = host?.attachedRenderView, let control = view.textEditor.control as? UIKeyInput,
                  let node = view.textEditor.node else {
                print("[HydraInteraction] test type: no focused editor")
                return
            }
            print("[HydraInteraction] test type \"\(text)\"\(go ? " + Go" : "") into \(HydraStreamInteraction.label(node))")
            for (i, ch) in text.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08 * Double(i)) {
                    // The keyboard's path: the delegate's shouldChange, then the edit and its editingChanged.
                    if let tf = control as? UITextField {
                        let at = (tf.text ?? "").utf16.count
                        let ok = view.textEditor.textField(tf, shouldChangeCharactersIn: NSRange(location: at, length: 0),
                                                           replacementString: String(ch))
                        if ok { tf.text = (tf.text ?? "") + String(ch); tf.sendActions(for: .editingChanged) }
                    } else {
                        control.insertText(String(ch))
                    }
                }
            }
            guard go else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08 * Double(text.count) + 0.5) {
                let value = (control as? UITextField)?.text ?? ""
                print("[HydraInteraction] test type: field shows \"\(value)\"")
                _ = view.textEditor.onTextInput?(node, "Enter", "Enter", nil, "insertLineBreak", value, nil)
            }
        }
    }
}
// MARK: - A tap on a label focuses its text field

extension HydraStreamInteraction {
    /// `HYDRADOM_LABEL_FOCUS_LEGACY=1`: a tap on a `<label>` of a text field clicks it only (old: the field got no
    /// keyboard; Safari focuses it, as a tap on the field itself does).
    static let labelFocusLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_LABEL_FOCUS_LEGACY"] == "1"
        if on { print("[HydraInteraction] label taps do not focus text fields (HYDRADOM_LABEL_FOCUS_LEGACY=1)") }
        return on
    }()

    /// The text-entry control a tap on `node` reaches through its nearest `<label>` (HTML "labeled control": the
    /// `for` element, else the first labelable descendant), nil when the tap was inside a control or none is a text
    /// field. Page thread (reads the tree).
    static func labeledTextControl(for node: HNode) -> HNode? {
        guard !legacy, !labelFocusLegacy else { return nil }
        var cur: HNode? = node
        var label: HNode?
        var hops = 0
        while let c = cur, hops < 32 {
            if c.nodeType == .element {
                switch c.lowercasedTagName {
                case "input", "textarea", "select", "button": return nil   // the control itself took the tap
                case "label": label = c
                default: break
                }
            }
            if label != nil { break }
            cur = c.parent
            hops += 1
        }
        guard let label else { return nil }
        var control: HNode?
        if let id = label.attributeValue("for"), !id.isEmpty {
            var top = label
            while let p = top.parent { top = p }
            control = HydraStreamInteractionTracker.fragmentTargets([id], in: top).first { $0.attributeValue("id") == id }
        } else {
            var stack = Array(label.children.reversed())
            while let c = stack.popLast() {
                if c.nodeType == .element, ["input", "textarea", "select", "button", "meter", "output", "progress"]
                    .contains(c.lowercasedTagName ?? "") { control = c; break }
                stack.append(contentsOf: c.children.reversed())
            }
        }
        guard let control, ["input", "textarea"].contains(control.lowercasedTagName ?? ""),
              TextEntryControl.isTextEntryControl(control) else { return nil }
        return control
    }
}

extension HydraStreamHost {
    func focusLabeledControl(_ control: HNode) {
        guard let view = attachedRenderView else { return }
        HydraStreamInteraction.log("label focuses \(HydraStreamInteraction.label(control))")
        view.setNativeFocus(control, focused: true)
        // The DOM focus (focus / focusin, `document.activeElement`); a second report from the editor is a no-op.
        handleRendererFocusChange(node: control, focused: true)
    }
}
// MARK: - Caret / selection of the native editor reaches the page

extension HydraStreamHost {
    /// `HYDRADOM_STREAM_SELECTION_LEGACY=1`: the editor's caret moves are not reported (old: `selectionStart` /
    /// `selectionEnd` and `selectionchange` stayed at the end of the last edit). The browser reports them to Just
    /// (`PageEngine.handleRendererTextSelection` -> `JustPageHost.userTextSelectionChanged`).
    nonisolated static let selectionLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_SELECTION_LEGACY"] == "1"
        if on { print("[HydraInteraction] editor selection not reported (HYDRADOM_STREAM_SELECTION_LEGACY=1)") }
        return on
    }()

    func forwardTextSelection(_ node: HNode, range: NSRange, value: String, initial: Bool) {
        guard !Self.selectionLegacy, let page, page.scriptsRunning else { return }
        nonisolated(unsafe) let n = node
        page.core.onPage { $0.userTextSelectionChanged(for: n, range: range, value: value, initial: initial) }
    }
}
// MARK: - hashchange / popstate reach the window

extension HydraStreamInteraction {
    /// `HYDRADOM_PAGE_EVENTS_LEGACY=1`: Just's same-document `hashchange` / `popstate` go nowhere (old). Just posts
    /// them to `JustHostWindow.onPageEvent` until its EventTarget dispatch reaches the window, and no host set it, so
    /// hash routers (a reference site's search overlay at `#/search`, SPA tabs) never heard a fragment change.
    static let pageEventsLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_EVENTS_LEGACY"] == "1"
        if on { print("[HydraInteraction] hashchange / popstate not delivered (HYDRADOM_PAGE_EVENTS_LEGACY=1)") }
        return on
    }()

    /// Page thread, once per page: dispatches each event at `window` from script (trusted-ness aside, what the
    /// page's listeners and `onhashchange` / `onpopstate` see is the browser's event).
    static func installPageEvents(_ page: JustPageHost) {
        guard !pageEventsLegacy, let ctx = page.context else { return }
        let filename = page.config.url.absoluteString
        ctx.window.onPageEvent = { [weak page] event in
            guard let page, page.isOpen else { return }
            let source: String
            switch event {
            case .hashchange(let oldURL, let newURL):
                guard let data = try? JSONSerialization.data(withJSONObject: [oldURL, newURL]),
                      let pair = String(data: data, encoding: .utf8) else { return }
                log("hashchange \(newURL)")
                source = """
                (function(u){var e;try{e=new HashChangeEvent('hashchange',{oldURL:u[0],newURL:u[1]})}\
                catch(_){e=new Event('hashchange')}window.dispatchEvent(e)})(\(pair))
                """
            case .popstate:
                log("popstate")
                source = """
                (function(){var e;try{e=new PopStateEvent('popstate',{state:history.state})}\
                catch(_){e=new Event('popstate')}window.dispatchEvent(e)})()
                """
            }
            _ = page.evaluate(source, filename: filename)
        }
    }
}
#endif
