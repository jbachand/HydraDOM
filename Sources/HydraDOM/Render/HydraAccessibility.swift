// HydraAccessibility.swift — VoiceOver on HydraDOM pages (a browser app, 2026-12-26).
//
// Mobile Safari exposes a page to VoiceOver in DOM order: headings (the Headings rotor), links, buttons, images with
// their alt text, form fields (editable), landmarks (navigation, main, banner, contentinfo, complementary, search,
// form, region) and the text between them. A HydraDOM page is one painted view, so nothing was exposed. the browser
// app's UIKit renderer exposes nothing either (only `NativeDocumentView`'s images), so this is built here:
//
// - `HydraAccessibilitySnapshot` is taken by the build worker beside the tap snapshot, in one read batch of the tree
//   (main never reads the tree for it): roles from tags and ARIA `role`, names from `aria-labelledby` / `aria-label` /
//   `alt` / `title` / the subtree's text, `aria-hidden` / `hidden` / `display: none` subtrees skipped, frames from the
//   layout boxes (`rects`, inline fragments) with their fixed / scroller context. Only while assistive technology is
//   on or has asked (`HydraAccessibility.wanted`: VoiceOver / Switch Control running, or any `accessibilityElements`
//   query, e.g. the Accessibility Inspector): with it off a build does no accessibility work. A build whose layout,
//   styles and tokens are the previous one's reuses the previous snapshot (`HydraBuildSession.accessibility`).
// - `HydraRenderView` answers `accessibilityElements` from the shown snapshot (`HydraAXElement`s, landmarks as
//   `.landmark` containers), each frame live (scroll, scrollers, fixed boxes); activating one sends a real tap at
//   its centre (links follow, buttons click, fields get the native editor and the keyboard). A new snapshot posts
//   `layoutChanged`, a new document `screenChanged` (VoiceOver running only).
//
// `HYDRADOM_ACCESSIBILITY_LEGACY=1` = none of it (old: the page is one unlabelled view). `HYDRADOM_A11Y_DEBUG=1`
// prints `[HydraA11y]` lines (snapshot size and time per build). `HYDRADOM_TEST_A11Y_DUMP=<seconds>` prints the view's
// `accessibilityElements` (role, label, value, frame) that long after launch (simulator check; it also turns the
// snapshot on); with `HYDRADOM_TEST_A11Y_ACTIVATE=<label>` it then activates that element (VoiceOver's double tap).

import Foundation
import CoreGraphics
import Synchronization
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

nonisolated enum HydraAccessibility {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_ACCESSIBILITY_LEGACY"] == "1"
        if on { print("[HydraA11y] page content not exposed to accessibility (HYDRADOM_ACCESSIBILITY_LEGACY=1)") }
        return on
    }()
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_A11Y_DEBUG"] == "1"
    static let testDumpDelay = ProcessInfo.processInfo.environment["HYDRADOM_TEST_A11Y_DUMP"].flatMap(Double.init)
    static func log(_ s: @autoclosure () -> String) { if debug { print("[HydraA11y] " + s()) } }

    private static let wantedFlag = Atomic<Bool>(false)
    /// Builds take the snapshot only while this is set (main sets it; the build worker reads it).
    static var wanted: Bool { !legacy && wantedFlag.load(ordering: .relaxed) }
    static func setWanted(_ on: Bool) {
        guard !legacy else { return }
        let was = wantedFlag.exchange(on, ordering: .relaxed)
        if was != on { log("snapshot \(on ? "on" : "off")") }
    }
}

