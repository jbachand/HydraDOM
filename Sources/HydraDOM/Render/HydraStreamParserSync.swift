#if canImport(UIKit) && !os(watchOS)
import Foundation
import Just

// MARK: - The stream parser's insertions reach Just's DOM caches
//
// Just caches what it derives from the document and keys the caches on the page's DOM version: live collections
// (`getElementsByTagName`, `children` …), the window's named properties (`window.a` / bare `a` for `id=a`), the body's
// window event handlers. Script writes move that version; the host's own writes do not, and the host must say so with
// `JustContext.domTreeDidChange()` (JustPageFrameHost does after every parser step of a frame document). The stream
// page's parser never did, so a cache first filled while the document was still short kept answering for it: the
// named-property table built by the first global-variable miss of the boot (no elements yet) answered "Can't find
// variable: a" for the rest of the page, and a collection read in the head stayed empty after the body parsed.
//
// Now each parser step that changed the tree calls `domTreeDidChange()` on the page thread before anything else runs
// there (inline in stage 2, where the parser is on the page thread; queued ahead of the next parser script in stage 1).
// `HYDRADOM_STREAM_PARSER_DOM_SYNC_LEGACY=1` = never (old); `HYDRADOM_STREAM_PARSER_DOM_SYNC_DEBUG=1` counts the calls.
nonisolated enum HydraStreamParserSync {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_PARSER_DOM_SYNC_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_PARSER_DOM_SYNC_DEBUG"] == "1"
    nonisolated(unsafe) static var calls = 0
}

nonisolated extension HydraScriptCore {
    /// The stream parser changed the tree (pipeline thread): Just recomputes what it cached from the document.
    func parserChangedTree() {
        guard !HydraStreamParserSync.legacy else { return }
        let body: @JeffJSHostActor @Sendable () -> Void = { [self] in
            guard let page, page.isOpen, !abort.isRetired, let ctx = page.context else { return }
            ctx.domTreeDidChange()
            if HydraStreamParserSync.debug {
                HydraStreamParserSync.calls += 1
                if HydraStreamParserSync.calls % 50 == 1 { print("[HydraParserSync] domTreeDidChange #\(HydraStreamParserSync.calls)") }
            }
        }
        if HostHop.threaded, HostHop.onHostThread { JeffJSHostActor.assumeIsolated { body() } } else { HostHop.toHost(body) }
    }
}
#endif
