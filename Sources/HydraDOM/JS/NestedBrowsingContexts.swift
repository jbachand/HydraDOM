import Foundation

// MARK: - Nested browsing contexts (`<iframe>`)
//
// HTML §4.8.5: an `<iframe>` in a document has a child navigable whose active
// document is (a) the `srcdoc` attribute parsed as a whole document at
// `about:srcdoc` (base URL = the embedder's), (b) the resource `src` names,
// fetched like any document, or (c) `about:blank`. This file owns the document
// half — navigation, the fetched stylesheets, the `load` event bookkeeping and
// the embedder's `load` delay — so the JS glue (which the boot harness compiles
// without `Layout/`/`Renderer/`) can use it. Style, layout and paint of the
// nested document happen in `Renderer/NestedDocumentView.swift`, which observes
// a context through `NestedBrowsingContextObserver`.
//
// The nested document is parsed with the scripting flag off (like a DOMParser document); on JeffJS a same-origin
// frame's scripts then run in the frame's own realm (JS/JeffJSFrameRealms.swift, `documentInstalled`). JSC: they never
// run. While they run the frame's completion is held (`holdLoad` / `releaseLoad`): HTML's "the end" of the frame
// document — its `load` (`documentCompleted`), then the container's `load` in the embedder, then the frame's `pageshow`
// (`containerLoadDelivered`) — comes after its scripts and DOMContentLoaded, and the embedder's own `load` waits for
// all of it (`waitForFrames`). Navigation

/// A view presenting a nested browsing context's document.
@MainActor
protocol NestedBrowsingContextObserver: AnyObject {
    func nestedBrowsingContextDidChange(_ context: NestedBrowsingContext)
}

/// A frame's document as a painter laid it out, for its realm's geometry reads (port of the browser's
/// `NestedFrameLayout`, 76226cb; a browser app frame geometry: `HydraFrameGeometry` below).
nonisolated struct NestedFrameLayout: @unchecked Sendable {
    let snapshot: CSSOMViewGeometry.Snapshot
    /// Changes with every layout.
    let token: Int
}

/// Frame geometry and viewport (a browser app, 2026-12-26; the browser's 76226cb port: `NestedFrameLayoutSource`,
/// `viewportChanged`): a frame realm's layout reads answer from the layout this painter gives the frame, and the
/// frame's window follows its content box. `HYDRADOM_JB_FRAME_GEOMETRY_LEGACY=1` = old (frame reads 0, the window stays at
/// the iframe's width / height attributes or 300x150). `HYDRADOM_JB_FRAME_GEOMETRY_DEBUG=1` prints `[FrameGeometry]`.
nonisolated enum HydraFrameGeometry {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JB_FRAME_GEOMETRY_LEGACY"] == "1"
        if on { print("[FrameGeometry] frame layout reads and viewport off (HYDRADOM_JB_FRAME_GEOMETRY_LEGACY=1)") }
        return on
    }()
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_JB_FRAME_GEOMETRY_DEBUG"] == "1"
    @inline(__always) static func log(_ s: @autoclosure () -> String) { if debug { print("[FrameGeometry] " + s()) } }
}

/// A frame's document as last laid out, read on the page thread (the browser's `NestedFrameGeometry`).
nonisolated final class NestedFrameGeometry {
    private let geometry = CSSOMViewGeometry()
    private var token: Int?

    func update(_ layout: NestedFrameLayout) {
        guard token != layout.token else { return }
        token = layout.token
        JeffJSHostActor.assumeIsolated { geometry.update(layout.snapshot) }
    }

    /// Takes the painter's layout of `document` as it is now (laid out again when it changed).
    func refresh(_ document: HNode, token abort: AbortToken) {
        let layout = HostHop.mainSync(abort, fallback: Optional<NestedFrameLayout>.none) {
            let store = NestedBrowsingContextStore.shared
            return store.context(owningDocument: document).flatMap { store.frameLayout(of: $0) }
        }
        if let layout { update(layout) }
    }

    func read<T>(_ work: @JeffJSHostActor (CSSOMViewGeometry) -> T) -> T {
        nonisolated(unsafe) var result: T?
        nonisolated(unsafe) let work = work
        JeffJSHostActor.assumeIsolated { result = work(geometry) }
        return result!
    }
}

/// A painter that lays out nested documents. `frameLayout` lays the document out again when it changed.
@MainActor
protocol NestedFrameLayoutSource: AnyObject {
    func frameLayout(of context: NestedBrowsingContext) -> NestedFrameLayout?
}