/// The page as assistive technology sees it, in DOM order.
nonisolated struct HydraAccessibilitySnapshot {
    enum Role: Equatable {
        case text, heading(Int), link, button, image, textField(secure: Bool, search: Bool), checkbox, radio, popup
        case landmark(String)
    }
    struct Item {
        var node: UUID
        var role: Role
        var label: String
        var value: String? = nil
        var frame: CGRect
        var fixed: Bool
        var scrollers: [String]
        var disabled = false
        var selected = false
        var children: [Item] = []
    }
    var items: [Item] = []
    var document: UUID
    var count = 0
    var ms: Double = 0
    /// The inputs it was taken from (storage identities): equal = the same page state.
    var key: [UInt] = []

    // MARK: Taking it (build worker, one read batch)

    /// Storage identity of a native dictionary (a new layout / cascade / token pass is a new dictionary).
    private static func identity<K, V>(_ d: [K: V]) -> UInt { unsafeBitCast(d, to: UInt.self) }

    static func makeIfWanted(document: HNode, styles: [UUID: ResolvedStyle], rects: [UUID: CGRect],
                             hints: RendererLayoutHints, tokens: [UUID: Int], session: HydraBuildSession?) -> HydraAccessibilitySnapshot? {
        guard HydraAccessibility.wanted else { return nil }
        let key = [identity(styles), identity(rects), identity(tokens), identity(hints.fragmentRects), UInt(bitPattern: document.id.hashValue)]
        if let prev = session?.accessibility, prev.key == key {
            HydraAccessibility.log("snapshot reused (layout unchanged)")
            return prev
        }
        var snap = make(document: document, styles: styles, rects: rects, hints: hints)
        snap.key = key
        session?.accessibility = snap
        return snap
    }

    private static let skipTags: Set<String> = ["head", "script", "style", "template", "noscript", "title", "meta", "link",
                                                "base", "iframe", "frame", "object", "embed", "datalist", "option", "optgroup"]
    private static let landmarkTags: [String: String] = ["nav": "navigation", "main": "main", "aside": "complementary",
                                                         "header": "banner", "footer": "contentinfo", "search": "search"]
    private static let landmarkRoles: Set<String> = ["navigation", "main", "banner", "contentinfo", "complementary",
                                                     "search", "form", "region"]

    private struct Ctx { var block: UUID; var fixed: Bool; var scrollers: [String]; var hidden: Bool }
    private enum Work { case node(HNode, Ctx), endBlock, endLandmark }

    static func make(document: HNode, styles: [UUID: ResolvedStyle], rects: [UUID: CGRect],
                     hints: RendererLayoutHints) -> HydraAccessibilitySnapshot {
        let t0 = CFAbsoluteTimeGetCurrent()
        var snap = HydraAccessibilitySnapshot(document: document.id)
        var levels: [[Item]] = [[]]
        var landmarks: [Item] = []
        var text = ""
        var textRects: [CGRect] = []
        var textCtx: Ctx? = nil
        var textNode: UUID? = nil

        func emit(_ item: Item) {
            levels[levels.count - 1].append(item)
            snap.count += 1
        }
        func flush() {
            defer { text = ""; textRects = []; textCtx = nil; textNode = nil }
            let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty, let ctx = textCtx, let node = textNode else { return }
            let frame = textRects.reduce(CGRect.null) { $0.union($1) }
            guard !frame.isNull, frame.width > 0, frame.height > 0 else { return }
            emit(Item(node: node, role: .text, label: s, frame: frame, fixed: ctx.fixed, scrollers: ctx.scrollers))
        }
        func frame(of n: HNode) -> CGRect? {
            if let boxes = hints.inlinePaintBoxes[n.id] ?? hints.fragmentRects[n.id], !boxes.isEmpty {
                let u = boxes.reduce(CGRect.null) { $0.union($1) }
                if !u.isNull, u.width > 0, u.height > 0 { return u }
            }
            if let r = rects[n.id], r.width > 0, r.height > 0 { return r }
            return nil
        }

        document.withReadBatch {
            guard let root = document.nodeType == .document ? document.children.first(where: { $0.nodeType == .element }) ?? document : document as HNode? else { return }
            var work: [Work] = [.node(root, Ctx(block: root.id, fixed: false, scrollers: [], hidden: false))]
            var visited = 0
            while let w = work.popLast() {
                visited += 1
                if visited > 200_000 { break }
                switch w {
                case .endBlock:
                    flush()
                    continue
                case .endLandmark:
                    flush()
                    var lm = landmarks.removeLast()
                    lm.children = levels.removeLast()
                    if !lm.children.isEmpty {
                        let u = lm.children.reduce(CGRect.null) { $0.union($1.frame) }
                        if !u.isNull { lm.frame = u }
                        levels[levels.count - 1].append(lm)
                    } else {
                        snap.count -= 1
                    }
                    continue
                case .node(let n, var ctx):
                    switch n.nodeType {
                    case .text:
                        guard !ctx.hidden, let raw = n.textContent, !isHTMLWhitespaceOnly(raw) else { continue }
                        if let c = textCtx, c.block != ctx.block { flush() }
                        let piece = collapse(raw)
                        text += (text.hasSuffix(" ") && piece.hasPrefix(" ")) ? String(piece.dropFirst()) : piece
                        textCtx = textCtx ?? ctx
                        textNode = textNode ?? n.id
                        if let fr = hints.fragmentRects[n.id] { textRects.append(contentsOf: fr) }
                        else if let p = n.parent, let r = frame(of: p) { textRects.append(r) }
                        continue
                    case .element, .document:
                        break
                    default:
                        continue
                    }
                    if n.nodeType == .document {
                        for c in n.children.reversed() { work.append(.node(c, ctx)) }
                        continue
                    }
                    let tag = n.lowercasedTagName ?? ""
                    if skipTags.contains(tag) { continue }
                    guard let st = styles[n.id], st.display != .none else { continue }
                    let attrs = n.attributes
                    if attrs["aria-hidden"]?.lowercased() == "true" || attrs["hidden"] != nil && st.display == .none { continue }
                    if attrs["inert"] != nil { continue }
                    ctx.hidden = st.visibility != .visible
                    if st.position == .fixed || hints.fixedNodeIDs.contains(n.id) { ctx.fixed = true }
                    let inline: Bool
                    switch st.display {
                    case .inline, .contents: inline = true
                    default: inline = false
                    }
                    let role = attrs["role"]?.lowercased().split(separator: " ").first.map(String.init)
                    // A leaf the reader speaks as one element.
                    if !ctx.hidden, let item = leaf(n, tag: tag, role: role, attrs: attrs, style: st, ctx: ctx,
                                                    frame: frame(of: n), styles: styles, document: document) {
                        flush()
                        emit(item)
                        continue
                    }
                    if role == "presentation" || role == "none" || tag == "svg" {
                        if tag == "svg" { continue }
                    }
                    // Landmarks group what is inside them.
                    var landmark: String? = nil
                    if let r = role, landmarkRoles.contains(r) { landmark = r }
                    else if role == nil, let l = landmarkTags[tag] { landmark = l }
                    else if role == nil, tag == "form", attrs["aria-label"] != nil || attrs["aria-labelledby"] != nil { landmark = "form" }
                    else if role == nil, tag == "section", attrs["aria-label"] != nil || attrs["aria-labelledby"] != nil { landmark = "region" }
                    if !inline { flush(); ctx.block = n.id }
                    let ox = st.overflowX ?? .visible, oy = st.overflowY ?? .visible
                    let scrolls = ox == .scroll || ox == .auto || oy == .scroll || oy == .auto
                    var childCtx = ctx
                    if scrolls { childCtx.scrollers.append(n.id.uuidString) }
                    if let landmark {
                        flush()
                        let name = accessibleName(n, attrs: attrs, document: document, subtree: false) ?? ""
                        landmarks.append(Item(node: n.id, role: .landmark(landmark), label: name, frame: frame(of: n) ?? .zero,
                                              fixed: ctx.fixed, scrollers: ctx.scrollers))
                        snap.count += 1
                        levels.append([])
                        work.append(.endLandmark)
                    } else if !inline {
                        work.append(.endBlock)
                    }
                    let kids = PseudoElementStore.shared.flowChildren(of: n)
                    for c in kids.reversed() { work.append(.node(c, childCtx)) }
                }
            }
            flush()
        }
        while levels.count > 1 {   // unbalanced (the walk stopped early): fold open landmarks in
            var lm = landmarks.removeLast()
            lm.children = levels.removeLast()
            levels[levels.count - 1].append(lm)
        }
        snap.items = levels[0]
        snap.ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        HydraAccessibility.log(String(format: "snapshot %d items in %.1f ms", snap.count, snap.ms))
        return snap
    }

    private static func collapse(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        var space = false
        for ch in s.unicodeScalars {
            if ch == " " || ch == "\n" || ch == "\t" || ch == "\r" || ch == "\u{0C}" {
                space = true
            } else {
                if space { out.append(" ") }
                space = false
                out.unicodeScalars.append(ch)
            }
        }
        if space { out.append(" ") }
        return out
    }

    /// The element as one reader element, when it is one (link, button, heading, image, field …).
    private static func leaf(_ n: HNode, tag: String, role: String?, attrs: [String: String], style: ResolvedStyle,
                             ctx: Ctx, frame: CGRect?, styles: [UUID: ResolvedStyle], document: HNode) -> Item? {
        var r: Role? = nil
        switch role {
        case "link": r = .link
        case "button", "menuitem", "tab", "switch", "option", "menuitemcheckbox", "menuitemradio": r = .button
        case "heading": r = .heading(Int(attrs["aria-level"] ?? "") ?? 2)
        case "img", "image": r = .image
        case "textbox", "combobox": r = .textField(secure: false, search: false)
        case "searchbox": r = .textField(secure: false, search: true)
        case "checkbox": r = .checkbox
        case "radio": r = .radio
        default: break
        }
        if r == nil, role == nil || role == "presentation" || role == "none" || role == "group" || role == "generic" {
            switch tag {
            case "a", "area": if attrs["href"] != nil { r = .link }
            case "button", "summary": r = .button
            case "h1", "h2", "h3", "h4", "h5", "h6": r = .heading(Int(String(tag.dropFirst())) ?? 2)
            case "img":
                if role == "presentation" || role == "none" { return nil }
                if let alt = attrs["alt"], alt.trimmingCharacters(in: .whitespaces).isEmpty { return nil }   // decorative
                r = .image
            case "select": r = .popup
            case "textarea": r = .textField(secure: false, search: false)
            case "input":
                switch (attrs["type"] ?? "text").lowercased() {
                case "hidden": return nil
                case "button", "submit", "reset", "image": r = .button
                case "checkbox": r = .checkbox
                case "radio": r = .radio
                case "password": r = .textField(secure: true, search: false)
                case "search": r = .textField(secure: false, search: true)
                case "range", "color", "file": r = .button
                default: r = .textField(secure: false, search: false)
                }
            default:
                if let ce = attrs["contenteditable"], ce.isEmpty || ce.lowercased() == "true" || ce.lowercased() == "plaintext-only" {
                    r = .textField(secure: false, search: false)
                }
            }
        }
        guard let role = r, let frame else { return nil }
        var name = accessibleName(n, attrs: attrs, document: document, subtree: true) ?? ""
        var value: String? = nil
        var selected = false
        switch role {
        case .textField(let secure, _):
            let v = tag == "textarea" ? (attrs["value"] ?? n.textDescendants) : (attrs["value"] ?? "")
            value = secure ? String(repeating: "•", count: v.count) : v
            if name.isEmpty || name == v { name = label(of: n, attrs: attrs, document: document) ?? "" }
            if name.isEmpty { name = attrs["placeholder"] ?? attrs["title"] ?? "" }
        case .checkbox, .radio:
            selected = attrs["checked"] != nil || attrs["aria-checked"]?.lowercased() == "true"
            if name.isEmpty { name = label(of: n, attrs: attrs, document: document) ?? "" }
        case .popup:
            if name.isEmpty { name = label(of: n, attrs: attrs, document: document) ?? "" }
            let options = n.querySelectorAll("option")
            let chosen = options.first(where: { $0.attributes["selected"] != nil }) ?? options.first
            value = chosen.map { collapse($0.textDescendants).trimmingCharacters(in: .whitespaces) }
        case .button:
            if tag == "input", name.isEmpty {
                let type = (attrs["type"] ?? "").lowercased()
                name = attrs["value"] ?? attrs["alt"] ?? (type == "submit" ? "Submit" : type == "reset" ? "Reset" : "")
            }
        case .image:
            if name.isEmpty { name = attrs["title"] ?? "" }
            if name.isEmpty { return nil }   // an unnamed image: Safari skips it too
        default: break
        }
        if name.isEmpty, role == .link, let href = attrs["href"] { name = href }
        if case .heading = role, name.isEmpty { return nil }
        let disabled = attrs["disabled"] != nil || attrs["aria-disabled"]?.lowercased() == "true"
        return Item(node: n.id, role: role, label: name, value: value, frame: frame, fixed: ctx.fixed,
                    scrollers: ctx.scrollers, disabled: disabled, selected: selected)
    }

    /// The accessible name (ARIA naming, the common steps): `aria-labelledby`, `aria-label`, `alt`, the subtree's
    /// text and images' alt (`subtree`), `title`.
    private static func accessibleName(_ n: HNode, attrs: [String: String], document: HNode, subtree: Bool) -> String? {
        if let ids = attrs["aria-labelledby"], !ids.isEmpty {
            let parts = ids.split(separator: " ").compactMap { id -> String? in
                guard let el = document.querySelector("[id=\"\(id.replacingOccurrences(of: "\"", with: "\\\""))\"]") else { return nil }
                let s = collapse(el.textDescendants).trimmingCharacters(in: .whitespaces)
                return s.isEmpty ? nil : s
            }
            if !parts.isEmpty { return parts.joined(separator: " ") }
        }
        if let l = attrs["aria-label"]?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty { return l }
        if let alt = attrs["alt"]?.trimmingCharacters(in: .whitespacesAndNewlines), !alt.isEmpty { return alt }
        if subtree {
            let s = subtreeText(n)
            if !s.isEmpty { return s }
        }
        if let t = attrs["title"]?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        return nil
    }

    /// Text of a subtree (hidden parts skipped, images' alt / aria-label in), collapsed, at most 400 characters.
    private static func subtreeText(_ n: HNode) -> String {
        var out = ""
        var titles = ""   // descendants' `title`: the name when there is no text (an icon in a link)
        var stack = PseudoElementStore.shared.flowChildren(of: n).reversed().map { $0 }
        var seen = 0
        while let c = stack.popLast(), seen < 600, out.count < 400 {
            seen += 1
            switch c.nodeType {
            case .text:
                if let t = c.textContent { out += collapse(t) }
            case .element:
                let a = c.attributes
                if a["aria-hidden"]?.lowercased() == "true" { continue }
                let tag = c.lowercasedTagName ?? ""
                if skipTags.contains(tag) { continue }
                if let l = a["aria-label"], !l.isEmpty { out += " \(l) "; continue }
                if titles.isEmpty, let t = a["title"], !t.isEmpty { titles = t }
                if tag == "img" || tag == "svg" {
                    if let alt = a["alt"] ?? a["title"], !alt.isEmpty { out += " \(alt) " }
                    continue
                }
                stack.append(contentsOf: PseudoElementStore.shared.flowChildren(of: c).reversed())
            default: break
            }
        }
        let text = collapse(out).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? titles : text
    }

    /// A form control's `<label>`: `for=` its id, else the label around it (its text without the control's).
    private static func label(of n: HNode, attrs: [String: String], document: HNode) -> String? {
        if let id = attrs["id"], !id.isEmpty, let l = labelFor(id: id, document: document) { return l }
        var p = n.parent
        var hops = 0
        while let cur = p, hops < 6 {
            hops += 1
            if cur.lowercasedTagName == "label" {
                let s = subtreeText(cur)
                return s.isEmpty ? nil : s
            }
            p = cur.parent
        }
        return nil
    }

    private static func labelFor(id: String, document: HNode) -> String? {
        guard let label = document.querySelector("label[for=\"\(id.replacingOccurrences(of: "\"", with: "\\\""))\"]") else { return nil }
        let s = collapse(label.textDescendants).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }
}

