#if canImport(UIKit) && !os(watchOS)
import Foundation
import UIKit

// MARK: - Same-document session history on stream pages
//
// The browser app's `BrowserNavigationSession` keeps a page's `history.pushState` / `replaceState` entries in the
// browser's own back / forward list (HTML §7.4.4: pushState always adds an entry, also for the URL already shown), so
// Back and the edge swipe on a social site's post / photo / reel screens and a social site's post / reel screens run
// the page's own traversal (`popstate`) instead of leaving the app. `HydraStreamBrowser` only knew document loads: Just
// applied pushState inside the page and told nobody, so Back reloaded the previous document (or was disabled), the
// address bar kept the first URL, a reload loaded that one, and `history.back()` past the document's first entry (a
// social site's back arrow on a post opened directly) did nothing.
//
// Here: Just's `JustNavigationHost.sessionHistoryChanged` / `traverseHistory` (JustPageHost.Hooks.sessionHistory /
// traverseHistory) reach the browser, which mirrors the document's entries (`HydraDocumentSession`). Back / Forward
// inside them evaluate `history.back()` / `history.forward()` in the page (Just traverses, fires popstate and
// reports the entry); past them the browser traverses documents. `HYDRADOM_SESSION_HISTORY_LEGACY=1` = old (the
// browser list holds documents only). Debug: `HYDRADOM_URL_DEBUG=1` prints `[HydraStreamURL] session …` lines.

/// One same-document history change a page reported (page thread → main, in order).
nonisolated enum HydraSessionHistoryEvent: Sendable {
    /// push / replaceState / traverse, with the entry's URL.
    case changed(url: String, kind: String)
    /// `history.go(delta)` left the document's entries.
    case leave(delta: Int)
}

/// The current document's session entries as the page's History has them (Just keeps the real list; this mirror
/// lets the browser know whether Back stays inside the document).
nonisolated struct HydraDocumentSession: Sendable {
    var entries: [String] = []
    var index = 0
    /// A traversal the browser asked the page for (+1 / -1), consumed by the next `traverse` report.
    var pendingDelta: Int?

    init(url: URL? = nil) {
        entries = url.map { [$0.absoluteString] } ?? []
    }

    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index + 1 < entries.count }

    mutating func apply(url: String, kind: String) {
        switch kind {
        case "push":
            if entries.isEmpty { entries = [url]; index = 0; return }
            entries.removeSubrange(min(entries.count, index + 1)...)
            entries.append(url)
            index = entries.count - 1
        case "replaceState":
            if entries.isEmpty { entries = [url]; index = 0 } else { entries[index] = url }
        case "traverse":
            if let d = pendingDelta, entries.indices.contains(index + d) {
                index += d
            } else if let i = nearest(url) {
                index = i
            }
            pendingDelta = nil
            if entries.indices.contains(index) { entries[index] = url }
        default:
            break
        }
    }

    /// The entry with `url` nearest the current one, the previous one first (a page's own `history.back()`).
    private func nearest(_ url: String) -> Int? {
        var d = 1
        while d < entries.count {
            if index - d >= 0, entries[index - d] == url { return index - d }
            if index + d < entries.count, entries[index + d] == url { return index + d }
            d += 1
        }
        return nil
    }
}

extension HydraStreamPage {
    nonisolated static let sessionHistoryLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SESSION_HISTORY_LEGACY"] == "1"
        if on { print("[HydraStreamURL] pushState entries stay inside the page (HYDRADOM_SESSION_HISTORY_LEGACY=1)") }
        return on
    }()

    /// Main, from `bootScripts` on a browser page: the hooks that route Just's session-history reports (page
    /// thread) to `onSessionHistory` (main, in order). nil under the legacy switch.
    func makeSessionHistoryHooks() -> ((String, String) -> Void, (Int) -> Void)? {
        guard !Self.sessionHistoryLegacy else { return nil }
        let events = MainBatch<HydraSessionHistoryEvent>(inlineWhenMain: false) { [weak self] items in
            guard let self else { return }
            for e in items { self.onSessionHistory?(e) }
        }
        return ({ url, kind in events.add(.changed(url: url, kind: kind)) }, { delta in events.add(.leave(delta: delta)) })
    }
}

extension HydraStreamBrowser {
    private func sessionLog(_ s: @autoclosure () -> String) {
        if Self.debug { print("[HydraStreamURL] session " + s()) }
    }

    /// Main: a new document's page (its first entry is the final URL).
    func attachSessionHistory(to page: HydraStreamPage, url: URL) {
        documentSession = HydraDocumentSession(url: url)
        guard !HydraStreamPage.sessionHistoryLegacy else { return }
        page.onSessionHistory = { [weak self, weak page] event in
            guard let self, let page, page === self.page else { return }
            self.sessionHistoryEvent(event)
        }
    }

