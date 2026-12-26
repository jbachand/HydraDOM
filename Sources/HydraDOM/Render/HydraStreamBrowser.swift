#if canImport(UIKit) && !os(watchOS)
import Combine
import Foundation
import SwiftUI
import UIKit

// MARK: - HydraStreamBrowser: a URL on a HydraStreamPage (2026-12-24, "a browser app")
//
// The package's browser loader on the streaming page: fetch the document (`HTMLFetcher.fetchWithFinalURL`, redirects
// followed, the renderer's HTTP cache, the preload scanner warming sheets and scripts while the body downloads), make
// a `HydraStreamPage` at the final URL with `network: .all` (a browser page: no policy reaches Just, the page's own
// navigations come back as `onNavigationRequest`), feed it the body, `finish()`. Navigation: link taps, `location`
// assign / replace / reload and form submissions (GET in the URL, POST through `FormPostNavigation`) load the next
// document in the same browser; a back / forward list of URLs (each traversal is a fresh load: no back/forward
// cache). The app shows `HydraStreamURLView` (or `HydraStreamView(page: browser.page)` in its own chrome).
// Switch: `HYDRADOM_URL_STREAM_LEGACY=1` (read by hosts, e.g. the demo app: `-url` loads on HydraPage as before).
// Debug: `HYDRADOM_URL_DEBUG=1` prints `[HydraStreamURL]` lines (fetch, final URL, bytes, navigations, load).

/// A navigation a page asked for, or one the host starts.
nonisolated public struct HydraNavigationRequest: Sendable {
    /// `popup`: a frame's `window.open` / `target=_blank` allowed after a tap (`HydraStreamBrowser.openWindow`).
    public enum Kind: String, Sendable { case link, assign, replace, reload, form, traverse, popup }
    public let url: URL
    public let kind: Kind
    /// A `method=post` form's body (the document request goes out as a POST).
    public let post: FormPostNavigation.Pending?

    public init(url: URL, kind: Kind = .link, post: FormPostNavigation.Pending? = nil) {
        self.url = url; self.kind = kind; self.post = post
    }

    /// From Just's navigation host (`JustPageHost.Hooks.navigate`: assign / replace / reload / link).
    init?(page url: String, kind: String, base: URL) {
        guard let u = URL(string: url, relativeTo: base)?.absoluteURL else { return nil }
        self.init(url: u, kind: Kind(rawValue: kind) ?? .assign)
    }

    /// HTML §4.10.21.3 (form submission, navigate step) from Just's entry list: GET mutates the action URL's query,
    /// POST carries the entries as the body (urlencoded, multipart text entries or text/plain). The submitter's
    /// `formmethod` / `formaction` / `formenctype` win. nil for a scheme the browser does not load (`javascript:`,
    /// `mailto:`). The browser's `PageEngine.formSubmissionURL` / `formPostSubmission` on HNode.
    static func formSubmission(form: HNode, submitter: HNode?, entries: [URLQueryItem], documentURL: URL) -> HydraNavigationRequest? {
        func attr(_ name: String, _ formName: String) -> String? {
            if let s = submitter, let v = s.attributeValue(formName) { return v }
            return form.attributeValue(name)
        }
        let base = DocumentBaseURL.of(form, fallback: documentURL)
        let method = (attr("method", "formmethod") ?? "get").trimmingCharacters(in: .whitespaces).lowercased()
        let action = (attr("action", "formaction") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let actionURL = action.isEmpty ? documentURL : (URL(string: action, relativeTo: base)?.absoluteURL ?? documentURL)
        let scheme = (actionURL.scheme ?? "").lowercased()
        func lines(_ s: String) -> String {
            s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\n", with: "\r\n")
        }
        let items = entries.map { (name: lines($0.name), value: lines($0.value ?? "")) }
        let urlencoded = items.map { formURLEncode($0.name) + "=" + formURLEncode($0.value) }.joined(separator: "&")
        if method == "post" {
            guard scheme == "http" || scheme == "https" else { return nil }
            let origin = documentURL.scheme.flatMap { s in documentURL.host.map { "\(s)://\($0)\(documentURL.port.map { ":\($0)" } ?? "")" } }
            let enctype = (attr("enctype", "formenctype") ?? "").lowercased()
            let body: Data, type: String
            if enctype == "text/plain" {
                body = Data(items.map { $0.name + "=" + $0.value + "\r\n" }.joined().utf8); type = "text/plain"
            } else if enctype == "multipart/form-data" {
                let boundary = "----WebKitFormBoundary" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))
                var text = ""
                for item in items {
                    let name = item.name.replacingOccurrences(of: "\r", with: "%0D").replacingOccurrences(of: "\n", with: "%0A")
                        .replacingOccurrences(of: "\"", with: "%22")
                    text += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(item.value)\r\n"
                }
                text += "--\(boundary)--\r\n"
                body = Data(text.utf8); type = "multipart/form-data; boundary=\(boundary)"
            } else {
                body = Data(urlencoded.utf8); type = "application/x-www-form-urlencoded"
            }
            return HydraNavigationRequest(url: actionURL, kind: .form,
                                          post: FormPostNavigation.Pending(url: actionURL, body: body, contentType: type, origin: origin))
        }
        guard scheme == "http" || scheme == "https" || scheme == "file" else { return nil }
        var components = URLComponents(url: actionURL, resolvingAgainstBaseURL: false)
        components?.percentEncodedQuery = items.isEmpty ? nil : urlencoded
        return components?.url.map { HydraNavigationRequest(url: $0, kind: .form) }
    }

    /// application/x-www-form-urlencoded (URL Standard §5.2: space = '+', only [A-Za-z0-9*-._] unescaped).
    static func formURLEncode(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            switch b {
            case 0x20: out += "+"
            case 0x2A, 0x2D, 0x2E, 0x5F, 0x30...0x39, 0x41...0x5A, 0x61...0x7A: out.unicodeScalars.append(UnicodeScalar(b))
            default: out += String(format: "%%%02X", b)
            }
        }
        return out
    }
}