/// One `<iframe>`'s child navigable and its active document.
/// Plain state, written on main (the store's navigation) and read by the page thread's frame code (a frame
/// realm checks `document`, `isSameOrigin`, `containerID`): reads may be a beat stale, never unsafe words.
nonisolated final class NestedBrowsingContext: @unchecked Sendable {
    let containerID: UUID
    /// The `<iframe>` element (the navigable's container).
    @HWeakRef private(set) var container: HNode?
    /// The active document: the initial `about:blank` until a navigation completes.
    fileprivate(set) var document: HNode
    fileprivate(set) var url: URL
    /// The document base URL (`about:srcdoc` / `about:blank`: the embedder's).
    fileprivate(set) var baseURL: URL
    /// The navigation finished (document parsed, stylesheets fetched, nested frames loaded).
    fileprivate(set) var isComplete = false
    /// External stylesheets of the active document, by URL.
    fileprivate(set) var sheetsByURL: [URL: CSSStyleSheet] = [:]
    /// Bumped whenever the document or anything it is styled with changes.
    fileprivate(set) var generation = 0
    /// Same origin as the embedder (HTML §7.1.3): `about:srcdoc` / `about:blank` inherit it.
    fileprivate(set) var isSameOrigin = true
    /// The navigation got no document (network failure): an error page, which no origin may script (port of the
    /// browser's 2026-12-23 cross-origin frames; read by `JustPageFrameHost`).
    fileprivate(set) var loadFailed = false
    /// Sandbox script permission of the active document, fixed when its navigation starts.
    fileprivate(set) var allowsScripts = true
    fileprivate var sourceKey: String?
    fileprivate var navigationID = 0
    var navigationRevision: Int { navigationID }
    fileprivate var loadEventQueued = false
    /// The frame's realm is running its document's scripts: completion waits (`holdLoad`).
    fileprivate var loadHolds = 0
    /// The navigation that finished loading while held; completed at the last `releaseLoad`.
    fileprivate var completeWhenReleased: Int?
    /// `document.open()` / `write()` from the embedder: the markup written so far.
    fileprivate var writtenMarkup: String?
    /// The embedder's script opened this document (`document.open` / `write` with no `close` yet). HTML §8.4.1: that
    /// does not delay the embedder's load event (the frame's own navigation already ended).
    var isOpenedByScript: Bool { writtenMarkup != nil || justStreamOpen }
    /// A Just realm's `document.open` stream that has not finished (`beginJustDocumentStream` → `finishJustDocumentStream`).
    fileprivate var justStreamOpen = false
    /// The HydraDOM stream page (its top document's id) the frame belongs to, frames of frames included
    /// (`NestedBrowsingContextStore.registerPage`); nil = the browser's single top document (the store-wide state).
    fileprivate(set) var pageID: UUID?

    fileprivate init(container: HNode, url: URL, baseURL: URL) {
        self.containerID = container.id
        self.container = container
        self.url = url
        self.baseURL = baseURL
        self.document = NestedBrowsingContextStore.makeBlankDocument()
    }

    private var nodeIDs: Set<UUID> = []
    private var nodeIDsGeneration = -1

    /// Every node id of the active document (cached per generation).
    func nodeIDSet() -> Set<UUID> {
        if nodeIDsGeneration == generation { return nodeIDs }
        var out: Set<UUID> = []
        var stack: [HNode] = [document]
        while let node = stack.popLast(), out.count < 200_000 {
            out.insert(node.id)
            stack.append(contentsOf: node.children)
        }
        nodeIDs = out
        nodeIDsGeneration = generation
        return out
    }

    /// `scrolling="no"` (HTML §16.4, obsolete but honoured) turns scrolling off.
    var scrollingEnabled: Bool {
        (container?.attributes["scrolling"] ?? "").lowercased() != "no"
    }

    /// `document.readyState` of the active document.
    var readyState: String { isComplete ? "complete" : "loading" }

    /// The active document's stylesheets in document order (Cascade 4 §6.1): `<style>`
    /// blocks and the fetched `<link rel=stylesheet>` sheets.
    func orderedStyleSheets() -> CSSStyleSheetCollection {
        var sheets: [CSSStyleSheet] = []
        var stack: [HNode] = [document]
        var visited = 0
        while let node = stack.popLast(), visited < 50_000 {
            visited += 1
            if node.nodeType == .element, let tag = node.tagName {
                if tag == "style" {
                    sheets.append(CSSParser.parse(CSSOMSheetOverrides.cssText(ofStyleElement: node), sourceURL: nil))
                } else if tag == "link", let url = NestedBrowsingContextStore.stylesheetURL(of: node, base: baseURL),
                          let sheet = sheetsByURL[url] {
                    sheets.append(sheet)
                }
                if tag == "template" { continue }
            }
            let kids = node.children
            for i in stride(from: kids.count - 1, through: 0, by: -1) { stack.append(kids[i]) }
        }
        // Frames of another origin run their own scripts now (JustPageFrameHost, HydraCrossOriginFrames.swift), so
        // their constructed sheets apply too. `HYDRADOM_JB_XO_FRAMES_LEGACY=1`: same-origin frames only (old).
        if isSameOrigin || !NestedBrowsingContextStore.crossOriginFramesLegacy {
            sheets.append(contentsOf: CSSOMSheetOverrides.shared.adoptedSheets(in: document).map { $0.parse() })
        }
        return CSSStyleSheetCollection(sheets: sheets)
    }
}

@MainActor
final class NestedBrowsingContextStore {
    static let shared = NestedBrowsingContextStore()

    /// Fires `load` at an `<iframe>` of the top-level document (installed by the JS engine).
    var fireLoadEvent: ((HNode) -> Void)?
    /// A context's active document changed (navigation, srcdoc, document.write) —
    /// installed by the JS engine, which gives a same-origin frame whose document has
    /// scripts its own realm and runs them (JeffJS iframe realms, JS/JeffJSFrameRealms.swift).
    var documentInstalled: ((NestedBrowsingContext) -> Void)?
    /// A context's document completed (HTML "the end" for the frame: readyState complete, its window's
    /// `load`) — called before the container's `load` is queued. Installed by the JS engine.
    var documentCompleted: ((NestedBrowsingContext) -> Void)?
    /// The container's `load` was delivered (the frame's `pageshow` follows it, as in WebKit).
    var containerLoadDelivered: ((NestedBrowsingContext) -> Void)?
    /// A frame's document was laid out for a new viewport size (its realm's `innerWidth`, media queries and `resize`;
    /// the browser's hook, ported for a browser app: HydraFrameGeometry.swift).
    var viewportChanged: ((NestedBrowsingContext, CGSize) -> Void)?
    private(set) var loadEventsEnabled = false
    /// The painters that lay frames out (HydraFrameLayouts): a frame realm's geometry reads.
    private var layoutSources: [WeakLayoutSource] = []

    private struct WeakLayoutSource { weak var value: NestedFrameLayoutSource? }

    func addLayoutSource(_ source: NestedFrameLayoutSource) {
        layoutSources.removeAll { $0.value == nil || $0.value === source }
        layoutSources.append(WeakLayoutSource(value: source))
    }

    /// The active document laid out as it is now; nil when no painter gives the frame a box.
    func frameLayout(of ctx: NestedBrowsingContext) -> NestedFrameLayout? {
        for source in layoutSources.reversed() {
            if let layout = source.value?.frameLayout(of: ctx) { return layout }
        }
        return nil
    }

    private var topBaseURL: URL?
    private var topURL: URL?
    private var userAgent = HTMLFetcher.defaultDesktopUserAgent
    private let fetcher = HTMLFetcher()
    private var contexts: [UUID: NestedBrowsingContext] = [:]
    /// Active document node id → its context (a nested iframe's embedder).
    private var contextByDocument: [UUID: NestedBrowsingContext] = [:]
    private var observers: [UUID: [WeakObserver]] = [:]
    /// Completed contexts whose `load` has not been fired yet, in completion order.
    private var pendingLoads: [UUID] = []
    private var epoch = 0

