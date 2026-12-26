#if canImport(UIKit) && !os(watchOS)
import Foundation
import Just
import QuartzCore

// MARK: - iframes on browser stream pages (2026-12-25, a browser app parity)
//
// `HydraPage` (and the browser: `renderengine.swift` `reset` + `ScriptEngine.initializeJust`'s frame host) give a
// page's `<iframe>`s their nested browsing contexts: `NestedBrowsingContextStore.shared.reset` at the new document, a
// `JustPageFrameHost` on the page's Just runtime (same-origin frame realms, script-inserted / re-pointed frames through
// its mutation rescans, container `load` events), and `finishParentParsing()` at DOMContentLoaded. The stream page (a
// browser app's URL path) had none of it: `HydraFrameLayouts` paints only contexts the store knows, so every iframe (a
// media site / map embeds, ad and consent frames, a tutorial site' try-it result) stayed an empty box. Ported here for
// browser pages (`HydraNetworkPolicy.all`); since 2026-12-26 on every stream page, a policy other than `.all` reaching
// the store (`resetStore(policy:)`; HydraStreamEveryPage.swift).
//   HYDRADOM_STREAM_FRAMES_LEGACY=1   no frames on stream pages (old)
//   HYDRADOM_STREAM_FRAMES_DEBUG=1    `[HydraStreamFrames]` install / DOMContentLoaded lines (`HYDRADOM_JUST_FRAMES_DEBUG=1`
//                                     and `HYDRADOM_FRAMES_DEBUG=1` print the frame host's and the painter's own)
// The store is process-wide (as on HydraPage). Since 2026-12-26 each stream page registers its document and keeps its
// own frames, policy and hooks beside other pages' (NestedBrowsingContextStore "Several stream pages at once";
// HYDRADOM_PER_PAGE_STORES_LEGACY=1: the newest page owns the store, old).

