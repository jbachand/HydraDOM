import Foundation

// MARK: - Tap haptics: is the tapped element actionable? (2026-10-23)
//
// A tap on something the page reacts to gets a light haptic at once, on the main thread, before the page's click runs
// (the page thread may be busy for seconds on a social site). So the answer comes from the DOM and the last resolved
// styles only — never from JS: the listener store lives on the page thread, and React/Preact delegate every handler to
// the root, so "has a click listener" says nothing anyway.
//
// Actionable = the hit node or an ancestor (up to <body>) is a link with an href, an enabled form
// control / button / summary / label, has an ARIA widget role, an inline `on…` click attribute or a
// non-negative `tabindex`, or the hit node's computed `cursor` is `pointer` (it inherits, so the text
// inside a `div` button styled as one counts; that is how most React buttons and "See more" read).
// Plain text, `cursor: auto` boxes and the canvas are not. Whether the click then does anything is
// still the page's call; this only decides the feedback.
nonisolated enum TapActionability {
    /// `HYDRADOM_TAP_HAPTICS=0` turns the haptic off (phone and watch).
    static let enabled: Bool = ProcessInfo.processInfo.environment["HYDRADOM_TAP_HAPTICS"] != "0"
    static let debug: Bool = ProcessInfo.processInfo.environment["HYDRADOM_TAP_HAPTICS_DEBUG"] == "1"

    private static let controlTags: Set<String> = ["button", "select", "textarea", "summary", "label", "option", "details"]
    private static let widgetRoles: Set<String> = [
        "button", "link", "menuitem", "menuitemcheckbox", "menuitemradio", "tab", "checkbox", "radio",
        "switch", "option", "treeitem", "combobox", "slider", "spinbutton",
    ]
    private static let clickAttributes = ["onclick", "onmousedown", "onmouseup", "onpointerdown", "onpointerup",
                                          "ontouchstart", "ontouchend"]

    /// True when a tap on `node` should give feedback. `style` returns an element's resolved style.
    static func isActionable(_ node: HNode, href: String? = nil, style: (UUID) -> ResolvedStyle?) -> Bool {
        if let href, !href.isEmpty { return true }
        // The element the finger is on (text nodes and generated boxes resolve to their element).
        var cur: HNode? = node
        while let c = cur, c.nodeType != .element || c.tagName == PseudoElementStore.tagName { cur = c.parent }
        guard let target = cur else { return false }
        if let s = style(target.id) {
            if s.pointerEvents == .none { return false }
            if s.cursor == .pointer { return true }
        }
        var hops = 0
        cur = target
        while let c = cur, hops < 40 {
            if c.nodeType == .element {
                let tag = c.tagName ?? ""
                if tag == "body" || tag == "html" { return false }
                if elementIsActionable(c, tag: tag) { return true }
            }
            cur = c.parent
            hops += 1
        }
        return false
    }

    /// One element's own test (no styles, no ancestors); `HydraTapSnapshot` records it off main.
    static func elementIsActionable(_ e: HNode, tag: String) -> Bool {
        let a = e.attributes
        switch tag {
        case "a", "area":
            if a["href"] != nil { return true }
        case "input":
            return (a["type"]?.lowercased() ?? "") != "hidden" && a["disabled"] == nil
        default:
            if controlTags.contains(tag) { return a["disabled"] == nil }
        }
        if let role = a["role"]?.lowercased(), widgetRoles.contains(role) { return a["aria-disabled"] != "true" }
        if let t = a["tabindex"], let n = Int(t.trimmingCharacters(in: .whitespaces)), n >= 0 { return true }
        if a["contenteditable"].map({ $0.lowercased() != "false" }) == true { return true }
        for name in clickAttributes where a[name] != nil { return true }
        return false
    }
}

// MARK: - Text entry controls

/// Is `node` a control the keyboard types into: an enabled, writable `textarea`, a text-like `input`, or a
/// `contenteditable` host. Shared by the browser's tap path and HydraDOM's text editor (moved out of `PageEngine` so
/// HydraDOM does not name the browser, 2026-12-22).
nonisolated enum TextEntryControl {
    static func isTextEntryControl(_ node: HNode) -> Bool {
        let tag = (node.tagName ?? "").lowercased()
        if node.attributes["disabled"] != nil || node.attributes["readonly"] != nil { return false }
        if tag == "textarea" { return true }
        if tag == "input" {
            let t = (node.attributes["type"] ?? "text").lowercased()
            return ["text", "search", "email", "url", "tel", "password", "number", ""].contains(t)
        }
        if let ce = node.attributes["contenteditable"]?.lowercased() { return ce != "false" }
        return false
    }
}