#if canImport(UIKit) && !os(watchOS)

// MARK: - Main: the view's accessibility elements

@MainActor
final class HydraAccessibilityController {
    weak var view: HydraRenderView?
    private(set) var snapshot: HydraAccessibilitySnapshot?
    private var elements: [Any]?
    private var observer: NSObjectProtocol?
    private var lastDocument: UUID?
    private var askedRebuild = false

    init(view: HydraRenderView) {
        self.view = view
        guard !HydraAccessibility.legacy else { return }
        if UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning || HydraAccessibility.testDumpDelay != nil {
            HydraAccessibility.setWanted(true)
        }
        observer = NotificationCenter.default.addObserver(forName: UIAccessibility.voiceOverStatusDidChangeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                let on = UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
                if on { self?.want() }
            }
        }
        if let delay = HydraAccessibility.testDumpDelay {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.dump() }
        }
    }

    /// Assistive technology asked: snapshots from now on, and one now if the shown list has none.
    func want() {
        guard !HydraAccessibility.legacy else { return }
        HydraAccessibility.setWanted(true)
        if snapshot == nil, !askedRebuild {
            askedRebuild = true
            view?.overlayRequestRebuild()
        }
    }

    func snapshotDidArrive(_ s: HydraAccessibilitySnapshot?) {
        guard !HydraAccessibility.legacy, let s else { return }
        let changed = snapshot.map { $0.key != s.key } ?? true
        let newDocument = lastDocument != nil && lastDocument != s.document
        lastDocument = s.document
        snapshot = s
        askedRebuild = false
        guard changed else { return }
        elements = nil
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: newDocument ? .screenChanged : .layoutChanged, argument: nil)
        }
        HydraAccessibility.log("shown snapshot: \(s.count) items\(newDocument ? " (new document: screen changed)" : "")")
    }

    func accessibilityElements() -> [Any]? {
        guard !HydraAccessibility.legacy, let view else { return nil }
        want()
        if let elements { return elements }
        guard let snapshot else { return [] }
        let out = snapshot.items.map { make($0, container: view) }
        elements = out
        return out
    }

    private func make(_ item: HydraAccessibilitySnapshot.Item, container: Any) -> UIAccessibilityElement {
        if case .landmark(let kind) = item.role {
            let c = HydraAXElement(accessibilityContainer: container)
            c.setUp(item, view: view)
            c.isAccessibilityElement = false
            c.accessibilityContainerType = .landmark
            c.accessibilityLabel = item.label.isEmpty ? kind : "\(item.label), \(kind)"
            c.accessibilityElements = item.children.map { make($0, container: c) }
            return c
        }
        let e = HydraAXElement(accessibilityContainer: container)
        e.setUp(item, view: view)
        return e
    }

    /// `HYDRADOM_TEST_A11Y_DUMP`: the elements as VoiceOver gets them.
    func dump() {
        guard let view else { return }
        let els = view.accessibilityElements ?? []
        if snapshot == nil {   // the first query started the snapshot: print once it is shown
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.dump() }
            return
        }
        print("[HydraA11y] dump: \(snapshot?.count ?? 0) items, \(els.count) top-level elements; view origin in window \(view.convert(CGPoint.zero, to: nil)) window=\(view.window != nil)")
        func line(_ e: Any, depth: Int) {
            guard let el = e as? UIAccessibilityElement else { return }
            let pad = String(repeating: "  ", count: depth)
            let f = el.accessibilityFrame
            let kind = (el as? HydraAXElement)?.roleName ?? "?"
            print("[HydraA11y] \(pad)\(kind) \"\(el.accessibilityLabel ?? "")\"\(el.accessibilityValue.map { " value=\"\($0)\"" } ?? "") frame=\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height))")
            for c in el.accessibilityElements ?? [] { line(c, depth: depth + 1) }
        }
        for e in els { line(e, depth: 0) }
        // `HYDRADOM_TEST_A11Y_ACTIVATE=<label>`: VoiceOver's double tap on the first element with that label.
        if let want = ProcessInfo.processInfo.environment["HYDRADOM_TEST_A11Y_ACTIVATE"] {
            func find(_ list: [Any]) -> UIAccessibilityElement? {
                for e in list {
                    guard let el = e as? UIAccessibilityElement else { continue }
                    if el.isAccessibilityElement, el.accessibilityLabel == want { return el }
                    if let hit = find(el.accessibilityElements ?? []) { return hit }
                }
                return nil
            }
            let el = find(els)
            print("[HydraA11y] test activate \"\(want)\" -> \(el.map { $0.accessibilityActivate() } ?? false)")
        }
        fflush(stdout)
    }
}

