import Foundation
import Just

nonisolated struct JustPageLifecycleFrame {
    let element: HNode
    let context: JustContext
    let showing: Bool
}

/// Connects the renderer's nested document lifecycle to realms in the page's Just runtime. A frame of another origin
/// (or a sandboxed one without allow-same-origin: an opaque origin) gets a realm too: its scripts run and messages are
/// exchanged, but the two sides see each other only through Just's cross-origin window views
/// (HydraDOM/HydraCrossOriginFrames.swift, the browser's 2026-12-23 port; `HYDRADOM_JB_XO_FRAMES_LEGACY=1` = such frames
/// are painted without scripts, as before).
nonisolated final class JustPageFrameHost: JustFrameHost, @unchecked Sendable {
    private struct Document: Sendable {
        let element: HNode
        let document: HNode
        let embedder: HNode
        let url: URL
        let base: URL
        let inheritsOrigin: Bool
        /// Another origin than its embedder's (or an opaque one).
        let crossOrigin: Bool
        /// Sandboxed without allow-same-origin: the document's origin is opaque ("null").
        let opaque: Bool
        /// The sandbox flags in force (nil: not sandboxed).
        let sandbox: Set<String>?
        let allowsScripts: Bool
        let complete: Bool
        let revision: Int
    }

    private struct ScriptWork: Sendable {
        let document: Document
        let hold: Int?
    }

    private struct Realm {
        let element: HNode
        let document: HNode
        let context: JustContext
        let animationOrigin: Double
        /// The frame document's layout, for its geometry reads (HydraFrameGeometry).
        let geometry = NestedFrameGeometry()
        /// The `<iframe>`'s host object, held while the realm lives: Just's `JustFrameEmbedding.element` (what
        /// `parent`, `top` and `frameElement` resolve through) is weak, and on Just's tree a node's host object
        /// (`JustLiveHostNode`) lives only while something holds it, so an unheld one is freed at once and the frame's
        /// `parent` answered its own window. nil with `HYDRADOM_JUST_FRAME_ELEMENT_HOLD_LEGACY=1`.
        let elementHost: (any JustHostNode)?
        let services: Services
    }

    /// What the realm's window holds weakly (navigation, media queries, interaction), and what ends with the realm.
    private final class Services: JustMediaQueryHost, JustNavigationHost, JustInteractionHost {
        weak var page: JustPageHost?
        weak var window: JustHostWindow?
        weak var context: JustContext?
        var workers: JustPageWorkerScriptHost?
        var navigate: ((String, JustNavigationKind) -> Void)?
        var activate: ((HNode, JustActivationKind) -> Bool)?
        var submit: ((HNode, HNode?, [JustFormSubmissionEntry]) -> Bool)?
        var open: ((String, String) -> Void)?

        func matches(media: String) -> Bool {
            guard let page, let window else { return false }
            return page.matches(media: media, in: window)
        }
        func navigate(to url: String, kind: JustNavigationKind) { navigate?(url, kind) }
        func openWindow(url: String, target: String, features: String) { open?(url, target) }
        func justComputedStyle(_ element: JustHostNode, _ property: String) -> String? {
            page?.justComputedStyle(element, property)
        }
        func justActivate(_ element: JustHostNode, _ kind: JustActivationKind) -> Bool {
            guard let node = hnode(host: element) else { return false }
            return activate?(node, kind) ?? false
        }
        func justSubmitForm(_ form: JustHostNode, submitter: JustHostNode?, entries: [JustFormSubmissionEntry]) -> Bool {
            guard let node = hnode(host: form) else { return false }
            return submit?(node, submitter.flatMap { hnode(host: $0) }, entries) ?? false
        }
    }

    /// `HYDRADOM_JUST_FRAME_ELEMENT_HOLD_LEGACY=1`: the realm does not hold its `<iframe>`'s host object (old; on Just's tree
    /// `parent` / `top` / `frameElement` of a frame then answer as if it were top-level).
    static let elementHoldLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUST_FRAME_ELEMENT_HOLD_LEGACY"] == "1"
        if on { print("[JustFrames] frame realms do not hold their iframe's host object (HYDRADOM_JUST_FRAME_ELEMENT_HOLD_LEGACY=1)") }
        return on
    }()

    private final class DocumentStream {
        let frame: Document
        let context: JustContext
        let parser: JustDocumentWriteParser
        var parsingBlocked = false
        var closing = false
        var scriptDepth = 0

        init(frame: Document, context: JustContext) {
            self.frame = frame
            self.context = context
            parser = JustDocumentWriteParser(document: frame.document, scriptingEnabled: frame.allowsScripts)
        }
    }

    private weak var page: JustPageHost?
    private let token: AbortToken
    private let topDocument: HNode
    private let topURL: URL
    private let prepareLoader: (JustContext, URL) -> Void
    private var realms: [UUID: Realm] = [:]
    private var realmByDocument: [UUID: JustContext] = [:]
    private var boundDocuments: [HNode] = []
    private var scriptsStarted = Set<UUID>()
    private var streams: [UUID: DocumentStream] = [:]
    private var deliveredWindowLoad: [UUID: Int] = [:]
    private var displayedDocuments: Set<UUID> = []
    private var pending: [ScriptWork] = []
    private var mayRunScripts = false
    private var running = false
    private var frameRescans = JustFrameRescanQueue()
    /// The content box each frame was last laid out for (`viewportChanged`), for a realm made after it.
    private var viewports: [UUID: CGSize] = [:]

    /// `HYDRADOM_JUST_FRAMES_DEBUG=1`: `[JustFrames]` lines (frames installed, realms made, scripts prepared / run).
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_FRAMES_DEBUG"] == "1"
    @inline(__always) static func log(_ s: @autoclosure () -> String) { if debug { print("[JustFrames] " + s()) } }

    init(page: JustPageHost, token: AbortToken, prepareLoader: @escaping (JustContext, URL) -> Void) {
        self.page = page
        self.token = token
        topDocument = page.config.document
        topURL = page.config.url
        self.prepareLoader = prepareLoader
    }

    func start() {
        HostHop.mainSync(token, fallback: ()) {
            guard !self.token.isRetired else { return }
            let store = NestedBrowsingContextStore.shared
            // The page's own hooks when it is a registered stream page (several pages at once), else the store's.
            var hooks = NestedBrowsingContextStore.Hooks()
            hooks.documentInstalled = { [weak self] nested in self?.didInstall(nested) }
            hooks.documentCompleted = { [weak self] nested in
                guard let self, let snapshot = self.snapshot(nested) else { return }
                HostHop.toHost { [weak self] in self?.didComplete(snapshot) }
            }
            hooks.fireLoadEvent = { [weak self] node in
                HostHop.toHost { [weak self] in
                    self?.deliverContainerLoad(node)
                }
            }
            hooks.containerLoadDelivered = { [weak self] nested in
                guard let self, let element = nested.container,
                      NestedBrowsingContextStore.documentRoot(of: element) != self.topDocument else { return }
                HostHop.toHost { [weak self] in
                    self?.deliverContainerLoad(element)
                }
            }
            if !HydraFrameGeometry.legacy {
                hooks.viewportChanged = { [weak self] nested, size in
                    guard let self, nested.container != nil else { return }
                    let id = nested.containerID, document = nested.document
                    HostHop.toHost { [weak self] in self?.viewportChanged(id, document: document, size: size) }
                }
            }
            store.installHooks(document: self.topDocument, hooks)
            store.startFrames(in: self.topDocument)
            // A renderer may already have installed the document for first paint.
            for nested in store.contextsInTreeOrder(from: self.topDocument) { self.didInstall(nested) }
            store.fireInitialBlankLoads(in: self.topDocument)
        }
    }

    func finishParentParsing() {
        mayRunScripts = true
        scheduleScriptWork()
        nonisolated(unsafe) let top = topDocument
        HostHop.toMain { [token] in
            if !token.isRetired { NestedBrowsingContextStore.shared.enableLoadEvents(document: top) }
        }
    }

    func sameOriginContext(for element: any JustHostNode) -> JustContext? {
        guard let element = hnode(host: element), !token.isRetired else { return nil }
        let active = HostHop.mainSync(token, fallback: Optional<Document>.none) {
            guard let root = NestedBrowsingContextStore.documentRoot(of: element),
                  self.accessibleEmbedder(root),
                  let nested = NestedBrowsingContextStore.shared.context(for: element) else { return nil }
            return self.snapshot(nested)
        }
        if active?.crossOrigin == true { return nil }
        guard let active else {
            let navigating = NestedBrowsingContextStore.documentRoot(of: element) != nil
            retire(element.id, navigating: navigating)
            return nil
        }
        return context(for: active)
    }

    // MARK: Frames of another origin (HydraCrossOriginFrames.swift)

    func isCrossOriginFrame(_ element: any JustHostNode) -> Bool {
        guard !HydraCrossOriginFrames.legacy, let element = hnode(host: element), !token.isRetired else { return false }
        return HostHop.mainSync(token, fallback: false) {
            guard let nested = NestedBrowsingContextStore.shared.context(for: element) else { return false }
            // No snapshot: an error page or a sandboxed document that runs no script, which has an opaque origin.
            return self.snapshot(nested)?.crossOrigin ?? true
        }
    }

    func crossOriginContext(for element: any JustHostNode) -> JustContext? {
        guard !HydraCrossOriginFrames.legacy, let element = hnode(host: element), !token.isRetired else { return nil }
        let active = HostHop.mainSync(token, fallback: Optional<Document>.none) {
            NestedBrowsingContextStore.shared.context(for: element).flatMap { self.snapshot($0) }
        }
        guard let active, active.crossOrigin else { return nil }
        return context(for: active)
    }

    func navigateCrossOriginWindow(_ element: (any JustHostNode)?, to url: String, kind: JustNavigationKind,
                                   from context: JustContext?) {
        guard let target = URL(string: url) else { return }
        if let element = hnode(host: element) {
            HydraCrossOriginFrames.log("frame navigated by another origin -> \(url.prefix(100))")
            navigateFrame(element, to: target)
            return
        }
        navigateTop(target, kind: kind, from: context)
    }

    /// A frame's script or link navigates the top page: HTML "allowed by sandboxing to navigate" (allow-top-navigation,
    /// or allow-top-navigation-by-user-activation with a recent tap) and, for a frame of another origin, the user
    /// activation WebKit asks of a frame that moves its top page.
    private func navigateTop(_ url: URL, kind: JustNavigationKind, from context: JustContext?) {
        guard let page else { return }
        let source = realms.values.first { $0.context === context }
        let activated = page.userActivationIsRecent()
        if let source {
            let flags = HostHop.mainSync(token, fallback: Optional<Set<String>>.none) {
                HydraCrossOriginFrames.effectiveSandbox(of: source.element, top: self.topDocument)
            }
            if let flags, !flags.contains("allow-top-navigation"),
               !(activated && flags.contains("allow-top-navigation-by-user-activation")) {
                HydraCrossOriginFrames.log("top navigation refused by the frame's sandbox -> \(url.absoluteString.prefix(90))")
                return
            }
            if flags == nil, !activated {
                HydraCrossOriginFrames.log("top navigation without user activation refused -> \(url.absoluteString.prefix(90))")
                return
            }
        } else if !activated {
            HydraCrossOriginFrames.log("top navigation without user activation refused -> \(url.absoluteString.prefix(90))")
            return
        }
        HydraCrossOriginFrames.log("frame navigates the top page -> \(url.absoluteString.prefix(90))")
        page.navigateTop(url.absoluteString, kind: kind.rawValue)
    }

    /// `HYDRADOM_JB_TOP_NAV_SANDBOX_LEGACY=1`: a same-origin frame's script navigates the top window with no sandbox check (old).
    static let topNavigationSandboxLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JB_TOP_NAV_SANDBOX_LEGACY"] == "1"

    /// A frame realm's script set the top window's location through a same-origin `top` / `parent` (the top window's
    /// navigation host was called with this realm as the incumbent): HTML "allowed by sandboxing to navigate". A frame
    /// whose sandbox lacks allow-top-navigation (or -by-user-activation after a tap) may not; unsandboxed frames may.
    func allowsTopNavigation(from caller: JustContext, to url: String) -> Bool {
        guard !Self.topNavigationSandboxLegacy, let source = realms.values.first(where: { $0.context === caller }) else { return true }
        let flags = HostHop.mainSync(token, fallback: Optional<Set<String>>.none) {
            HydraCrossOriginFrames.effectiveSandbox(of: source.element, top: self.topDocument)
        }
        guard let flags else { return true }
        let activated = page?.userActivationIsRecent() ?? false
        if flags.contains("allow-top-navigation") || (activated && flags.contains("allow-top-navigation-by-user-activation")) {
            return true
        }
        HydraCrossOriginFrames.log("same-origin frame's top navigation refused by its sandbox -> \(url.prefix(90))")
        return false
    }

    private func navigateFrame(_ element: HNode, to url: URL) {
        HostHop.toMain { [token] in
            let store = NestedBrowsingContextStore.shared
            guard !token.isRetired, let nested = store.existingContext(forContainer: element.id) else { return }
            store.navigate(nested, to: url)
        }
    }

    /// A link activated in a frame's document (the frame realm's interaction host): `_self` navigates the frame,
    /// `_top` / `_parent` the top page (sandbox rules), `_blank` a popup (allow-popups). javascript: runs in the frame.
    private func activateLink(_ link: HNode, in frame: Document, context: JustContext) -> Bool {
        guard let href = link.attributes["href"] else { return false }
        let base = DocumentBaseURL.of(link, fallback: frame.base)
        guard let url = URL(string: href, relativeTo: base)?.absoluteURL else { return false }
        if url.scheme?.lowercased() == "javascript" {
            let raw = String(href.dropFirst("javascript:".count))
            let v = context.eval(source: raw.removingPercentEncoding ?? raw, filename: frame.url.absoluteString)
            if v.isException || context.hasException { context.release(context.takeException()) } else { context.release(v) }
            page?.finishHostTask()
            return true
        }
        let target = (link.attributes["target"] ?? Self.baseTarget(frame.document) ?? "").lowercased()
        switch target {
        case "", "_self":
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
            HydraCrossOriginFrames.log("link in frame -> \(url.absoluteString.prefix(90))")
            navigateFrame(frame.element, to: url)
        case "_top", "_parent":
            if target == "_parent", frame.embedder != topDocument {
                if let parent = HostHop.mainSync(token, fallback: Optional<HNode>.none, {
                    NestedBrowsingContextStore.shared.context(owningDocument: frame.embedder)?.container
                }) { navigateFrame(parent, to: url) }
            } else {
                navigateTop(url, kind: .assign, from: context)
            }
        default:
            openPopup(url.absoluteString, target: target, from: frame)
        }
        return true
    }

    /// `window.open` / a `target=_blank` link in a frame: refused without allow-popups in a sandbox, else what the page
    /// itself does with a popup (a browser app has no second window: the top page follows it after a tap).
    private func openPopup(_ url: String, target: String, from frame: Document) {
        if let flags = frame.sandbox, !flags.contains("allow-popups") {
            HydraCrossOriginFrames.log("popup refused by the frame's sandbox -> \(url.prefix(90))")
            return
        }
        guard let page, page.userActivationIsRecent(), let target = URL(string: url),
              ["http", "https"].contains(target.scheme?.lowercased() ?? "") else {
            HydraCrossOriginFrames.log("popup without user activation dropped -> \(url.prefix(90))")
            return
        }
        // A host with tabs takes it (`HydraStreamBrowser.openWindow`); else the page follows it.
        // `HYDRADOM_JB_POPUP_HOOK_LEGACY=1`: always the page (a plain link navigation).
        let legacy = ProcessInfo.processInfo.environment["HYDRADOM_JB_POPUP_HOOK_LEGACY"] == "1"
        HydraCrossOriginFrames.log("popup from frame -> \(url.prefix(90)) (\(legacy ? "page follows" : "host openWindow, else page"))")
        page.navigateTop(target.absoluteString, kind: legacy ? "link" : "popup")
    }

    /// A form submitted in a frame's document: allow-forms in a sandbox; GET or POST navigates the frame.
    /// `HYDRADOM_JB_FRAME_FORM_POST_LEGACY=1`: only GET submissions navigate a frame (old; POST did nothing).
    static let formPostLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JB_FRAME_FORM_POST_LEGACY"] == "1"

    private func submitForm(_ form: HNode, submitter: HNode?, entries: [JustFormSubmissionEntry], in frame: Document) -> Bool {
        if let flags = frame.sandbox, !flags.contains("allow-forms") {
            HydraCrossOriginFrames.log("form submission refused by the frame's sandbox")
            return true
        }
        #if canImport(UIKit) && !os(watchOS)
        if !Self.formPostLegacy {
            // HTML §4.10.21.3 as the page's own forms (`HydraNavigationRequest.formSubmission`): GET in the query,
            // POST with its body (urlencoded / multipart / text/plain) as the frame's document request.
            let items = entries.map { URLQueryItem(name: $0.name, value: $0.value) }
            guard let request = HydraNavigationRequest.formSubmission(form: form, submitter: submitter, entries: items,
                                                                      documentURL: frame.url) else {
                HydraCrossOriginFrames.log("frame form: no navigation for its action")
                return false
            }
            let target = ((submitter?.attributes["formtarget"] ?? form.attributes["target"]) ?? Self.baseTarget(frame.document) ?? "").lowercased()
            if var post = request.post {
                if frame.opaque {
                    post = FormPostNavigation.Pending(url: post.url, body: post.body, contentType: post.contentType, origin: "null")
                }
                if !target.isEmpty, target != "_self" {
                    HydraCrossOriginFrames.log("frame form POST to target \(target): not supported, submitted into the frame")
                }
                HydraCrossOriginFrames.log("frame form POST -> \(request.url.absoluteString.prefix(90)) \(post.body.count) bytes")
                FormPostNavigation.set(post)
                navigateFrame(frame.element, to: request.url)
                return true
            }
            switch target {
            case "", "_self":
                HydraCrossOriginFrames.log("frame form GET -> \(request.url.absoluteString.prefix(90))")
                navigateFrame(frame.element, to: request.url)
            case "_top", "_parent":
                navigateTop(request.url, kind: .assign, from: realmByDocument[frame.document.id])
            default:
                openPopup(request.url.absoluteString, target: target, from: frame)
            }
            return true
        }
        #endif
        let method = (form.attributes["method"] ?? "get").lowercased()
        let base = DocumentBaseURL.of(form, fallback: frame.base)
        let action = form.attributes["action"].flatMap { $0.isEmpty ? nil : $0 }
        guard method == "get", let url = action.flatMap({ URL(string: $0, relativeTo: base)?.absoluteURL }) ?? URL(string: frame.url.absoluteString),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            HydraCrossOriginFrames.log("frame form \(method) not submitted (only GET is navigated)")
            return false
        }
        parts.queryItems = entries.map { URLQueryItem(name: $0.name, value: $0.value) }
        parts.fragment = nil
        guard let next = parts.url else { return false }
        HydraCrossOriginFrames.log("frame form GET -> \(next.absoluteString.prefix(90))")
        navigateFrame(frame.element, to: next)
        return true
    }

    private static func baseTarget(_ document: HNode) -> String? {
        let html = document.children.first { $0.tagName == "html" }
        let head = html?.children.first { $0.tagName == "head" }
        return head?.children.first { $0.tagName == "base" && $0.attributes["target"] != nil }?.attributes["target"]
    }

    // MARK: Frame geometry (the browser's 76226cb, HydraFrameGeometry)

    var abortToken: AbortToken { token }

    /// The layout of the frame `node` is in, as its document is now; nil for the page's own nodes.
    /// The frame realm whose document owns `node` (nil: the top document's, or no frames). Page thread.
    func context(owning node: HNode) -> JustContext? {
        guard !realms.isEmpty else { return nil }
        let document = node.nodeType == .document ? node : hnode(host: node.host.justOwnerDocument)
        guard let document, document != topDocument else { return nil }
        return realmByDocument[document.id]
    }

    func geometry(for node: HNode) -> NestedFrameGeometry? {
        guard !realms.isEmpty, !HydraFrameGeometry.legacy else { return nil }
        let document = node.nodeType == .document ? node : hnode(host: node.host.justOwnerDocument)
        guard let document, document != topDocument,
              let frame = realms.values.first(where: { $0.document == document }) else { return nil }
        frame.geometry.refresh(document, token: token)
        return frame.geometry
    }

    /// The frame's window follows the box the painter laid its document out in: `innerWidth` / `innerHeight`,
    /// media queries, `resize` (the browser's `viewportChanged`).
    private func viewportChanged(_ id: UUID, document: HNode, size: CGSize) {
        guard !token.isRetired else { return }
        viewports[id] = size
        guard let frame = realms[id], frame.document == document, page?.isOpen == true else { return }
        let window = frame.context.window
        let width = Int(size.width), height = Int(size.height)
        guard window.viewport.innerWidth != width || window.viewport.innerHeight != height else { return }
        HydraFrameGeometry.log("realm viewport \(window.viewport.innerWidth)x\(window.viewport.innerHeight) -> \(width)x\(height) \(window.url.prefix(80))")
        window.viewport.innerWidth = width
        window.viewport.outerWidth = width
        window.viewport.innerHeight = height
        window.viewport.outerHeight = height
        frame.context.reportMediaQueryChanges()
        _ = frame.context.dispatchHostEvent(JustHostEvent(.event, "resize"))
        if !Self.observersLegacy, frame.context.hasLayoutObservers { page?.scheduleAnimationFrame() }
        page?.finishHostTask()
    }

    func contextOwning(_ node: HNode) -> JustContext? {
        let document = node.nodeType == .document ? node : hnode(host: node.host.justOwnerDocument)
        guard let document else { return nil }
        return document == topDocument ? page?.context : realmByDocument[document.id]
    }

    /// The user touched `node`: a frame without scripts gets its realm now, for its inline handlers, links and forms.
    func prepareInput(at node: HNode) {
        guard !token.isRetired, contextOwning(node) == nil, let document = hnode(host: node.host.justOwnerDocument) else { return }
        _ = context(forEmbedder: document)
    }

    /// Only realms that belong to the page's current tree. A frame without a realm
    /// has no script listeners, so enumerating visibility does not instantiate one.
    func lifecycleFrames() -> [JustPageLifecycleFrame] {
        var ordered: [JustPageLifecycleFrame] = []
        var visited = Set<UUID>()
        var stack = Array(NestedBrowsingContextStore.iframes(in: topDocument).reversed())
        while let element = stack.popLast() {
            guard let frame = realms[element.id], visited.insert(element.id).inserted else { continue }
            ordered.append(JustPageLifecycleFrame(element: element, context: frame.context,
                                                   showing: displayedDocuments.contains(frame.document.id)))
            stack.append(contentsOf: NestedBrowsingContextStore.iframes(in: frame.document).reversed())
        }
        return ordered
    }

    func isLifecycleFrameActive(_ target: JustPageLifecycleFrame) -> Bool {
        guard !token.isAborted, realms[target.element.id]?.context === target.context else { return false }
        var element = target.element
        var visited = Set<UUID>()
        while let root = NestedBrowsingContextStore.documentRoot(of: element) {
            if root == topDocument { return true }
            guard visited.insert(root.id).inserted,
                  let frame = realms.values.first(where: { $0.document == root }) else { return false }
            element = frame.element
        }
        return false
    }

    func beginDocumentStream(_ document: any JustHostNode, in context: JustContext, entryURL: String) -> Bool {
        guard let document = hnode(host: document), !token.isRetired else { return false }
        let entry = URL(string: entryURL)
        let preservedURL: URL?
        if entryURL == document.host.justURL { preservedURL = entry }
        else {
            var parts = entry.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            parts?.fragment = nil
            preservedURL = parts?.url
        }
        let frame = HostHop.mainSync(token, fallback: Optional<Document>.none) {
            let store = NestedBrowsingContextStore.shared
            guard let nested = store.context(owningDocument: document), nested.document == document,
                  self.snapshot(nested)?.allowsScripts == true else { return nil }
            _ = store.beginJustDocumentStream(nested, entryURL: preservedURL)
            return self.snapshot(nested)
        }
        guard let frame else { return false }
        context.onParsingBlockingScriptReady = nil
        justSetDocumentURL(frame.url, for: document, baseURL: frame.base)
        if context.window.url != frame.url.absoluteString { context.window.url = frame.url.absoluteString }
        context.baseURL = frame.base.absoluteString
        streams[document.id] = DocumentStream(frame: frame, context: context)
        return true
    }

    func writeDocumentStream(_ text: String, document: any JustHostNode, in context: JustContext,
                             atInsertionPoint: Bool) -> Bool {
        guard let document = hnode(host: document), let stream = streams[document.id],
              stream.context === context, isCurrent(stream.frame) else { return false }
        stream.parser.write(text, atInsertionPoint: atInsertionPoint)
        pumpDocumentStream(stream)
        return true
    }

    func endDocumentStream(_ document: any JustHostNode, in context: JustContext) -> Bool {
        guard let document = hnode(host: document) else { return false }
        if let stream = streams[document.id] {
            guard stream.context === context, isCurrent(stream.frame) else { return false }
            stream.closing = true
            if stream.scriptDepth == 0 { pumpDocumentStream(stream) }
            return true
        }
        return HostHop.mainSync(token, fallback: false) {
            guard let frame = NestedBrowsingContextStore.shared.context(owningDocument: document),
                  frame.document == document else { return false }
            return self.snapshot(frame) != nil
        }
    }

    private func pumpDocumentStream(_ stream: DocumentStream) {
        let frame = stream.frame
        let context = stream.context
        guard streams[frame.document.id] === stream, isCurrent(frame) else { return }
        if stream.closing, stream.scriptDepth == 0 { stream.parser.closeInput() }
        if stream.parsingBlocked {
            stream.parsingBlocked = false
            if !withDocumentInsertionPoint(stream, { context.executePendingParsingBlockingScript(in: frame.document.host) }) {
                stream.parsingBlocked = true
                return
            }
        }
        while streams[frame.document.id] === stream, isCurrent(frame) {
            let result = stream.parser.advance()
            context.domTreeDidChange()
            publishDocumentStream(frame)
            switch result {
            case .inputNeeded: return
            case .script(let script):
                context.scriptCreatedByParser(script.host)
                context.onParsingBlockingScriptReady = { [weak self, weak stream] _ in
                    guard let stream else { return }
                    self?.pumpDocumentStream(stream)
                }
                if withDocumentInsertionPoint(stream, { context.parserPrepareScript(script.host) }) {
                    stream.parsingBlocked = true
                    return
                }
            case .finished:
                streams.removeValue(forKey: frame.document.id)
                context.onParsingBlockingScriptReady = nil
                Task { @JeffJSHostActor [weak self] in self?.finishDocumentStream(frame) }
                return
            }
        }
    }

    private func withDocumentInsertionPoint<T>(_ stream: DocumentStream, _ work: () -> T) -> T {
        stream.scriptDepth += 1
        defer { stream.scriptDepth -= 1 }
        return stream.parser.duringScript(work)
    }

    private func publishDocumentStream(_ frame: Document) {
        HostHop.toMain { [token] in
            let store = NestedBrowsingContextStore.shared
            guard !token.isRetired, let nested = store.existingContext(forContainer: frame.element.id),
                  nested.document == frame.document, nested.navigationRevision == frame.revision else { return }
            store.noteFrameMutations(container: frame.element.id, [frame.document.id])
        }
    }

    private func finishDocumentStream(_ frame: Document) {
        guard isCurrent(frame), let context = realmByDocument[frame.document.id] else { return }
        context.setDocumentReadyState(.interactive)
        context.finishParsing(frame.document.host) { [weak self] in
            guard let self, self.isCurrent(frame), let context = self.realmByDocument[frame.document.id] else { return }
            _ = context.dispatchHostEvent(JustHostEvent(.event, "DOMContentLoaded", bubbles: true), target: frame.document.host)
            self.page?.finishHostTask()
            Task { @JeffJSHostActor [weak self] in
                guard let self else { return }
                while self.isCurrent(frame), context.pendingScriptCount(in: frame.document.host) > 0 {
                    try? await Task.sleep(for: .milliseconds(5))
                    self.page?.pump()
                }
                HostHop.toMain { [token = self.token] in
                    let store = NestedBrowsingContextStore.shared
                    guard !token.isRetired, let nested = store.existingContext(forContainer: frame.element.id),
                          nested.document == frame.document else { return }
                    store.finishJustDocumentStream(nested, at: frame.revision)
                }
            }
        }
    }

    func mutated(_ mutation: JustDOMMutation, node: HNode) {
        guard let document = node.nodeType == .document ? node : hnode(host: node.host.justOwnerDocument) else { return }
        let frameAttribute = mutation.kind == .attributes && node.tagName == "iframe" &&
            ["src", "srcdoc", "sandbox"].contains(mutation.attributeName ?? "")
        guard !token.isRetired, frameAttribute || mutation.kind == .childList else { return }
        if let changes = frameRescans.enqueue(document: document.id, target: node.id) {
            rescan(document, changes: changes)
        }
    }

    /// `HYDRADOM_JUST_FRAME_RESCAN_MAIN_LEGACY=1`: the rescan's `<iframe>` query runs on main (it waited for Just's tree lock
    /// while the page thread held it). Now the query runs here, on the page thread, and main only starts the frames
    /// it found. `HYDRADOM_JUST_FRAME_RESCAN_DEBUG=1` prints `[JustFrameRescan]` with the query time.
    nonisolated static let rescanMainLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_FRAME_RESCAN_MAIN_LEGACY"] == "1"
    nonisolated static let rescanDebug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_FRAME_RESCAN_DEBUG"] == "1"

    private func rescan(_ document: HNode, changes: Set<UUID>) {
        var found: [HNode]?
        if !Self.rescanMainLegacy {
            let t0 = CFAbsoluteTimeGetCurrent()
            found = NestedBrowsingContextStore.iframes(in: document)
            if Self.rescanDebug {
                print(String(format: "[JustFrameRescan] %d iframes, %d changes, query %.2f ms on the page thread", found?.count ?? 0,
                             changes.count, (CFAbsoluteTimeGetCurrent() - t0) * 1000))
            }
        }
        nonisolated(unsafe) let frames = found
        HostHop.toMain { [weak self] in
            guard let self else { return }
            if !self.token.isRetired && self.accessibleEmbedder(document) {
                let store = NestedBrowsingContextStore.shared
                _ = store.noteMutations(changes)
                if let frames { store.startFrames(frames) } else { store.startFrames(in: document) }
            }
            HostHop.toHost { [weak self] in
                guard let self, !self.token.isRetired else { return }
                self.prune()
                if let changes = self.frameRescans.complete(document: document.id) {
                    self.rescan(document, changes: changes)
                }
            }
        }
    }

    func close() {
        for document in boundDocuments { justSetDocumentURL(nil, for: document) }
        for frame in realms.values { frame.services.workers?.close() }
        realms.removeAll()
        realmByDocument.removeAll()
        boundDocuments.removeAll()
        pending.removeAll()
        streams.removeAll()
        deliveredWindowLoad.removeAll()
        displayedDocuments.removeAll()
        viewports.removeAll()
        frameRescans = JustFrameRescanQueue()
    }

    func runAnimationFrames() {
        let active = realms.values.filter { $0.context.hasPendingAnimationFrame }
        for frame in active {
            guard page?.isOpen == true, realmByDocument[frame.document.id] === frame.context else { continue }
            frame.context.runAnimationFrame(timestamp: (frame.context.owner.clock.now - frame.animationOrigin).rounded(.down))
            page?.finishHostTask()
        }
        guard !Self.observersLegacy else { return }
        // "Update the rendering" for each frame document: its ResizeObserver / IntersectionObserver steps, over the
        // frame's own layout (HydraFrameGeometry). Before, only the page's realm ever observed.
        for frame in realms.values where frame.context.hasLayoutObservers {
            guard page?.isOpen == true, realmByDocument[frame.document.id] === frame.context else { continue }
            let result = frame.context.runLayoutObservations()
            if result.resizeCallbacks > 0 || result.intersectionEntries > 0 {
                HydraFrameGeometry.log("observers in \(frame.context.window.url.prefix(70)): \(result.resizeCallbacks) resize, \(result.intersectionEntries) intersection")
                page?.finishHostTask()
            }
        }
    }

    /// `HYDRADOM_JB_FRAME_OBSERVERS_LEGACY=1`: frame realms' Resize / Intersection observers never run (old).
    static let observersLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JB_FRAME_OBSERVERS_LEGACY"] == "1"

    /// Some frame realm observes layout: the page runs a frame when the page or a frame lays out again.
    var hasLayoutObservers: Bool {
        !Self.observersLegacy && realms.values.contains { $0.context.hasLayoutObservers }
    }

    @MainActor private func accessibleEmbedder(_ document: HNode) -> Bool {
        var ancestor = document
        var visited = Set<UUID>()
        while ancestor != topDocument {
            guard visited.insert(ancestor.id).inserted,
                  let nested = NestedBrowsingContextStore.shared.context(owningDocument: ancestor),
                  nested.document == ancestor, let element = nested.container, mayExpose(nested, element),
                  let parent = NestedBrowsingContextStore.documentRoot(of: element) else { return false }
            ancestor = parent
        }
        return true
    }

    @MainActor private func mayExpose(_ nested: NestedBrowsingContext, _ element: HNode) -> Bool {
        if HydraCrossOriginFrames.legacy {
            guard nested.isSameOrigin, Self.allows(element, token: "allow-same-origin") else { return false }
        } else {
            // An error page has no realm; a sandbox without allow-same-origin gives an opaque origin, whose scripts
            // still run with allow-scripts (`HYDRADOM_JB_FRAME_SANDBOX_LEGACY=1`: no realm, as before).
            guard !nested.loadFailed else { return false }
            if !Self.allows(element, token: "allow-same-origin") {
                return !HydraCrossOriginFrames.sandboxLegacy && Self.allows(element, token: "allow-scripts")
            }
        }
        if Self.inheritsOrigin(nested.url) { return true }
        if nested.url.isFileURL {
            guard topURL.isFileURL else { return false }
            let directory = topURL.deletingLastPathComponent().resolvingSymlinksInPath().path
            return nested.url.resolvingSymlinksInPath().path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/")
        }
        guard ["http", "https"].contains(nested.url.scheme?.lowercased() ?? "") else { return false }
        return !HydraCrossOriginFrames.legacy || NestedBrowsingContextStore.sameOrigin(nested.url, topURL)
    }

    /// The URL whose origin `document` has: its own, or its embedder's for about:blank / srcdoc.
    @MainActor private func originURL(of document: HNode) -> URL {
        var document = document
        var visited = Set<UUID>()
        while document != topDocument, visited.insert(document.id).inserted,
              let nested = NestedBrowsingContextStore.shared.context(owningDocument: document) {
            guard Self.inheritsOrigin(nested.url), let element = nested.container,
                  let embedder = NestedBrowsingContextStore.documentRoot(of: element) else { return nested.url }
            document = embedder
        }
        return topURL
    }

    /// Whether `document` (an embedder) has an opaque origin: it, or the document it inherits its origin from, is
    /// sandboxed without allow-same-origin.
    @MainActor private func isOpaque(_ document: HNode) -> Bool {
        var document = document
        var visited = Set<UUID>()
        while document != topDocument, visited.insert(document.id).inserted,
              let nested = NestedBrowsingContextStore.shared.context(owningDocument: document), let element = nested.container {
            if !Self.allows(element, token: "allow-same-origin") { return true }
            guard Self.inheritsOrigin(nested.url), let embedder = NestedBrowsingContextStore.documentRoot(of: element) else { return false }
            document = embedder
        }
        return false
    }

    private static func inheritsOrigin(_ url: URL) -> Bool {
        url.absoluteString == "about:blank" || url.absoluteString == "about:srcdoc"
    }

    private static func allows(_ element: HNode, token: String) -> Bool {
        NestedBrowsingContextStore.sandboxTokens(of: element)?.contains(token) ?? true
    }

    @MainActor private func snapshot(_ nested: NestedBrowsingContext) -> Document? {
        guard !token.isRetired, let element = nested.container, mayExpose(nested, element),
              let embedder = NestedBrowsingContextStore.documentRoot(of: element), accessibleEmbedder(embedder) else { return nil }
        var allowsScripts = nested.allowsScripts && Self.allows(element, token: "allow-scripts")
        var ancestor = embedder
        while allowsScripts, ancestor != topDocument,
              let parent = NestedBrowsingContextStore.shared.context(owningDocument: ancestor),
              let container = parent.container, let next = NestedBrowsingContextStore.documentRoot(of: container) {
            allowsScripts = parent.allowsScripts && Self.allows(container, token: "allow-scripts")
            ancestor = next
        }
        let inherits = Self.inheritsOrigin(nested.url)
        var opaque = false, crossOrigin = false, sandbox: Set<String>?
        if !HydraCrossOriginFrames.legacy {
            sandbox = HydraCrossOriginFrames.effectiveSandbox(of: element, top: topDocument)
            opaque = !Self.allows(element, token: "allow-same-origin")
            if inherits {
                // about:blank / srcdoc: its embedder's origin, opaque again when the embedder's is.
                crossOrigin = opaque
            } else {
                crossOrigin = opaque || isOpaque(embedder) ||
                    !NestedBrowsingContextStore.sameOrigin(nested.url, originURL(of: embedder))
            }
        }
        return Document(element: element, document: nested.document, embedder: embedder, url: nested.url, base: nested.baseURL,
                        inheritsOrigin: inherits, crossOrigin: crossOrigin, opaque: opaque, sandbox: sandbox,
                        allowsScripts: allowsScripts, complete: nested.isComplete,
                        revision: nested.navigationRevision)
    }

    @MainActor private func didInstall(_ nested: NestedBrowsingContext) {
        guard let element = nested.container else { return }
        guard let installed = snapshot(nested) else {
            Self.log("install \(nested.url.lastPathComponent): not exposed (sameOrigin=\(nested.isSameOrigin))")
            HostHop.toHost { [weak self] in self?.prune() }
            return
        }
        // A frame with only a player needs a realm too: its media runs on the page thread's element state (the
        // browser's 2026-12-23 rule; `HYDRADOM_JB_XO_FRAMES_LEGACY=1`: scripts only).
        let hasScripts = installed.allowsScripts && !Self.elements(HydraCrossOriginFrames.legacy ? ["script"] : Self.activeTags,
                                                                   in: installed.document).isEmpty
        Self.log("install \(nested.url.lastPathComponent): scripts=\(Self.elements(["script"], in: installed.document).count) allowsScripts=\(installed.allowsScripts) crossOrigin=\(installed.crossOrigin)")
        let hold = hasScripts ? NestedBrowsingContextStore.shared.holdLoad(nested) : nil
        let snapshot = hold.flatMap { _ in self.snapshot(nested) } ?? installed
        HostHop.toHost { [weak self] in
            guard let self else { return }
            if let current = self.realms[element.id], current.document != snapshot.document, self.isCurrent(snapshot) {
                self.retire(element.id, navigating: true)
            }
            if hasScripts {
                self.pending.append(ScriptWork(document: snapshot, hold: hold))
                self.scheduleScriptWork()
            }
        }
    }

    private func context(for snapshot: Document) -> JustContext? {
        if let previous = realms[snapshot.element.id] {
            if previous.document == snapshot.document { return previous.context }
            retire(snapshot.element.id, navigating: true)
            if let cached = realms[snapshot.element.id] {
                return cached.document == snapshot.document ? cached.context : nil
            }
            guard isCurrent(snapshot) else { return nil }
        }
        guard let embedder = context(forEmbedder: snapshot.embedder), let child = embedder.tryNewRealm() else {
            Self.log("no realm for \(snapshot.url.lastPathComponent)")
            return nil
        }

        justSetDocumentURL(snapshot.url, for: snapshot.document, baseURL: snapshot.base)
        boundDocuments.append(snapshot.document)
        let baseURL = DocumentBaseURL.of(snapshot.document, fallback: snapshot.base)
        let elementHost = snapshot.element.host
        if snapshot.crossOrigin {
            // A sandbox without allow-same-origin: an opaque origin ("null") in the engine too (`window.origin`,
            // `event.origin`, origin checks between windows; Just's JUST_FRAME_OPAQUE_ORIGIN_LEGACY=1 = the URL's).
            child.configureCrossOriginFrame(parent: embedder, element: elementHost, url: snapshot.url.absoluteString,
                                            baseURL: baseURL.absoluteString, opaqueOrigin: snapshot.opaque)
            configurePartition(child, snapshot: snapshot)
        } else {
            child.configureSameOriginFrame(parent: embedder, element: elementHost, url: snapshot.url.absoluteString,
                                           baseURL: baseURL.absoluteString, inheritsOrigin: snapshot.inheritsOrigin)
        }
        child.window.name = snapshot.element.attributes["name"] ?? ""
        // The default policy (strict-origin-when-cross-origin): the embedder's URL, or only its origin.
        child.window.referrer = snapshot.crossOrigin
            ? URL(string: embedder.window.url).map { HydraCrossOriginFrames.crossOriginReferrer(from: $0, to: snapshot.url) } ?? ""
            : embedder.window.url
        child.window.frameScheduler = page
        // Resize / Intersection observers in the frame read its layout through the page's host, which answers a
        // frame's nodes from the frame's own geometry (HYDRADOM_JB_FRAME_OBSERVERS_LEGACY=1: no layout host, boxes 0).
        if !Self.observersLegacy { child.window.layout = page }
        let services = Services()
        services.page = page
        services.window = child.window
        services.context = child
        if !HydraCrossOriginFrames.legacy {
            child.window.mediaQueries = services
            let element = snapshot.element
            services.navigate = { [weak self] url, kind in
                guard let target = URL(string: url) else { return }
                HydraCrossOriginFrames.log("frame \(kind.rawValue) own location -> \(url.prefix(100))")
                self?.navigateFrame(element, to: target)
            }
            services.open = { [weak self] url, target in
                guard let self else { return }
                if target.lowercased() == "_self", let next = URL(string: url) {
                    self.navigateFrame(element, to: next)
                } else {
                    self.openPopup(url, target: target, from: snapshot)
                }
            }
            services.activate = { [weak self, weak child] node, kind in
                guard let self, let child, kind == .hyperlink else { return false }
                return self.activateLink(node, in: snapshot, context: child)
            }
            services.submit = { [weak self] form, submitter, entries in
                self?.submitForm(form, submitter: submitter, entries: entries, in: snapshot) ?? false
            }
            child.window.navigation = services
            child.interactionHost = services
        }
        let laidOut = HydraFrameGeometry.legacy ? nil : viewports[snapshot.element.id]
        child.window.viewport = JustViewport(width: laidOut.map { Int($0.width) } ?? Int(snapshot.element.attributes["width"] ?? "") ?? 300,
                                            height: laidOut.map { Int($0.height) } ?? Int(snapshot.element.attributes["height"] ?? "") ?? 150,
                                            devicePixelRatio: embedder.window.viewport.devicePixelRatio)
        child.attachDocument(snapshot.document.host, readyState: snapshot.complete ? .complete : .loading,
                             visibility: embedder.documentVisibility)
        child.domMutationHook = { [weak self, weak child] mutation in
            guard let self, let target = hnode(host: mutation.target) else { return }
            self.mutated(mutation, node: target)
            // The frame's layout changes with its DOM: its observers look at it in the next frame.
            if !Self.observersLegacy, child?.hasLayoutObservers == true { self.page?.scheduleAnimationFrame() }
            HostHop.toMain {
                let store = NestedBrowsingContextStore.shared
                guard !self.token.isRetired, store.existingContext(forContainer: snapshot.element.id)?.document == snapshot.document else { return }
                store.noteFrameMutations(container: snapshot.element.id, [target.id])
            }
        }
        page?.configureTextControls(child) { [weak self] target in
            guard let self else { return }
            HostHop.toMain {
                let store = NestedBrowsingContextStore.shared
                guard !self.token.isRetired, store.existingContext(forContainer: snapshot.element.id)?.document == snapshot.document else { return }
                store.noteFrameMutations(container: snapshot.element.id, [target.id])
            }
        }
        child.adoptedStyleSheetsDidChange = { [weak self] target, changes in
            guard let self, !self.token.isRetired, let root = hnode(host: target),
                  root == snapshot.document || hnode(host: root.host.justOwnerDocument) == snapshot.document else { return }
            guard CSSOMSheetOverrides.shared.setConstructedStyleSheets(changes, in: root,
                                                                       document: snapshot.document) else { return }
            let id = (root.shadowHost ?? root).id
            HostHop.toMain {
                let store = NestedBrowsingContextStore.shared
                guard !self.token.isRetired,
                      store.existingContext(forContainer: snapshot.element.id)?.document == snapshot.document else { return }
                store.noteFrameMutations(container: snapshot.element.id, [id])
            }
        }
        if snapshot.allowsScripts {
            if HydraCrossOriginFrames.legacy {
                prepareLoader(child, snapshot.inheritsOrigin ? topURL : snapshot.url)
            } else {
                // Scripts, modules and workers load as the document's origin: its own, or its embedder's for
                // about:blank / srcdoc (the browser's `originURL(of:)`).
                let origin = HostHop.mainSync(token, fallback: snapshot.url) { self.originURL(of: snapshot.document) }
                services.workers = page?.configureFrameRealm(child, url: origin, document: snapshot.document, base: snapshot.base)
                prepareLoader(child, origin)
            }
            child.scriptingEnabled = true
        }
        realms[snapshot.element.id] = Realm(element: snapshot.element, document: snapshot.document, context: child,
                                            animationOrigin: child.owner.clock.now,
                                            elementHost: Self.elementHoldLegacy ? nil : elementHost, services: services)
        HydraCrossOriginFrames.log("realm crossOrigin=\(snapshot.crossOrigin) opaque=\(snapshot.opaque) scripts=\(snapshot.allowsScripts) "
            + "sandbox=\(snapshot.sandbox.map { $0.sorted().joined(separator: " ") } ?? "-") \(snapshot.url.absoluteString.prefix(100))")
        realmByDocument[snapshot.document.id] = child
        return child
    }

    /// A frame of another origin: storage keyed by (origin, top-level site) when its site is not the top page's
    /// (HydraCrossOriginFrames.storageKey; Safari's partitioning), none for an opaque origin; fetches and
    /// `document.cookie` of an opaque origin are refused ("null"). Cookies stay in the top-level site's jar.
    private func configurePartition(_ child: JustContext, snapshot: Document) {
        let storage = page?.webStorageHost
        if snapshot.opaque {
            child.fetchSettings.origin = "null"
            if let storage { child.configureWebStorage(origin: nil, url: snapshot.url.absoluteString, host: storage) }
            HydraCrossOriginFrames.log("opaque origin for sandboxed \(snapshot.url.absoluteString.prefix(90)): no storage, no cookies")
            return
        }
        guard let storage, let key = HydraCrossOriginFrames.storageKey(frameURL: snapshot.url, topURL: topURL) else { return }
        child.configureWebStorage(origin: key, url: snapshot.url.absoluteString, host: storage)
        HydraCrossOriginFrames.log("storage key \(key) for \(snapshot.url.absoluteString.prefix(90))")
    }

    private func context(forEmbedder document: HNode) -> JustContext? {
        if document == topDocument { return page?.context }
        if let context = realmByDocument[document.id] { return context }
        let parent = HostHop.mainSync(token, fallback: Optional<Document>.none) {
            guard let enclosing = NestedBrowsingContextStore.shared.context(owningDocument: document),
                  enclosing.document == document else { return nil }
            return self.snapshot(enclosing)
        }
        return parent.flatMap { context(for: $0) }
    }

    private func isCurrent(_ snapshot: Document) -> Bool {
        HostHop.mainSync(token, fallback: false) {
            guard let nested = NestedBrowsingContextStore.shared.existingContext(forContainer: snapshot.element.id),
                  nested.document == snapshot.document, nested.navigationRevision == snapshot.revision,
                  self.snapshot(nested) != nil else { return false }
            return true
        }
    }

    private func prune() {
        let documents = realms.mapValues(\.document)
        let inactive = HostHop.mainSync(token, fallback: [UUID]()) {
            let store = NestedBrowsingContextStore.shared
            return documents.compactMap { id, document in
                guard let active = store.existingContext(forContainer: id), active.document == document,
                      self.snapshot(active) != nil else { return id }
                return nil
            }
        }
        for id in inactive {
            let navigating = realms[id].map { NestedBrowsingContextStore.documentRoot(of: $0.element) != nil } ?? false
            retire(id, navigating: navigating)
        }
    }

    private func retire(_ id: UUID, navigating: Bool) {
        guard let frame = realms.removeValue(forKey: id) else { return }
        realmByDocument.removeValue(forKey: frame.document.id)
        streams.removeValue(forKey: frame.document.id)
        deliveredWindowLoad.removeValue(forKey: frame.document.id)
        let showing = displayedDocuments.remove(frame.document.id) != nil
        if let page, page.isOpen {
            if !token.isRetired { page.unloadFrame(frame.context, showing: showing, navigating: navigating) }
            frame.context.retireFrameDocument()
            frame.services.workers?.close()
        }
    }

    private func didComplete(_ snapshot: Document) {
        guard !token.isRetired, isCurrent(snapshot), let frame = realms[snapshot.element.id],
              frame.document == snapshot.document, deliveredWindowLoad[snapshot.document.id] != snapshot.revision else { return }
        deliveredWindowLoad[snapshot.document.id] = snapshot.revision
        frame.context.setDocumentReadyState(.complete)
        _ = frame.context.dispatchHostEvent(JustHostEvent(.event, "load"), legacyTargetOverride: true)
        page?.finishHostTask()
    }

    private func deliverContainerLoad(_ element: HNode) {
        guard !token.isRetired else { return }
        let active = HostHop.mainSync(token, fallback: (loaded: false, frame: Optional<Document>.none)) {
            guard let nested = NestedBrowsingContextStore.shared.existingContext(forContainer: element.id),
                  nested.isComplete else { return (false, nil) }
            return (true, self.snapshot(nested))
        }
        guard active.loaded else { return }
        if let snapshot = active.frame {
            didComplete(snapshot)
            guard isCurrent(snapshot) else { return }
        }
        page?.fire("load", at: element)
        if let snapshot = active.frame, isCurrent(snapshot), displayedDocuments.insert(snapshot.document.id).inserted,
           let frame = realms[element.id], frame.document == snapshot.document {
            page?.showFrameAfterLoad(frame.context)
        }
    }

    private func scheduleScriptWork() {
        guard mayRunScripts, !running, !pending.isEmpty, !token.isRetired else { return }
        running = true
        Task { @JeffJSHostActor [weak self] in await self?.runPending() }
    }

    @JeffJSHostActor private func runPending() async {
        defer { running = false }
        while !pending.isEmpty, !token.isRetired {
            let work = pending.removeFirst(), snapshot = work.document
            if Self.debug {
                Self.log("run \(snapshot.url.lastPathComponent): current=\(isCurrent(snapshot)) started=\(scriptsStarted.contains(snapshot.document.id))")
            }
            if isCurrent(snapshot), let child = context(for: snapshot),
               scriptsStarted.insert(snapshot.document.id).inserted {
                await runScripts(in: snapshot, context: child)
            }
            if let hold = work.hold {
                HostHop.toMain { [token] in
                    let store = NestedBrowsingContextStore.shared
                    guard !token.isRetired, let nested = store.existingContext(forContainer: snapshot.element.id),
                          nested.document == snapshot.document else { return }
                    store.releaseLoad(nested, navigationID: hold)
                }
            }
        }
    }

    @JeffJSHostActor private func runScripts(in snapshot: Document, context: JustContext) async {
        let scripts = Self.elements(["script"], in: snapshot.document)
        for script in scripts { context.scriptCreatedByParser(script.host) }
        Self.log("realm for \(snapshot.url.lastPathComponent): \(scripts.count) scripts")
        for script in scripts {
            guard !token.isRetired, page?.isOpen == true, isCurrent(snapshot) else { return }
            let blocking = context.parserPrepareScript(script.host)
            if Self.debug {
                let owner = hnode(host: script.host.justOwnerDocument)
                Self.log("prepare script: blocking=\(blocking) started=\(context.scriptAlreadyStarted(script.host)) " +
                         "ownerIsFrameDoc=\(owner == snapshot.document) ownerIsTop=\(owner == topDocument) errors=\(page?.errors.count ?? -1)")
            }
            if blocking {
                while page?.isOpen == true && !token.isRetired &&
                        !context.executePendingParsingBlockingScript(in: snapshot.document.host) {
                    try? await Task.sleep(for: .milliseconds(5))
                    guard isCurrent(snapshot) else { return }
                    page?.pump()
                }
            }
            page?.finishHostTask()
        }
        if Self.debug {
            let v = context.eval(source: "[parent === window, String(window.frameElement)].join(' ')", filename: "frames-debug")
            Self.log("\(snapshot.url.lastPathComponent) after scripts: parentIsSelf frameElement = \(context.string(of: v) ?? "exception")")
        }
        guard page?.isOpen == true, !token.isRetired, isCurrent(snapshot) else { return }
        context.setDocumentReadyState(.interactive)
        var deferredComplete = false
        context.finishParsing(snapshot.document.host) { deferredComplete = true }
        while !deferredComplete, page?.isOpen == true, !token.isRetired {
            try? await Task.sleep(for: .milliseconds(5))
            guard isCurrent(snapshot) else { return }
            page?.pump()
        }
        guard page?.isOpen == true, !token.isRetired, isCurrent(snapshot) else { return }
        _ = context.dispatchHostEvent(JustHostEvent(.event, "DOMContentLoaded", bubbles: true), target: snapshot.document.host)
        if !HydraCrossOriginFrames.legacy {
            for node in Self.elements(Self.mediaTags, in: snapshot.document) {
                let host = node.host
                withExtendedLifetime(host) { context.mediaElement(for: host)?.noteConnected() }
            }
        }
        page?.finishHostTask()
    }

    private static let mediaTags: Set<String> = ["video", "audio"]
    private static let activeTags = mediaTags.union(["script"])

    private static func elements(_ tags: Set<String>, in document: HNode) -> [HNode] {
        var result: [HNode] = [], stack = [document]
        while let node = stack.popLast() {
            if let tag = node.tagName, tags.contains(tag) { result.append(node) }
            if node.tagName != "template" { stack.append(contentsOf: node.children.reversed()) }
        }
        return result
    }
}

/// Mutations on the page thread can arrive while a main-thread scan is in flight.
/// A load listener may navigate its iframe before the page thread receives scan completion.
private nonisolated struct JustFrameRescanQueue {
    private var running = Set<UUID>()
    private var queued: [UUID: Set<UUID>] = [:]

    mutating func enqueue(document: UUID, target: UUID) -> Set<UUID>? {
        queued[document, default: []].insert(target)
        return takeBatch(document)
    }

    mutating func complete(document: UUID) -> Set<UUID>? {
        running.remove(document)
        return takeBatch(document)
    }

    private mutating func takeBatch(_ document: UUID) -> Set<UUID>? {
        guard !running.contains(document), let changes = queued.removeValue(forKey: document) else { return nil }
        running.insert(document)
        return changes
    }
}