    private struct WeakObserver {
        weak var value: NestedBrowsingContextObserver?
    }

    private init() {}

    /// The top document's network policy (a HydraDOM `HydraStreamPage` other than `.all`; set after `reset`, which
    /// clears it): a refused http(s) frame document is not requested and the frame stays about:blank (load failed,
    /// its `load` still fires); a frame document's refused `<link>` sheets are skipped. nil = every URL.
    /// `HYDRADOM_NONBROWSING_FEATURES_LEGACY=1` never sets it (stream pages other than `.all` have no frames then).
    var networkPolicy: ((URL) -> Bool)?
    private func refusedByPolicy(_ url: URL, ctx: NestedBrowsingContext) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        if let pageID = ctx.pageID {
            // A stream page's frame: its own page's policy. A page that closed (or never registered) refuses.
            guard let page = pages[pageID] else {
                if Self.perPageDebug { print("[PerPageStores] frame of a closed page: refused \(url.host ?? "?")") }
                return true
            }
            guard let policy = page.policy, !policy(url) else { return false }
            if Self.perPageDebug || ProcessInfo.processInfo.environment["HYDRADOM_NONBROWSING_FEATURES_DEBUG"] == "1" {
                print("[EveryPage] frame: network policy of page \(pageID.uuidString.prefix(6)) refused \(url.host ?? "?")")
            }
            return true
        }
        guard let networkPolicy, !networkPolicy(url) else { return false }
        if ProcessInfo.processInfo.environment["HYDRADOM_NONBROWSING_FEATURES_DEBUG"] == "1" {
            print("[EveryPage] frame: network policy refused \(url.host ?? "?")")
        }
        return true
    }

    /// A new top-level document: every nested context of the previous one is discarded.
    func reset(url: URL?, baseURL: URL?, userAgent: String?) {
        networkPolicy = nil
        epoch += 1
        if !pages.isEmpty {
            // Registered stream pages keep their frames: only the browser's (store-wide) document starts over.
            let kept = contexts.filter { $0.value.pageID != nil }
            contexts = kept
            contextByDocument = contextByDocument.filter { $0.value.pageID != nil }
            observers = observers.filter { kept[$0.key] != nil }
            pendingLoads.removeAll { kept[$0] == nil }
        } else {
            contexts.removeAll()
            contextByDocument.removeAll()
            observers.removeAll()
            pendingLoads.removeAll()
        }
        loadEventsEnabled = false
        topURL = url
        topBaseURL = baseURL
        if let userAgent { self.userAgent = userAgent }
    }

    /// The browser's document has frames (stream pages' frames are not the browser's).
    var hasContexts: Bool { pages.isEmpty ? !contexts.isEmpty : contexts.values.contains { $0.pageID == nil } }

    /// Back/forward cache (BackForwardCache.swift): the frozen page's nested browsing contexts and
    /// the engine hooks that serve them leave with it and come back at its restore.
    struct Snapshot {
        fileprivate let fireLoadEvent: ((HNode) -> Void)?
        fileprivate let documentInstalled: ((NestedBrowsingContext) -> Void)?
        fileprivate let documentCompleted: ((NestedBrowsingContext) -> Void)?
        fileprivate let containerLoadDelivered: ((NestedBrowsingContext) -> Void)?
        fileprivate let viewportChanged: ((NestedBrowsingContext, CGSize) -> Void)?
        fileprivate let loadEventsEnabled: Bool
        fileprivate let topBaseURL: URL?, topURL: URL?, userAgent: String
        fileprivate let contexts: [UUID: NestedBrowsingContext]
        fileprivate let contextByDocument: [UUID: NestedBrowsingContext]
        fileprivate let pendingLoads: [UUID]
    }
    func exportState() -> Snapshot {
        Snapshot(fireLoadEvent: fireLoadEvent, documentInstalled: documentInstalled, documentCompleted: documentCompleted,
                 containerLoadDelivered: containerLoadDelivered, viewportChanged: viewportChanged, loadEventsEnabled: loadEventsEnabled,
                 topBaseURL: topBaseURL, topURL: topURL, userAgent: userAgent,
                 contexts: contexts.filter { $0.value.pageID == nil },
                 contextByDocument: contextByDocument.filter { $0.value.pageID == nil },
                 pendingLoads: pendingLoads.filter { contexts[$0]?.pageID == nil })
    }
    func importState(_ s: Snapshot) {
        reset(url: s.topURL, baseURL: s.topBaseURL, userAgent: s.userAgent)
        fireLoadEvent = s.fireLoadEvent
        documentInstalled = s.documentInstalled
        documentCompleted = s.documentCompleted
        containerLoadDelivered = s.containerLoadDelivered
        viewportChanged = s.viewportChanged
        loadEventsEnabled = s.loadEventsEnabled
        contexts.merge(s.contexts) { _, restored in restored }
        contextByDocument.merge(s.contextByDocument) { _, restored in restored }
        pendingLoads.append(contentsOf: s.pendingLoads)
    }

    func existingContext(forContainer id: UUID) -> NestedBrowsingContext? { contexts[id] }

    /// Every context under `root`, frames of frames after their frame, in tree order.
    func contextsInTreeOrder(from root: HNode) -> [NestedBrowsingContext] {
        var out: [NestedBrowsingContext] = []
        var seen = Set<UUID>()
        var stack: [HNode] = Self.iframes(in: root).reversed()
        while let iframe = stack.popLast(), out.count < 1_000 {
            guard let ctx = contexts[iframe.id], seen.insert(iframe.id).inserted else { continue }
            out.append(ctx)
            stack.append(contentsOf: Self.iframes(in: ctx.document).reversed())
        }
        return out
    }

    /// The frame's document is about to run scripts in its realm: its completion (and so its `load`,
    /// the container's `load` and the embedder's) waits for `releaseLoad`. A context that already
    /// completed but whose container `load` is still queued goes back to loading. Returns the
    /// navigation the hold belongs to, or nil when the container's `load` was already delivered.
    func holdLoad(_ ctx: NestedBrowsingContext) -> Int? {
        if ctx.isComplete {
            guard ctx.loadEventQueued else { return nil }
            ctx.isComplete = false
            ctx.loadEventQueued = false
            pendingLoads.removeAll { $0 == ctx.containerID }
            ctx.completeWhenReleased = ctx.navigationID
        }
        ctx.loadHolds += 1
        return ctx.navigationID
    }

    /// The scripts of the held navigation ran (and its DOMContentLoaded fired): complete it if it
    /// finished loading meanwhile.
    func releaseLoad(_ ctx: NestedBrowsingContext, navigationID: Int) {
        guard ctx.navigationID == navigationID, ctx.loadHolds > 0 else { return }
        ctx.loadHolds -= 1
        guard ctx.loadHolds == 0, let nav = ctx.completeWhenReleased else { return }
        ctx.completeWhenReleased = nil
        complete(ctx, navigationID: nav)
    }

    /// The context of a nested document (for a node inside it), if any.
    func context(owningDocument document: HNode) -> NestedBrowsingContext? { contextByDocument[document.id] }

    /// The `<iframe>`'s context, created on first use; its attributes are processed
    /// (HTML §4.8.5 "process the iframe attributes") every time, so a changed `src` /
    /// `srcdoc` navigates. Nil for an iframe that is not in a document.
    @discardableResult
    func context(for iframe: HNode) -> NestedBrowsingContext? {
        guard iframe.nodeType == .element, iframe.tagName == "iframe",
              let root = Self.documentRoot(of: iframe), !closedPages.contains(root.id) else { return nil }
        let embedder = contextByDocument[root.id]
        let pageID = Self.perPageLegacy ? nil : (embedder?.pageID ?? (pages[root.id] != nil ? root.id : nil))
        let embedderBase = embedder?.baseURL ?? pageID.flatMap { pages[$0]?.url } ?? topBaseURL ?? URL(string: "about:blank")!
        let ctx: NestedBrowsingContext
        if let existing = contexts[iframe.id] {
            ctx = existing
        } else {
            ctx = NestedBrowsingContext(container: iframe, url: URL(string: "about:blank")!, baseURL: embedderBase)
            ctx.pageID = pageID
            contexts[iframe.id] = ctx
            contextByDocument[ctx.document.id] = ctx
            if Self.perPageDebug, let pageID { print("[PerPageStores] frame \(iframe.id.uuidString.prefix(6)) of page \(pageID.uuidString.prefix(6))") }
        }
        processAttributes(ctx, iframe: iframe, embedderBase: embedderBase)
        return ctx
    }

    func observe(_ containerID: UUID, _ observer: NestedBrowsingContextObserver) {
        var list = observers[containerID, default: []].filter { $0.value != nil && $0.value !== observer }
        list.append(WeakObserver(value: observer))
        observers[containerID] = list
    }

    /// Every `<iframe>` in `root` (not in `<template>` contents) gets its context.
    func startFrames(in root: HNode) {
        for iframe in Self.iframes(in: root) { context(for: iframe) }
    }

    /// Starts the given `<iframe>`s (found off main by the caller, `Self.iframes(in:)`).
    func startFrames(_ iframes: [HNode]) {
        for iframe in iframes { context(for: iframe) }
    }

    /// Starts every frame in `root` and waits (bounded) until each has completed —
    /// the "delay the load event" of HTML §4.8.5 for the embedder's `load`.
    func waitForFrames(in root: HNode, timeout: TimeInterval) async {
        let frames = Self.iframes(in: root).compactMap { context(for: $0) }
        guard !frames.isEmpty else { return }
        let deadline = Date().addingTimeInterval(timeout)
        while frames.contains(where: { !$0.isComplete }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// From now on a completed navigation fires the container's `load` at once; the
    /// ones that completed before (while the embedder's scripts were still running)
    /// fire now, in completion order.
    func enableLoadEvents() {
        loadEventsEnabled = true
        deliverPendingLoads()
    }

    /// `enableLoadEvents` for the page whose top document is `document` (a registered stream page), else the browser's.
    func enableLoadEvents(document: HNode) {
        guard let page = pages[document.id] else { enableLoadEvents(); return }
        page.loadEventsEnabled = true
        deliverPendingLoads()
    }

    /// HTML §4.8.5 "process the iframe attributes" with the initial-insertion flag:
    /// an iframe with no `src`/`srcdoc` (or `about:blank`) runs the iframe load event
    /// steps synchronously when the parser inserts it, i.e. before any later script
    /// could listen. Fired here before the page's scripts run.
    func fireInitialBlankLoads(in root: HNode) {
        for iframe in Self.iframes(in: root) {
            guard let ctx = context(for: iframe), ctx.sourceKey == Self.blankKey, ctx.loadEventQueued else { continue }
            ctx.loadEventQueued = false
            pendingLoads.removeAll { $0 == ctx.containerID }
            if Self.isTopLevelContainer(iframe, store: self) { hooks(of: ctx)?.fireLoadEvent?(iframe) }
        }
    }

    // MARK: document.open / write / close from the embedder (HTML §8.4)

    /// The Just realm owns the replacement's live parser and clears the old document's DOM
    /// through its native mutation APIs. The store only starts a new renderer revision here.
    func beginJustDocumentStream(_ ctx: NestedBrowsingContext, entryURL: URL?) -> Int {
        ctx.navigationID += 1
        ctx.isComplete = false
        ctx.loadEventQueued = false
        ctx.loadHolds = 0
        ctx.completeWhenReleased = nil
        ctx.writtenMarkup = nil
        ctx.sheetsByURL = [:]
        ctx.justStreamOpen = true
        pendingLoads.removeAll { $0 == ctx.containerID }
        if let entryURL, let top = topURL(of: ctx),
           Self.sameOrigin(entryURL, top) || (entryURL.isFileURL && top.isFileURL) {
            ctx.url = entryURL
            ctx.baseURL = entryURL
        }
        return ctx.navigationID
    }

    func finishJustDocumentStream(_ ctx: NestedBrowsingContext, at revision: Int) {
        guard ctx.navigationID == revision, !ctx.isComplete else { return }
        ctx.justStreamOpen = false
        finishLoading(ctx, navigationID: revision)
    }

    func documentOpen(_ ctx: NestedBrowsingContext) {
        ctx.writtenMarkup = ""
        ctx.document.clearChildren()
        ctx.isComplete = false
        changed(ctx)
    }

    /// Appends markup to the open document and re-parses what has been written so far
    /// into the same document node (its JS wrapper stays the page's `contentDocument`).
    func documentWrite(_ ctx: NestedBrowsingContext, _ markup: String) {
        if ctx.writtenMarkup == nil { documentOpen(ctx) }
        ctx.writtenMarkup = (ctx.writtenMarkup ?? "") + markup
        let parsed = hparseDocument(ctx.writtenMarkup ?? "")
        ctx.document.clearChildren()
        for child in parsed.children { ctx.document.appendChild(child) }
        ctx.document.setQuirksMode(parsed.quirksMode)
        changed(ctx)
    }

    func documentClose(_ ctx: NestedBrowsingContext) {
        guard ctx.writtenMarkup != nil else { return }
        ctx.writtenMarkup = nil
        complete(ctx, navigationID: ctx.navigationID)
    }

    /// A script changed nodes of a nested document (the embedder reaching in through
    /// `contentDocument`): repaint that document. Returns the ids that belong to no
    /// nested document (a mutation record names the changed parent, which is known).
    func noteMutations(_ ids: Set<UUID>) -> Set<UUID> {
        guard !contexts.isEmpty, !ids.isEmpty else { return ids }
        pruneDisconnected()
        var rest = ids
        for ctx in contexts.values {
            let hit = rest.intersection(ctx.nodeIDSet())
            guard !hit.isEmpty else { continue }
            rest.subtract(hit)
            changed(ctx)
        }
        return rest
    }

    /// A frame realm's DOM changed (JS/JeffJSFrameRealms.swift): the frame is known, so no lookup by node id —
    /// `nodeIDSet` is cached per generation and misses nodes the script just created, so a frame whose only changes
    /// were new nodes was never repainted (a third-party widget's widget stayed blank about half the time).
    func noteFrameMutations(container: UUID, _ ids: Set<UUID>) {
        guard !ids.isEmpty, let ctx = contexts[container] else { _ = noteMutations(ids); return }
        changed(ctx)
    }

    /// HTML §4.8.5: an iframe removed from its document loses its nested navigable (a
    /// re-inserted one navigates afresh and fires `load` again).
    private func pruneDisconnected() {
        for (id, ctx) in contexts {
            guard let iframe = ctx.container, Self.documentRoot(of: iframe) != nil else {
                contexts.removeValue(forKey: id)
                contextByDocument.removeValue(forKey: ctx.document.id)
                observers.removeValue(forKey: id)
                pendingLoads.removeAll { $0 == id }
                ctx.navigationID += 1   // drops the results of a fetch still in flight
                continue
            }
        }
    }

    // MARK: - Navigation

    fileprivate static let blankKey = "blank"

    private func processAttributes(_ ctx: NestedBrowsingContext, iframe: HNode, embedderBase: URL) {
        let key: String
        let target: URL?
        if let srcdoc = iframe.attributes["srcdoc"] {
            key = "srcdoc\u{1}" + srcdoc
            target = nil
        } else {
            let raw = (iframe.attributes["src"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = raw.isEmpty ? nil : URL(string: raw, relativeTo: embedderBase)?.absoluteURL
            if let resolved, resolved.absoluteString != "about:blank" {
                key = "src\u{1}" + resolved.absoluteString
                target = resolved
            } else {
                key = Self.blankKey
                target = nil
            }
        }
        guard key != ctx.sourceKey else { return }
        ctx.sourceKey = key
        ctx.justStreamOpen = false
        ctx.navigationID += 1
        ctx.isComplete = false
        ctx.loadEventQueued = false
        ctx.writtenMarkup = nil
        ctx.loadHolds = 0   // holds belong to the previous document
        ctx.loadFailed = false
        ctx.completeWhenReleased = nil
        pendingLoads.removeAll { $0 == ctx.containerID }
        let navigationID = ctx.navigationID
        let sandbox = Self.sandboxTokens(of: iframe)
        let sandboxed = sandbox.map { !$0.contains("allow-same-origin") } ?? false
        let allowsScripts = sandbox?.contains("allow-scripts") ?? true
        if let srcdoc = iframe.attributes["srcdoc"] {
            // HTML §7.4.2.3.3: the srcdoc resource is the attribute's value; the document is
            // an iframe srcdoc document, which is never in quirks mode (§13.2.6.4.1).
            let doc = hparseDocument(srcdoc)
            doc.setQuirksMode(.noQuirks)
            install(ctx, document: doc, url: URL(string: "about:srcdoc")!, baseURL: embedderBase,
                    sameOrigin: !sandboxed, allowsScripts: allowsScripts)
            finishLoading(ctx, navigationID: navigationID)
        } else if let target {
            startFetch(ctx, url: target, navigationID: navigationID, sandboxed: sandboxed, allowsScripts: allowsScripts)
        } else {
            install(ctx, document: Self.makeBlankDocument(), url: URL(string: "about:blank")!, baseURL: embedderBase,
                    sameOrigin: !sandboxed, allowsScripts: allowsScripts)
            complete(ctx, navigationID: navigationID)
        }
    }

    /// `HYDRADOM_JB_XO_FRAMES_LEGACY=1` (or the browser's `HYDRADOM_CROSS_ORIGIN_FRAMES=0`): frames of another origin run no
    /// script, cannot be navigated by script, and keep their constructed sheets out (a browser app before 2026-12-26).
    nonisolated static let crossOriginFramesLegacy: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["HYDRADOM_JB_XO_FRAMES_LEGACY"] == "1" || env["HYDRADOM_CROSS_ORIGIN_FRAMES"] == "0"
    }()

    /// Script navigated the frame (its own `location`, a link in it, or another origin's script through the window):
    /// the `src` attribute stays (HTML "navigate" of the child navigable). Port of the browser's
    /// `NestedBrowsingContextStore.navigate` (2026-12-23). Only http(s) targets; the sandbox flags are re-read.
    func navigate(_ ctx: NestedBrowsingContext, to url: URL) {
        guard !Self.crossOriginFramesLegacy, let iframe = ctx.container,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        ctx.navigationID += 1
        ctx.justStreamOpen = false
        ctx.isComplete = false
        ctx.loadEventQueued = false
        ctx.writtenMarkup = nil
        ctx.loadHolds = 0
        ctx.loadFailed = false
        ctx.completeWhenReleased = nil
        pendingLoads.removeAll { $0 == ctx.containerID }
        let sandbox = Self.sandboxTokens(of: iframe)
        startFetch(ctx, url: url, navigationID: ctx.navigationID,
                   sandboxed: sandbox.map { !$0.contains("allow-same-origin") } ?? false,
                   allowsScripts: sandbox?.contains("allow-scripts") ?? true)
    }

    /// The URL of the document that holds `iframe`: a frame's own document when it is nested, else the top's.
    private func embedderURL(of iframe: HNode) -> URL? {
        var root: HNode = iframe
        while let parent = root.parent { root = parent }
        if let owner = contextByDocument[root.id] { return owner.url }
        if let page = pages[root.id] { return page.url }
        return topURL ?? topBaseURL
    }

    private func startFetch(_ ctx: NestedBrowsingContext, url: URL, navigationID: Int, sandboxed: Bool, allowsScripts: Bool) {
        if refusedByPolicy(url, ctx: ctx) {
            // A blocked load: no request; the frame keeps an empty about:blank document and completes as failed.
            ctx.loadFailed = true
            install(ctx, document: Self.makeBlankDocument(), url: URL(string: "about:blank")!, baseURL: topURL(of: ctx) ?? url,
                    sameOrigin: false, allowsScripts: false)
            complete(ctx, navigationID: navigationID)
            return
        }
        // The request's client is the embedder (Referer, Sec-Fetch-Site, Sec-Fetch-Dest: iframe).
        if let iframe = ctx.container, let client = embedderURL(of: iframe), ["http", "https"].contains(client.scheme ?? "") {
            BrowserRequestContext.noteFrameNavigation(to: url, client: client,
                policy: JeffJSReferrerPolicy(token: iframe.attributes["referrerpolicy"]).flatMap { $0 == .empty ? nil : $0 })
        }
        let epoch = self.epoch
        let fetcher = self.fetcher
        let userAgent = userAgent(of: ctx)
        Task { @MainActor [weak self, weak ctx] in
            let fetched = try? await fetcher.fetchWithFinalURL(url: url, userAgent: userAgent, acceptHTTPErrorResponse: true)
            let html = fetched?.html ?? ""
            var finalURL = fetched?.finalURL ?? url
            let doc = await Task.detached(priority: .userInitiated) { hparseDocument(html) }.value
            guard let self, let ctx, self.current(ctx, epoch), ctx.navigationID == navigationID else { return }
            // The document's URL keeps the navigation's fragment (Fetch keeps it across redirects; the request never
            // carries it): a third-party widget's frames read `#frame=checkbox&id=…` from location.hash.
            if finalURL.fragment == nil, let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedFragment,
               var parts = URLComponents(url: finalURL, resolvingAgainstBaseURL: false) {
                parts.percentEncodedFragment = fragment
                finalURL = parts.url ?? finalURL
            }
            ctx.loadFailed = fetched == nil
            let sameOrigin = fetched != nil && !sandboxed && Self.sameOrigin(finalURL, self.topURL(of: ctx))
            self.install(ctx, document: doc, url: finalURL, baseURL: finalURL,
                         sameOrigin: sameOrigin, allowsScripts: fetched != nil && allowsScripts)
            self.finishLoading(ctx, navigationID: navigationID)
        }
    }

    private func install(_ ctx: NestedBrowsingContext, document: HNode, url: URL, baseURL: URL,
                         sameOrigin: Bool, allowsScripts: Bool) {
        contextByDocument.removeValue(forKey: ctx.document.id)
        ctx.document = document
        ctx.url = url
        ctx.baseURL = baseURL
        ctx.isSameOrigin = sameOrigin
        ctx.allowsScripts = allowsScripts
        ctx.sheetsByURL = [:]
        contextByDocument[document.id] = ctx
        changed(ctx)
        hooks(of: ctx)?.documentInstalled?(ctx)
    }

    /// Stylesheets, then the document's own frames (HTML: both delay its `load`), then complete.
    private func finishLoading(_ ctx: NestedBrowsingContext, navigationID: Int) {
        let epoch = self.epoch
        let links = Self.stylesheetLinks(in: ctx.document, base: ctx.baseURL).filter { !refusedByPolicy($0, ctx: ctx) }
        let fetcher = self.fetcher
        let userAgent = userAgent(of: ctx)
        let document = ctx.document
        Task { @MainActor [weak self, weak ctx] in
            var sheets: [URL: CSSStyleSheet] = [:]
            if !links.isEmpty {
                await withTaskGroup(of: (URL, String?).self) { group in
                    for url in links {
                        group.addTask { (url, try? await fetcher.fetchStylesheet(url: url, userAgent: userAgent)) }
                    }
                    for await (url, text) in group {
                        if let text { sheets[url] = CSSParser.parse(text, sourceURL: url) }
                    }
                }
            }
            guard let self, let ctx, self.current(ctx, epoch), ctx.navigationID == navigationID else { return }
            if !sheets.isEmpty {
                ctx.sheetsByURL = sheets
                self.changed(ctx)
            }
            await self.waitForFrames(in: document, timeout: 5.0)
            guard self.current(ctx, epoch), ctx.navigationID == navigationID else { return }
            self.complete(ctx, navigationID: navigationID)
        }
    }

    private func complete(_ ctx: NestedBrowsingContext, navigationID: Int) {
        guard ctx.navigationID == navigationID else { return }
        if ctx.loadHolds > 0 { ctx.completeWhenReleased = navigationID; return }   // scripts still running
        ctx.isComplete = true
        hooks(of: ctx)?.documentCompleted?(ctx)   // the frame's own "the end": readyState complete, window `load`
        ctx.loadEventQueued = true
        pendingLoads.removeAll { $0 == ctx.containerID }
        pendingLoads.append(ctx.containerID)
        changed(ctx)
        if loadEventsEnabled(for: ctx) { deliverPendingLoads() }
    }

    private func deliverPendingLoads() {
        let ids = pendingLoads
        pendingLoads.removeAll()
        for id in ids {
            guard let ctx = contexts[id], ctx.loadEventQueued, let iframe = ctx.container else { continue }
            // A stream page whose embedder is still parsing keeps its loads queued (another page enabled its own).
            guard loadEventsEnabled(for: ctx) else { pendingLoads.append(id); continue }
            ctx.loadEventQueued = false
            // Only the top-level document runs scripts (see the file header).
            let hooks = hooks(of: ctx)
            if Self.isTopLevelContainer(iframe, store: self) { hooks?.fireLoadEvent?(iframe) }
            hooks?.containerLoadDelivered?(ctx)
        }
    }

    private func changed(_ ctx: NestedBrowsingContext) {
        ctx.generation += 1
        let list = observers[ctx.containerID] ?? []
        for observer in list { observer.value?.nestedBrowsingContextDidChange(ctx) }
        allObservers.removeAll { $0.value == nil }
        for observer in allObservers { observer.value?.nestedBrowsingContextDidChange(ctx) }
    }

    /// Observers of every context of every page (HydraDOM's frame painter: a frame that installs its
    /// document after the page's last DOM change must still trigger a rebuild). Kept across `reset`.
    private var allObservers: [WeakObserver] = []
    func observeAll(_ observer: NestedBrowsingContextObserver) {
        guard !allObservers.contains(where: { $0.value === observer }) else { return }
        allObservers.append(WeakObserver(value: observer))
    }

    // MARK: - Several stream pages at once (2026-12-26)
    //
    // The store was one top document's: each HydraDOM stream page's `reset` discarded the frames of every page open
    // before it and replaced `networkPolicy` and the engine hooks, so beside an `.all` page a `.none` page's
    // script-added iframe was requested (and in the other order the `.all` page's frame was refused). A stream page now
    // registers its top document (`registerPage`): its frames (frames of frames too) carry its id
    // (`NestedBrowsingContext.pageID`) and take that page's policy, top URL, user agent, frame-host hooks and
    // load-event gate; `unregisterPage` (the page's `close`) drops only its frames, and a frame whose page is gone
    // refuses every request. The browser's own document (the browser app's `reset`, HydraPage, bfcache) keeps the
    // store-wide state as before; its `reset` leaves the pages' frames alone.
    //   HYDRADOM_PER_PAGE_STORES_LEGACY=1   one page at a time: `reset` per stream page, last page wins (old)
    //   HYDRADOM_PER_PAGE_STORES_DEBUG=1    `[PerPageStores]` register / unregister / refusal lines

    nonisolated static let perPageLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_PER_PAGE_STORES_LEGACY"] == "1"
        if on { print("[PerPageStores] stream pages share one frame store and media transport, last page wins (HYDRADOM_PER_PAGE_STORES_LEGACY=1)") }
        return on
    }()
    nonisolated static let perPageDebug = ProcessInfo.processInfo.environment["HYDRADOM_PER_PAGE_STORES_DEBUG"] == "1"

    /// One registered stream page: what the store-wide fields are for the browser's document.
    final class PageEntry {
        let url: URL
        let userAgent: String
        let policy: ((URL) -> Bool)?
        var loadEventsEnabled = false
        var hooks = Hooks()
        init(url: URL, userAgent: String, policy: ((URL) -> Bool)?) {
            self.url = url
            self.userAgent = userAgent
            self.policy = policy
        }
    }

    /// The engine hooks of one top document (the store-wide properties for the browser's).
    struct Hooks {
        var fireLoadEvent: ((HNode) -> Void)?
        var documentInstalled: ((NestedBrowsingContext) -> Void)?
        var documentCompleted: ((NestedBrowsingContext) -> Void)?
        var containerLoadDelivered: ((NestedBrowsingContext) -> Void)?
        var viewportChanged: ((NestedBrowsingContext, CGSize) -> Void)?
    }

    private var pages: [UUID: PageEntry] = [:]
    /// Top documents of stream pages that closed: a late rescan of theirs starts no frame.
    private var closedPages: Set<UUID> = []

    /// A stream page's top document: its frames get their own state (`policy` nil = every URL).
    func registerPage(document: HNode, url: URL, userAgent: String, policy: ((URL) -> Bool)?) {
        pages[document.id] = PageEntry(url: url, userAgent: userAgent, policy: policy)
        if Self.perPageDebug { print("[PerPageStores] frames: page \(document.id.uuidString.prefix(6)) registered\(policy == nil ? "" : " (network policy)"), \(pages.count) page(s)") }
    }

    func isRegisteredPage(_ document: HNode) -> Bool { pages[document.id] != nil }

    /// The page closed: its frames (and their in-flight loads) go; other pages' frames stay.
    func unregisterPage(document: HNode) {
        guard pages.removeValue(forKey: document.id) != nil else { return }
        closedPages.insert(document.id)
        var dropped = 0
        for (id, ctx) in contexts where ctx.pageID == document.id {
            contexts.removeValue(forKey: id)
            contextByDocument.removeValue(forKey: ctx.document.id)
            observers.removeValue(forKey: id)
            pendingLoads.removeAll { $0 == id }
            ctx.navigationID += 1   // drops the results of a fetch still in flight
            dropped += 1
        }
        if Self.perPageDebug { print("[PerPageStores] frames: page \(document.id.uuidString.prefix(6)) closed, \(dropped) frame(s) dropped, \(pages.count) page(s) left") }
    }

    /// The frame host's hooks for `document`: the page's when it is a registered stream page, else the store-wide ones.
    func installHooks(document: HNode, _ hooks: Hooks) {
        if let page = pages[document.id] { page.hooks = hooks; return }
        fireLoadEvent = hooks.fireLoadEvent
        documentInstalled = hooks.documentInstalled
        documentCompleted = hooks.documentCompleted
        containerLoadDelivered = hooks.containerLoadDelivered
        if hooks.viewportChanged != nil { viewportChanged = hooks.viewportChanged }
    }

    /// A frame's document was laid out at a new size (the painter): its page's hook.
    func notifyViewportChanged(_ ctx: NestedBrowsingContext, _ size: CGSize) {
        hooks(of: ctx)?.viewportChanged?(ctx, size)
    }

    /// The hooks that serve `ctx`: its page's, the browser's, or none (its page closed).
    private func hooks(of ctx: NestedBrowsingContext) -> Hooks? {
        if let pageID = ctx.pageID { return pages[pageID]?.hooks }
        return Hooks(fireLoadEvent: fireLoadEvent, documentInstalled: documentInstalled, documentCompleted: documentCompleted,
                     containerLoadDelivered: containerLoadDelivered, viewportChanged: viewportChanged)
    }

    private func loadEventsEnabled(for ctx: NestedBrowsingContext) -> Bool {
        if let pageID = ctx.pageID { return pages[pageID]?.loadEventsEnabled ?? false }
        return loadEventsEnabled
    }

    private func topURL(of ctx: NestedBrowsingContext) -> URL? {
        if let pageID = ctx.pageID { return pages[pageID]?.url }
        return topURL ?? topBaseURL
    }

    private func userAgent(of ctx: NestedBrowsingContext) -> String {
        if let pageID = ctx.pageID, let page = pages[pageID] { return page.userAgent }
        return userAgent
    }

    /// A load started for `ctx` may still apply: a browser frame only within the same `reset` epoch (a stream page's
    /// frames are not reset by the browser; their page's `unregisterPage` bumps their navigation instead).
    private func current(_ ctx: NestedBrowsingContext, _ epoch: Int) -> Bool {
        ctx.pageID != nil || self.epoch == epoch
    }

    // MARK: - Helpers

    nonisolated static func sandboxTokens(of iframe: HNode) -> [String]? {
        guard let sandbox = iframe.attributes["sandbox"] else { return nil }
        return sandbox.lowercased().unicodeScalars.split { scalar in
            switch scalar.value {
            case 0x09, 0x0a, 0x0c, 0x0d, 0x20: return true
            default: return false
            }
        }.map { String($0) }
    }

    nonisolated static func makeBlankDocument() -> HNode {
        let doc = HNode.document()
        let html = HNode.element(tag: "html")
        html.appendChild(HNode.element(tag: "head"))
        html.appendChild(HNode.element(tag: "body"))
        doc.appendChild(html)
        return doc
    }

    /// The document node `node` is in, or nil when it is not in a document.
    nonisolated static func documentRoot(of node: HNode) -> HNode? {
        var current = node
        var steps = 0
        while let parent = current.parent, steps < 10_000 {
            current = parent
            steps += 1
        }
        return current.nodeType == .document ? current : nil
    }

    private static func isTopLevelContainer(_ iframe: HNode, store: NestedBrowsingContextStore) -> Bool {
        guard let root = documentRoot(of: iframe) else { return false }
        return store.contextByDocument[root.id] == nil
    }

    nonisolated static func iframes(in root: HNode) -> [HNode] {
        // Just's tree: its selector matcher walks the arena under one lock (light tree only; template contents are
        // not children there) instead of three locked reads and two arrays per node. Called on every DOM insertion
        // by the frame host's rescan. `HYDRADOM_JUSTTREE_IFRAME_SCAN_LEGACY=1` = the node-by-node walk below.
        if !iframeScanLegacy {
            if root.nodeType == .element { return root.tagName == "iframe" ? [root] : root.querySelectorAll("iframe") }
            return root.querySelectorAll("iframe")
        }
        var out: [HNode] = []
        var stack: [HNode] = [root]
        var visited = 0
        while let node = stack.popLast(), visited < 200_000 {
            visited += 1
            if node.nodeType == .element {
                if node.tagName == "iframe" { out.append(node); continue }
                if node.tagName == "template" { continue }
            }
            let kids = node.children
            for i in stride(from: kids.count - 1, through: 0, by: -1) { stack.append(kids[i]) }
        }
        return out
    }

    nonisolated static let iframeScanLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_IFRAME_SCAN_LEGACY"] == "1"
        HydraConsole.banner(on, "[JustTree] iframe scan: \(on ? "node walk (HYDRADOM_JUSTTREE_IFRAME_SCAN_LEGACY=1)" : "querySelectorAll")")
        return on
    }()

    nonisolated static func stylesheetURL(of link: HNode, base: URL) -> URL? {
        let rel = (link.attributes["rel"] ?? "").lowercased().split(whereSeparator: { $0.isWhitespace })
        guard rel.contains("stylesheet"), !rel.contains("alternate"), link.attributes["disabled"] == nil else { return nil }
        let href = (link.attributes["href"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !href.isEmpty else { return nil }
        return href.lowercased().hasPrefix("data:") ? URL(string: href) : URL(string: href, relativeTo: base)?.absoluteURL
    }

    private static func stylesheetLinks(in root: HNode, base: URL) -> [URL] {
        var out: [URL] = []
        var stack: [HNode] = [root]
        var visited = 0
        while let node = stack.popLast(), visited < 50_000 {
            visited += 1
            if node.nodeType == .element, node.tagName == "link", let url = stylesheetURL(of: node, base: base),
               !out.contains(url) {
                out.append(url)
            }
            let kids = node.children
            for i in stride(from: kids.count - 1, through: 0, by: -1) { stack.append(kids[i]) }
        }
        return out
    }

    /// HTML §7.1.3 same origin for a fetched document. WebKit on `file:` lets file documents reach each other, so two
    /// `file:` URLs are same-origin here.
    static func sameOrigin(_ a: URL, _ b: URL?) -> Bool {
        guard let b else { return false }
        let sa = (a.scheme ?? "").lowercased(), sb = (b.scheme ?? "").lowercased()
        guard sa == sb else { return false }
        if sa == "file" { return true }
        func port(_ u: URL, _ s: String) -> Int { u.port ?? (s == "https" ? 443 : s == "http" ? 80 : -1) }
        return (a.host ?? "").lowercased() == (b.host ?? "").lowercased() && port(a, sa) == port(b, sb)
    }
}
