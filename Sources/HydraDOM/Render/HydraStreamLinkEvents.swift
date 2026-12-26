// HydraStreamLinkEvents.swift — `<link rel=stylesheet>` load / error events and the window `load` wait on stream pages.
//
// Port of `ScriptEngine.waitForDocumentStylesheets` (HTML §4.6.7 "link type stylesheet" + "the end"): every connected
// `<link rel=stylesheet href>` (parser- or script-inserted) delays the window `load` until its sheet is fetched, then
// gets a non-bubbling `load` (or `error`). Stream pages fired neither, so a loader that waits for a sheet's `onload`
// never finished (a listings site's boot curtain stayed up: a white page). After the window `load`, a link a script
// inserts (or whose href / rel changes) gets its event when its sheet arrives, as in Safari (`noteMutation`; the
// browser app fires only the ones present before `load`). Each link fires once per href. The sheet comes from the
// shared HTTP cache (the stream's own sheet fetch asks for the same URL).
//
// `HYDRADOM_LINK_EVENTS_LEGACY=1` = no events, `load` does not wait (old). `HYDRADOM_LINK_EVENTS_DEBUG=1` prints
// `[HydraLinkEvents]` lines.

#if canImport(UIKit) && !os(watchOS)
import Foundation
import QuartzCore
import Synchronization
import Just