/// Loads URLs onto stream pages, one document at a time, with a back / forward list.
@MainActor
public final class HydraStreamBrowser: ObservableObject {
    nonisolated static let httpErrorLegacy = ProcessInfo.processInfo.environment["HYDRADOM_URL_HTTP_ERROR_LEGACY"] == "1"
    nonisolated static let debug = ProcessInfo.processInfo.environment["HYDRADOM_URL_DEBUG"] == "1"
        || ProcessInfo.processInfo.environment["HYDRADOM_STREAM_DEBUG"] == "1"

    /// The page on screen (nil until the first document arrives).
    @Published public private(set) var page: HydraStreamPage?
    /// The current document's URL (after redirects).
    @Published public internal(set) var url: URL?
    @Published public private(set) var isLoading = false
    @Published public private(set) var failure: String?
    @Published public private(set) var canGoBack = false
    @Published public private(set) var canGoForward = false
    /// The page's `prefers-color-scheme` (the current page restyles when it changes).
    public var dark: Bool {
        didSet { if dark != oldValue { page?.setDark(dark) } }
    }
    /// UI tests: the page's top edge in window points (`testState` `top=`).
    var pageTop: CGFloat = 0
    private var back: [URL] = []
    private var forward: [URL] = []
    /// The page's scroll position when it was left, per entry of `back` / `forward` (HydraStreamScroll.swift).
    var backScroll: [CGFloat] = []
    var forwardScroll: [CGFloat] = []
    /// Where the next page goes once it paints: a traversal's saved position, or a URL's fragment.
    var pendingRestore: HydraScrollRestore?
    private var task: Task<Void, Never>?
    private var generation = 0
    /// The current document's pushState / replaceState entries (HydraStreamHistory.swift).
    var documentSession = HydraDocumentSession()
    /// Back / forward edge swipes (HydraEdgeSwipe.swift); the app puts `HydraEdgeSwipeHost(controller:)` behind the page.
    public let edgeSwipe = HydraEdgeSwipeController()
    /// Decides each navigation before it happens (HydraStreamBrowser+Policy.swift); call the handler once, on any thread.
    public var decidePolicy: ((HydraNavigationRequest, @escaping @Sendable (HydraNavigationPolicy) -> Void) -> Void)?
    /// Where `.openElsewhere` goes (nil = `UIApplication.shared.open`).
    public var onOpenElsewhere: ((HydraNavigationRequest) -> Void)?
    var policyGeneration = 0
    let entrySnapshots = HydraEntrySnapshots()
    var backDocumentURL: URL? { back.last }
    var forwardDocumentURL: URL? { forward.last }

    public init(dark: Bool = false) {
        self.dark = dark
        configureEdgeSwipe()   // HydraStreamHistory.swift
    }

    /// Opens `url` as a new history entry.
    public func load(_ url: URL) { navigate(HydraNavigationRequest(url: url)) }

    public func reload() {
        guard let url else { return }
        navigate(HydraNavigationRequest(url: url, kind: .reload))
    }

    public func goBack() {
        captureCurrentEntry()   // the entry being left, for the edge swipe (HydraStreamHistory.swift)
        if sessionGoBack() { return }   // inside the document's own entries (HydraStreamHistory.swift)
        goBackDocument()
    }