    private func sessionHistoryEvent(_ event: HydraSessionHistoryEvent) {
        switch event {
        case .changed(let url, let kind):
            let before = documentSession.entries.count
            // The browser app: a route push captures the entry being left (still on screen), at most twice a second.
            if kind == "push", entrySnapshots.sinceLastCapture > 0.5 { captureCurrentEntry() }
            documentSession.apply(url: url, kind: kind)
            if kind == "push", !forwardDocumentsEmpty { dropForwardDocuments() }   // a new entry ends forward history
            if let u = URL(string: url), u != self.url { self.url = u }
            sessionLog("\(kind) \(url) entry \(documentSession.index + 1)/\(documentSession.entries.count) (was \(before))")
        case .leave(let delta):
            sessionLog("history.go(\(delta)) leaves the document")
            if delta < 0 { goBackDocument() } else if delta > 0 { goForwardDocument() }
        }
        refreshCanGo()
    }

    /// Back inside the document's entries: the page traverses (popstate). False = a document traversal.
    func sessionGoBack() -> Bool {
        guard !HydraStreamPage.sessionHistoryLegacy, documentSession.canGoBack, let page, page.scriptsRunning else { return false }
        documentSession.pendingDelta = -1
        sessionLog("back inside the document (entry \(documentSession.index + 1)/\(documentSession.entries.count))")
        page.evaluate("history.back()", echo: false)
        return true
    }

    func sessionGoForward() -> Bool {
        guard !HydraStreamPage.sessionHistoryLegacy, documentSession.canGoForward, let page, page.scriptsRunning else { return false }
        documentSession.pendingDelta = 1
        sessionLog("forward inside the document (entry \(documentSession.index + 1)/\(documentSession.entries.count))")
        page.evaluate("history.forward()", echo: false)
        return true
    }
}
// MARK: - Edge swipe wiring (the browser app `BrowserPageView.configureSwipe` / `captureEntry`, renderengine.swift)

/// What each history entry looked like when it was left (the browser app's `BackForwardSnapshots`: scale 1.5, at most
/// 12), keyed by the entry's URL (the browser keeps URL lists, not entry ids).
@MainActor
final class HydraEntrySnapshots {
    private var images: [String: (image: UIImage, stamp: UInt64)] = [:]
    private var clock: UInt64 = 0
    static let limit = 12
    private(set) var lastStore: CFTimeInterval = 0
    var sinceLastCapture: CFTimeInterval { CACurrentMediaTime() - lastStore }

    func image(_ url: URL?) -> UIImage? { url.flatMap { images[$0.absoluteString]?.image } }

    func store(_ image: UIImage, for url: URL) {
        lastStore = CACurrentMediaTime()
        clock &+= 1
        images[url.absoluteString] = (image, clock)
        while images.count > Self.limit, let oldest = images.min(by: { $0.value.stamp < $1.value.stamp })?.key {
            images.removeValue(forKey: oldest)
        }
    }
}

extension HydraStreamBrowser {
    /// The URL of the entry `delta` (-1 / +1) away: inside the document first, then the document lists.
    func entryURL(atOffset delta: Int) -> URL? {
        let i = documentSession.index + delta
        if documentSession.entries.indices.contains(i) { return URL(string: documentSession.entries[i]) }
        return delta < 0 ? backDocumentURL : forwardDocumentURL
    }

    /// The browser app `configureSwipe`: the controller's history questions and its commit.
    func configureEdgeSwipe() {
        let swipe = edgeSwipe
        swipe.canGo = { [weak self] d in
            guard let self else { return false }
            return d < 0 ? self.canGoBack : self.canGoForward
        }
        swipe.snapshot = { [weak self] d in
            guard let self else { return nil }
            return self.entrySnapshots.image(self.entryURL(atOffset: d))
        }
        swipe.onBegin = { [weak self] in self?.captureCurrentEntry() }
        swipe.onCommit = { [weak self] d in
            guard let self else { return }
            let i = self.documentSession.index + d
            let sameDocument = !HydraStreamPage.sessionHistoryLegacy && self.documentSession.entries.indices.contains(i)
            if d < 0 { self.goBack() } else { self.goForward() }
            // A traversal inside the document (pushState entries) repaints in place.
            if sameDocument { swipe.releaseHold(reason: "same document", after: 0.25) }
        }
    }

    /// The browser app `captureEntry`: what the current entry looks like now (before it is left).
    func captureCurrentEntry() {
        guard HydraEdgeSwipeController.enabled, let url, page != nil, !edgeSwipe.isHolding,
              let host = edgeSwipe.hostView, let image = HydraEdgeSwipeController.capture(host) else { return }
        entrySnapshots.store(image, for: url)
    }

    /// The host app: the page painted (contentful). Ends a held destination snapshot.
    public func notePagePainted() {
        edgeSwipe.releaseHold(reason: "painted", after: 0.05)
    }
}
#endif