nonisolated enum HydraStreamLinkEvents {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_LINK_EVENTS_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_LINK_EVENTS_DEBUG"] == "1"
    /// `HYDRADOM_LINK_SCAN_LEGACY=1`: every collect resolves the document base URL first (a whole-document walk for
    /// `<base>`, on every childList mutation after `load`: a media site's hydration spent ~2.7 s of a 3 s window
    /// there). Otherwise the base URL is resolved only when a stylesheet link is found, and a mutation that adds no
    /// element is not scanned. `HYDRADOM_LINK_SCAN_DEBUG=1` prints the scans that found links and a count every 500
    /// scans.
    static let scanLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_LINK_SCAN_LEGACY"] == "1"
        if on { print("[HydraLinkEvents] base URL resolved on every mutation scan (HYDRADOM_LINK_SCAN_LEGACY=1)") }
        return on
    }()
    static let scanDebug = ProcessInfo.processInfo.environment["HYDRADOM_LINK_SCAN_DEBUG"] == "1"
    private static let scans = Atomic<Int>(0)

    typealias Link = (node: HNode, url: URL?, href: String)

    /// Per document: the href each link fired for (or is fetching), and whether the window `load` has passed.
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var keys: [HNodeKey: [HNodeKey: String]] = [:]
        var loaded: Set<HNodeKey> = []
    }
    private static let state = State()

    /// Page thread. Fetches every unfired stylesheet link of `document`, fires its event, then runs `done` (also after
    /// `timeout` seconds; links still pending then get no event, as the browser app).
    static func waitForStylesheets(_ core: HydraScriptCore, document: HNode, timeout: Double = 3,
                                   _ done: @escaping () -> Void) {
        guard !legacy, let page = core.page else { done(); return }
        let docKey = document.hkey
        let links = claim(collect(under: [document], page: page), docKey: docKey)
        nonisolated(unsafe) let finish = done
        let markLoaded: () -> Void = {
            state.lock.withLock { _ = state.loaded.insert(docKey) }
            finish()
        }
        guard !links.isEmpty else { markLoaded(); return }
        if debug { print("[HydraLinkEvents] window load waits for \(links.count) stylesheet(s)") }
        fetchAndFire(links, core: core, userAgent: page.config.userAgent, timeout: timeout, done: markLoaded)
    }

    /// Page thread (the page's DOM mutation hook). After the window `load`: links the mutation inserted, or a link
    /// whose `href` / `rel` changed, get their event when the sheet arrives.
    static func noteMutation(_ core: HydraScriptCore, _ m: JustDOMMutation) {
        guard !legacy, let page = core.page else { return }
        let docKey = page.config.document.hkey
        guard state.lock.withLock({ state.loaded.contains(docKey) }) else { return }
        var roots: [HNode] = []
        switch m.kind {
        case .childList:
            roots = m.addedNodes.compactMap { hnode(host: $0) }
            if !scanLegacy { roots.removeAll { $0.nodeType != .element } }
        case .attributes:
            if m.attributeName == "href" || m.attributeName == "rel", let n = hnode(host: m.target), n.tagName == "link" { roots = [n] }
        default: return
        }
        guard !roots.isEmpty else { return }
        let links = claim(collect(under: roots, page: page), docKey: docKey)
        guard !links.isEmpty else { return }
        if debug { print("[HydraLinkEvents] after load: \(links.count) stylesheet(s) inserted") }
        fetchAndFire(links, core: core, userAgent: page.config.userAgent, timeout: 30, done: {})
    }

    /// Stylesheet links under `roots` (inclusive).
    private static func collect(under roots: [HNode], page: JustPageHost) -> [Link] {
        var resolvedBase: URL? = scanLegacy ? DocumentBaseURL.of(page.config.document, fallback: page.config.url) : nil
        func baseURL() -> URL {
            if let resolvedBase { return resolvedBase }
            let b = DocumentBaseURL.of(page.config.document, fallback: page.config.url)
            resolvedBase = b
            return b
        }
        var links: [Link] = []
        var stack = Array(roots.reversed())
        var visited = 0
        while let n = stack.popLast(), visited < 100_000 {
            visited += 1
            if n.tagName == "link" {
                let rel = (n.attributeValue("rel") ?? "").lowercased().split(whereSeparator: { $0.isWhitespace })
                let href = (n.attributeValue("href") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if rel.contains("stylesheet"), !rel.contains("alternate"), n.attributeValue("disabled") == nil, !href.isEmpty {
                    let url = href.lowercased().hasPrefix("data:") ? URL(string: href)
                        : URL(string: href, relativeTo: baseURL())?.absoluteURL
                    links.append((n, refusedByPolicy(url, page: page) ? nil : url, href))
                }
            } else if n.tagName != "template" && n.tagName != "script" && n.tagName != "style" {
                stack.append(contentsOf: n.childElements.reversed())
            }
        }
        if scanDebug {
            let n = scans.add(1, ordering: .relaxed).newValue
            if !links.isEmpty || n % 500 == 0 { print("[HydraLinkScan] scan \(n): \(visited) nodes, \(links.count) link(s), base \(resolvedBase == nil ? "not resolved" : "resolved")") }
        }
        return links
    }

    /// The page's `HydraNetworkPolicy` covers these fetches too: a refused http(s) URL is never requested and the link
    /// gets `error` (a script-inserted link cannot send data out). `HYDRADOM_LINK_POLICY_LEGACY=1` = links ignore it.
    private static let policyLegacy = ProcessInfo.processInfo.environment["HYDRADOM_LINK_POLICY_LEGACY"] == "1"
    private static func refusedByPolicy(_ url: URL?, page: JustPageHost) -> Bool {
        guard !policyLegacy, let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let allows = page.config.effectiveNetworkPolicy, !allows(url) else { return false }
        if ProcessInfo.processInfo.environment["HYDRADOM_LINK_POLICY_DEBUG"] == "1" {
            print("[HydraStreamLinkEvents] network policy refused stylesheet \(url.host ?? "?")")
        }
        return true
    }

    /// The links not yet fired for their current href; marks them taken.
    private static func claim(_ links: [Link], docKey: HNodeKey) -> [Link] {
        state.lock.withLock {
            var keys = state.keys[docKey] ?? [:]
            let fresh = links.filter { keys[$0.node.hkey] != $0.href }
            for l in fresh { keys[l.node.hkey] = l.href }
            state.keys[docKey] = keys
            return fresh
        }
    }

    private static func fetchAndFire(_ links: [Link], core: HydraScriptCore, userAgent: String, timeout: Double,
                                     done: @escaping () -> Void) {
        let start = CACurrentMediaTime()
        nonisolated(unsafe) let pending = links
        nonisolated(unsafe) let finish = done
        let schedule = HydraScriptCore.schedule(core.abort)
        let results = Results(count: links.count)
        for (i, link) in links.enumerated() {
            guard let url = link.url else { results.set(i, false); continue }
            Task.detached {
                let ok = (try? await HTMLFetcher().fetchStylesheet(url: url, userAgent: userAgent)) != nil
                results.set(i, ok)
            }
        }
        func check() {
            guard !core.abort.isRetired, let page = core.page, page.isOpen else { return }
            let (values, complete) = results.snapshot()
            guard complete || CACurrentMediaTime() - start >= timeout else { schedule(20) { check() }; return }
            for (i, link) in pending.enumerated() {
                guard let ok = values[i] else { continue }   // still pending at the timeout
                _ = page.fire(ok ? "load" : "error", at: link.node)
                if debug { print("[HydraLinkEvents] \(ok ? "load" : "error") \(link.href)") }
            }
            page.pump()
            if debug { print(String(format: "[HydraLinkEvents] fired after %.0f ms", (CACurrentMediaTime() - start) * 1000)) }
            finish()
        }
        check()
    }

    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int: Bool] = [:]
        private let count: Int
        init(count: Int) { self.count = count }
        func set(_ i: Int, _ ok: Bool) { lock.withLock { values[i] = ok } }
        func snapshot() -> ([Int: Bool], Bool) { lock.withLock { (values, values.count == count) } }
    }
}
#endif