nonisolated enum HydraStreamFrames {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_FRAMES_LEGACY"] == "1"
        if on { print("[HydraStreamFrames] stream pages have no iframes (HYDRADOM_STREAM_FRAMES_LEGACY=1)") }
        return on
    }()
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_FRAMES_DEBUG"] == "1"
    static var enabled: Bool { !legacy && HydraPage.framesEnabled }

    /// Main, before the page's scripts boot: the store starts over for this document (HydraPage's `reset`).
    /// `policy`: the page's network policy (nil on a browser page): refused frame documents and their sheets are not
    /// requested (HydraStreamEveryPage.swift, 2026-12-26).
    /// `document`: the page's top document. Several pages at once (2026-12-26): the page registers it and its frames
    /// keep their own state beside other pages' (`NestedBrowsingContextStore.registerPage`); without it, or with
    /// `HYDRADOM_PER_PAGE_STORES_LEGACY=1`, the store starts over (the newest page owns it, old).
    @MainActor static func resetStore(url: URL, userAgent: String, policy: (@Sendable (URL) -> Bool)? = nil, document: HNode? = nil) {
        guard enabled else { return }
        if let document, !NestedBrowsingContextStore.perPageLegacy {
            NestedBrowsingContextStore.shared.registerPage(document: document, url: url, userAgent: userAgent, policy: policy)
            if debug { print("[HydraStreamFrames] page registered for \(url.absoluteString.prefix(90))\(policy == nil ? "" : " (network policy)")") }
            return
        }
        NestedBrowsingContextStore.shared.reset(url: url, baseURL: url, userAgent: userAgent)
        NestedBrowsingContextStore.shared.networkPolicy = policy
        if debug { print("[HydraStreamFrames] store reset for \(url.absoluteString.prefix(90))\(policy == nil ? "" : " (network policy)")") }
    }

    /// Main, the page closed: its frames go, other pages' stay (no-op for a page that did not register).
    @MainActor static func closePage(document: HNode) {
        NestedBrowsingContextStore.shared.unregisterPage(document: document)
    }

    /// Page thread, after the runtime exists: the frame host (HydraPage.runScripts' block, as is).
    static func install(page: JustPageHost, core: HydraScriptCore, userAgent: String) {
        guard enabled, !core.abort.isRetired else { return }
        let host = JustPageFrameHost(page: page, token: core.abort) { [weak page] child, frameURL in
            guard let page else { return }
            let loader = JustPageScriptLoader(page: page, fetcher: HTMLFetcher(), userAgent: userAgent, documentURL: frameURL)
            child.scriptLoader = loader.fetchClassic
            child.installModuleLoader(host: loader)
            HydraFrameRealmParity.configure(child, page: page, frameURL: frameURL)   // HydraFrameRealmParity.swift
        }
        page.installFrameHost(host)
        core.frames = host
        if debug { print("[HydraStreamFrames] frame host installed for \(page.config.url.absoluteString.prefix(90))") }
    }

    /// Page thread, after the embedder's DOMContentLoaded: frame scripts may run and container `load`s are delivered.
    static func parentParsed(_ core: HydraScriptCore) {
        guard let frames = core.frames, let page = core.page else { return }
        // The stream's tree builder inserts without mutation records, so the frame host's rescans never saw the
        // parser's `<iframe>`s (HydraPage starts them after its whole parse): start every frame of the parsed
        // document now (main: the store is main's), before load events are enabled.
        nonisolated(unsafe) let doc = page.config.document
        let token = core.abort
        HostHop.toMain {
            guard !token.isRetired else { return }
            let store = NestedBrowsingContextStore.shared
            store.startFrames(in: doc)
            store.fireInitialBlankLoads(in: doc)
            if debug { print("[HydraStreamFrames] parsed document: \(store.contextsInTreeOrder(from: doc).count) frame(s)") }
        }
        frames.finishParentParsing()
        if debug { print("[HydraStreamFrames] parent parsed: frame scripts + load events on") }
    }

    /// `HYDRADOM_STREAM_FRAME_LOAD_WAIT_LEGACY=1`: the window `load` does not wait for the page's frames (old).
    static let loadWaitLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_FRAME_LOAD_WAIT_LEGACY"] == "1"
        if on { print("[HydraStreamFrames] window load does not wait for frames (HYDRADOM_STREAM_FRAME_LOAD_WAIT_LEGACY=1)") }
        return on
    }()

    /// Page thread: HTML §4.8.5, the frames delay the embedder's `load` (HydraPage.runScripts' wait, 5 s cap). `done`
    /// runs on the page thread once every frame of `doc` (frames of frames too) completed, or at the cap. The store is
    /// main's: each check is a short `mainSync`, as on HydraPage.
    static func waitForFrames(_ core: HydraScriptCore, document: HNode, timeout: Double = 5, _ done: @escaping () -> Void) {
        guard enabled, !loadWaitLegacy, core.frames != nil else { done(); return }
        let token = core.abort
        let deadline = CACurrentMediaTime() + timeout
        let start = CACurrentMediaTime()
        let schedule = HydraScriptCore.schedule(token)
        nonisolated(unsafe) let doc = document
        nonisolated(unsafe) let finish = done
        func pending() -> Int {
            HostHop.mainSync(token, fallback: 0) {
                NestedBrowsingContextStore.shared.contextsInTreeOrder(from: doc).filter { !$0.isComplete && !$0.isOpenedByScript }.count
            }
        }
        func check() {
            guard !token.isRetired else { return }
            let n = pending()
            if n == 0 || CACurrentMediaTime() >= deadline {
                if debug { print(String(format: "[HydraStreamFrames] window load after %.0f ms of frame wait (%d frame(s) still loading)", (CACurrentMediaTime() - start) * 1000, n)) }
                if debug, n > 0 {
                    let urls = HostHop.mainSync(token, fallback: [String]()) {
                        NestedBrowsingContextStore.shared.contextsInTreeOrder(from: doc).filter { !$0.isComplete && !$0.isOpenedByScript }.map { $0.url.absoluteString }
                    }
                    print("[HydraStreamFrames] still loading: \(urls)")
                }
                // A frame that just completed has its container `load` queued to this thread from main (before the
                // mainSync above returned): run after it, so the iframe's `load` precedes the window's (as Safari).
                schedule(0) { finish() }
                return
            }
            schedule(20) { check() }
        }
        check()
    }
}
#endif