    public func goForward() {
        captureCurrentEntry()
        if sessionGoForward() { return }
        goForwardDocument()
    }

    func goBackDocument() {
        guard let previous = back.popLast() else { return }
        if let url { forward.append(url); noteLeaving(into: &forwardScroll) }
        prepareTraversal(from: &backScroll)
        start(HydraNavigationRequest(url: previous, kind: .traverse))
    }

    func goForwardDocument() {
        guard let next = forward.popLast() else { return }
        if let url { back.append(url); noteLeaving(into: &backScroll) }
        prepareTraversal(from: &forwardScroll)
        start(HydraNavigationRequest(url: next, kind: .traverse))
    }

    /// A navigation (a tapped link, the page's own request, the host's).
    /// A popup a page opened after a tap (`window.open`, `target=_blank` in a frame): a tabbed host opens `url` in a new
    /// tab (`opener` = this page's URL). Unset: this page follows the popup, as before.
    public var openWindow: ((_ url: URL, _ opener: URL?) -> Void)?

    public func navigate(_ request: HydraNavigationRequest) {
        // The host's decision first (`decidePolicy`, HydraStreamBrowser+Policy.swift), as WKNavigationDelegate's.
        if askPolicy(request) { return }
        navigateAllowed(request)
    }

    /// A navigation the host allowed (or no host decider).
    func navigateAllowed(_ request: HydraNavigationRequest) {
        if request.kind == .popup, let openWindow {
            log("popup \(request.url.absoluteString): handed to the host (openWindow)")
            openWindow(request.url, url)
            return
        }
        // mailto: / tel: to the system, x-safari-https: loads here, other non-web schemes do nothing (+Schemes.swift).
        guard let request = resolveScheme(request) else { return }
        // A fragment change on the same document scrolls in the browser; here it would reload the page.
        if let url, request.post == nil, request.kind != .reload, Self.sameDocument(url, request.url) {
            log("same-document navigation \(request.url.absoluteString): not reloaded")
            // Scroll to it, `:target`, `hashchange` (HydraStreamInteraction.swift; `HYDRADOM_FRAGMENT_NAV_LEGACY=1` =
            // the scroll only, HydraStreamScroll.swift's `scrollToFragment`).
            if !HydraStreamPage.fragmentNavigationLegacy, let page {
                self.url = request.url
                page.navigateToFragment(request.url)
            } else {
                scrollToFragment(request.url.fragment)
            }
            return
        }
        switch request.kind {
        case .replace, .traverse:
            break
        case .reload:
            prepareReload()
        case .link, .assign, .form, .popup:
            captureCurrentEntry()
            if let url { back.append(url); noteLeaving(into: &backScroll) }
            forward.removeAll()
            forwardScroll.removeAll()
            prepareFragment(request.url)
        }
        start(request)
    }

    /// Back / Forward: the document list plus the current document's own entries.
    func refreshCanGo() {
        let back = !self.back.isEmpty || documentSession.canGoBack
        let forward = !self.forward.isEmpty || documentSession.canGoForward
        if canGoBack != back { canGoBack = back }
        if canGoForward != forward { canGoForward = forward }
    }

    var forwardDocumentsEmpty: Bool { forward.isEmpty }

    /// A new same-document entry ends the forward history (the browser's own documents too).
    func dropForwardDocuments() {
        forward.removeAll()
        forwardScroll.removeAll()
    }

    nonisolated private static func sameDocument(_ a: URL, _ b: URL) -> Bool {
        guard b.fragment != nil else { return false }
        var ca = URLComponents(url: a, resolvingAgainstBaseURL: false), cb = URLComponents(url: b, resolvingAgainstBaseURL: false)
        ca?.fragment = nil; cb?.fragment = nil
        return ca?.url == cb?.url
    }

    private func log(_ s: @autoclosure () -> String) {
        if Self.debug { print("[HydraStreamURL] " + s()) }
    }