@MainActor
final class HydraAXElement: UIAccessibilityElement {
    private var item: HydraAccessibilitySnapshot.Item?
    private weak var view: HydraRenderView?

    var roleName: String {
        guard let item else { return "?" }
        switch item.role {
        case .text: return "text"
        case .heading(let l): return "heading\(l)"
        case .link: return "link"
        case .button: return "button"
        case .image: return "image"
        case .textField(let secure, let search): return secure ? "secureField" : search ? "searchField" : "textField"
        case .checkbox: return "checkbox"
        case .radio: return "radio"
        case .popup: return "popup"
        case .landmark(let k): return "landmark(\(k))"
        }
    }

    func setUp(_ item: HydraAccessibilitySnapshot.Item, view: HydraRenderView?) {
        self.item = item
        self.view = view
        isAccessibilityElement = true
        accessibilityLabel = item.label
        accessibilityValue = item.value
        var traits: UIAccessibilityTraits = []
        switch item.role {
        case .text: traits = .staticText
        case .heading: traits = .header
        case .link: traits = .link
        case .button, .popup: traits = .button
        case .image: traits = .image
        case .textField(_, let search):
            traits = search ? .searchField : []
            accessibilityHint = String(localized: "Double tap to edit.")
        case .checkbox, .radio:
            traits = item.role == .checkbox ? .toggleButton : .button
            accessibilityValue = item.role == .checkbox ? (item.selected ? "1" : "0") : nil
            if item.selected { traits.insert(.selected) }
        case .landmark: traits = []
        }
        if item.disabled { traits.insert(.notEnabled) }
        accessibilityTraits = traits
    }

