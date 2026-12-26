import Foundation

// MARK: - Frames of another origin on Just pages
//
// The browser app gives every cross-origin `<iframe>` its own realm (JS/JeffJSFrameRealms.swift on JeffJS, and on Just
// the browser's `JustPageFrameHost` since 2026-12-23): the frame's scripts run with its own origin for `location`,
// fetches, cookies and storage, and the two sides see each other only through cross-origin WindowProxy views
// (JS/CrossOriginWindows.swift; Just's Page/CrossOriginWindow.swift). Ported here (the browser's rules;
// CrossOriginWindows.swift is not in the package, so its origin helpers are repeated below):
//   - a realm per frame of another origin (`configureCrossOriginFrame`), its window seen through Just's views;
//   - storage partitioned as Safari's: localStorage, sessionStorage and IndexedDB of a frame whose site differs from
//     the top page's are keyed by (frame origin, top-level site); cookies are the top-level site's jar
//     (HydraCookieJars), scoped by the frame's own URL;
//   - `sandbox` as Safari: without allow-same-origin the document has an opaque origin ("null": storage and
//     document.cookie throw SecurityError, every other window is cross-origin), its scripts still run with
//     allow-scripts; allow-forms gates form submission, allow-popups window.open / target=_blank, allow-top-navigation
//     (or allow-top-navigation-by-user-activation after a tap) a navigation of the top page;
//   - frame navigation: a frame's own `location`, links in it, another origin's `frames[i].location = …`.
// Switches: `HYDRADOM_JB_XO_FRAMES_LEGACY=1` (the browser's `HYDRADOM_CROSS_ORIGIN_FRAMES=0` too) = cross-origin frames paint
// without scripts (old); `HYDRADOM_JB_FRAME_SANDBOX_LEGACY=1` = a sandboxed frame without allow-same-origin runs no script
// (old); `HYDRADOM_JB_FRAME_STORAGE_PARTITION_LEGACY=1` = a third-party frame's storage is its origin's, unpartitioned;
// `HYDRADOM_JB_XO_FRAMES_DEBUG=1` prints `[XOFrames] …` (realms, navigations, sandbox refusals, partitions).
nonisolated enum HydraCrossOriginFrames {
    static var legacy: Bool { NestedBrowsingContextStore.crossOriginFramesLegacy }
    static let sandboxLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JB_FRAME_SANDBOX_LEGACY"] == "1"
    static let partitionLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JB_FRAME_STORAGE_PARTITION_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_JB_XO_FRAMES_DEBUG"] == "1"
    @inline(__always) static func log(_ s: @autoclosure () -> String) { if debug { print("[XOFrames] " + s()) } }

    static let announce: Void = {
        if legacy { print("[XOFrames] frames of another origin run no script (HYDRADOM_JB_XO_FRAMES_LEGACY=1)") }
        if sandboxLegacy { print("[XOFrames] sandboxed frames without allow-same-origin run no script (HYDRADOM_JB_FRAME_SANDBOX_LEGACY=1)") }
        if partitionLegacy { print("[XOFrames] third-party frame storage is not partitioned (HYDRADOM_JB_FRAME_STORAGE_PARTITION_LEGACY=1)") }
    }()

    /// The HTML origin serialization of a document URL (CrossOriginWindows.serializedOrigin).
    static func serializedOrigin(of url: URL) -> String {
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "file" { return "file://" }
        guard ["http", "https", "ws", "wss"].contains(scheme), let host = url.host?.lowercased(), !host.isEmpty else { return "null" }
        let defaultPort = (scheme == "https" || scheme == "wss") ? 443 : 80
        let h = host.contains(":") ? "[\(host)]" : host
        if let p = url.port, p != defaultPort { return "\(scheme)://\(h):\(p)" }
        return "\(scheme)://\(h)"
    }

    /// `document.referrer` of a frame of another origin under the default policy (strict-origin-when-cross-origin):
    /// the embedder's origin, nothing on an https → http downgrade (the browser's `crossOriginReferrer`).
    static func crossOriginReferrer(from source: URL, to target: URL) -> String {
        guard ["http", "https"].contains(source.scheme ?? ""), !(source.scheme == "https" && target.scheme == "http") else { return "" }
        let origin = serializedOrigin(of: source)
        return origin == "null" ? "" : origin + "/"
    }

    /// The storage key of a frame document (HTML storage key = top-level site + origin, as Safari partitions it):
    /// the origin itself when the frame is on the top page's site, else `origin^site`. nil: an opaque origin.
    static func storageKey(frameURL: URL, topURL: URL) -> String? {
        let origin = serializedOrigin(of: frameURL)
        guard origin != "null" else { return nil }
        if partitionLegacy { return origin }
        let topSite = HydraCookieJars.site(for: topURL), frameSite = HydraCookieJars.site(for: frameURL)
        return topSite == frameSite ? origin : origin + "^" + topSite
    }

    /// The sandbox flags in force for `element`'s document: its own `sandbox` and every container's above it (HTML
    /// "determine the creation sandboxing flags": a nested document inherits its parent's). nil: not sandboxed.
    @MainActor static func effectiveSandbox(of element: HNode, top: HNode) -> Set<String>? {
        var tokens: Set<String>?
        var current: HNode? = element
        var visited = Set<UUID>()
        while let el = current, visited.insert(el.id).inserted {
            if let own = NestedBrowsingContextStore.sandboxTokens(of: el) {
                tokens = tokens.map { $0.intersection(own) } ?? Set(own)
            }
            guard let root = NestedBrowsingContextStore.documentRoot(of: el), root != top,
                  let parent = NestedBrowsingContextStore.shared.context(owningDocument: root) else { break }
            current = parent.container
        }
        return tokens
    }
}