    private func start(_ request: HydraNavigationRequest) {
        task?.cancel()
        generation += 1
        let gen = generation
        isLoading = true
        failure = nil
        documentSession = HydraDocumentSession()
        refreshCanGo()
        if let post = request.post { FormPostNavigation.set(post) }
        let ua = DeviceProfile.active.userAgent
        let dark = self.dark
        log("fetch \(request.kind.rawValue) \(request.url.absoluteString)\(request.post.map { " POST \($0.body.count) bytes" } ?? "")")
        let t0 = CFAbsoluteTimeGetCurrent()
        task = Task { [weak self] in
            do {
                // An HTTP error status shows its body, as Safari does (a search site's 429 page, a site's 404);
                // `HYDRADOM_URL_HTTP_ERROR_LEGACY=1` = the error text instead.
                let (html, finalURL) = try await HTMLFetcher().fetchWithFinalURL(url: request.url, userAgent: ua, preload: true,
                                                                                 acceptHTTPErrorResponse: !Self.httpErrorLegacy)
                guard let self, !Task.isCancelled, gen == self.generation else { return }
                self.log(String(format: "document %@ %d bytes in %.0f ms", finalURL.absoluteString, html.utf8.count,
                                (CFAbsoluteTimeGetCurrent() - t0) * 1000))
                self.page?.close()
                let page = HydraStreamPage(baseURL: finalURL, dark: dark, network: .all)
                page.ownsScroll = true
                page.onPullToRefresh = { [weak self] in await self?.pullToRefresh() }
                if Self.debug { print("[HydraStreamURL] page owns the scroll: stationary Metal view") }
                self.attachRestore(to: page)
                self.attachSessionHistory(to: page, url: finalURL)   // pushState entries (HydraStreamHistory.swift)
                page.onNavigate = { [weak self] url in self?.navigate(HydraNavigationRequest(url: url)) }
                page.onNavigationRequest = { [weak self] r in self?.navigate(r) }
                page.onLoaded = { [weak self, weak page] in
                    guard let self, let page, page === self.page else { return }
                    self.isLoading = false
                    self.log(String(format: "load event %@ +%.0f ms, %d script errors", finalURL.absoluteString,
                                    (CFAbsoluteTimeGetCurrent() - t0) * 1000, page.scriptErrors.count))
                }
                self.url = finalURL
                self.page = page
                self.refreshCanGo()
                page.append(html)
                page.finish()
            } catch {
                guard let self, !Task.isCancelled, gen == self.generation else { return }
                self.isLoading = false
                self.failure = error.localizedDescription
                self.page?.close()
                self.page = nil   // the failed document replaces the old one (its text shows), as in Safari
                self.url = request.url
                self.log("failed \(request.url.absoluteString): \(error)")
            }
        }
    }

    /// For UI tests: the URL, whether `load` ran, and the page's `testState`.
    public var testState: String {
        guard let page else { return "url=\(url?.absoluteString ?? "none") no page \(failure ?? "")" }
        return "top=\(Int(pageTop)) url=\(url?.absoluteString ?? "") loaded=\(page.loaded) errors=\(page.scriptErrors.count) \(page.testState)"
    }
}

/// A web page at a URL on HydraDOM's streaming page (scripts on Just), with link / form / script navigation.
public struct HydraStreamURLView: View {
    let url: URL
    let showsTestState: Bool
    /// nil: the system's appearance (as Safari's `prefers-color-scheme`); `HYDRADOM_URL_DARK_LEGACY=1` = always light.
    let dark: Bool?
    @StateObject private var browser: HydraStreamBrowser
    @Environment(\.colorScheme) private var colorScheme
    nonisolated static let darkLegacy = ProcessInfo.processInfo.environment["HYDRADOM_URL_DARK_LEGACY"] == "1"

    public init(url: URL, dark: Bool? = nil, showsTestState: Bool = false) {
        self.url = url
        self.showsTestState = showsTestState
        self.dark = dark ?? (Self.darkLegacy ? false : nil)
        _browser = StateObject(wrappedValue: HydraStreamBrowser(dark: dark ?? false))
    }

    private var wantsDark: Bool { dark ?? (colorScheme == .dark) }

    public var body: some View {
        VStack(spacing: 0) {
            if let page = browser.page {
                HydraStreamView(page: page).id(ObjectIdentifier(page))
                    .background(GeometryReader { geo in
                        // The page view's top in window points, for
                        // UI tests that tap at page coordinates.
                        Color.clear.onAppear { browser.pageTop = geo.frame(in: .global).minY }
                    })
                    .accessibilityElement(children: .contain).accessibilityIdentifier("hydraPage")
            } else if let failure = browser.failure {
                Text(failure).padding()
                Spacer()
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if showsTestState {
                HydraStreamURLTestState(browser: browser)
            }
        }
        .onAppear {
            browser.dark = wantsDark
            if browser.url == nil { browser.load(url) }
        }
        .onChange(of: colorScheme) { _, _ in browser.dark = wantsDark }
        .onChange(of: url) { _, new in browser.load(new) }
    }
}

/// One line under the page for UI tests (`pageState`), refreshed twice a second (the page's tree is not observable).
private struct HydraStreamURLTestState: View {
    @ObservedObject var browser: HydraStreamBrowser
    @State private var text = ""
    var body: some View {
        Text(text).font(.caption2).lineLimit(3).accessibilityIdentifier("pageState")
            .task {
                while !Task.isCancelled {
                    text = browser.testState
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
    }
}
#endif