    /// The element's box now (the page's scroll, inner scrollers, fixed boxes), in screen coordinates.
    override var accessibilityFrame: CGRect {
        get {
            guard let item, let view else { return super.accessibilityFrame }
            var r = item.frame
            if case .landmark = item.role {
                r = (accessibilityElements ?? []).compactMap { ($0 as? UIAccessibilityElement)?.accessibilityFrame }
                    .reduce(CGRect.null) { $0.union($1) }
                return r.isNull ? .zero : r
            }
            let offset = view.overlayDocumentOffset
            for id in item.scrollers {
                if let o = view.overlayScrollerOffset(id) { r = r.offsetBy(dx: -o.x, dy: -o.y) }
            }
            if item.fixed { r = r.offsetBy(dx: offset.x, dy: offset.y) }
            guard let window = view.window else { return UIAccessibility.convertToScreenCoordinates(r, in: view) }
            return window.convert(view.convert(r, to: window), to: window.screen.coordinateSpace)
        }
        set { super.accessibilityFrame = newValue }
    }

    /// A real tap at the box's centre: links follow, buttons click, fields take the keyboard.
    override func accessibilityActivate() -> Bool {
        guard let item, let view else { return false }
        var r = item.frame
        for id in item.scrollers {
            if let o = view.overlayScrollerOffset(id) { r = r.offsetBy(dx: -o.x, dy: -o.y) }
        }
        if item.fixed { let o = view.overlayDocumentOffset; r = r.offsetBy(dx: o.x, dy: o.y) }
        HydraAccessibility.log("activate \(roleName) \"\(item.label)\" at \(Int(r.midX)),\(Int(r.midY))")
        view.overlayScriptedTap(documentPoint: CGPoint(x: r.midX, y: r.midY))
        return true
    }
}

extension HydraRenderView {
    override var isAccessibilityElement: Bool {
        get { HydraAccessibility.legacy ? super.isAccessibilityElement : false }
        set { super.isAccessibilityElement = newValue }
    }
    override var accessibilityElements: [Any]? {
        get { HydraAccessibility.legacy ? super.accessibilityElements : accessibility.accessibilityElements() }
        set { super.accessibilityElements = newValue }
    }
}
#endif
