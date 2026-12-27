// JustPageHost.swift — HOST-08 (JeffJS docs/JUST_PORT.md): a page's Just runtime, the part of ScriptEngine's init path
// that does not depend on ScriptEngine's own state. Compiled only with HYDRADOM_ENGINE_JUST.
//
// What it does, in JeffJS's boot order (ScriptEngine.initialize, JeffJS branch):
//   1. runtime + context: `JustRuntime(options:)` with `globalScope = .window` (the realm's global IS the Window, so
//      JeffJS's `<init>` `window` alias and the `__rnPageData` / `<poly:dynamic>` location / navigator / history /
//      screen / viewport polyfills are native: `JustContext.window` gets the values);
//   2. console routing: `consoleSink` → the host's console callback (level, message, category "js"), warn / error
//      prefixed with `[url:line:col] ` like JeffJSStdLib's caller location;
//   3. error reporter: `onError` (HTML "report an exception" for timers / tasks / microtasks) and unhandled promise
//      rejections (trusted page events, with an uncanceled notification reported to the console);
//   4. timers (`installTimers`), Web Storage (`configureWebStorage`), fetch (URLSession transport + a wake of the
//      host's thread on each answer), navigation (`JustNavigationHost` → the host's location callback);
//   5. the DOM: `attachDocument` of the app's DOMNode document through JustDOMAdapter (DOMNode is `JustHostNode`), script
//      DOM changes reported per node (`domMutationHook`) for the renderer's mutation batch;
//   6. NO JS polyfills: `JustPageHost.bootPlan` lists every JeffJS boot step and whether Just has it natively, does not
//      need it, or still misses it (the gap list `bootReport()` prints, with a live `typeof` probe of the globals).
// Lifecycle: `pump()` runs due tasks / timers / animation frames without blocking and re-arms itself through the
// host's `schedule` hook; `memoryWarning()` collects and sweeps DOM wrappers; `idleTick()` collects when worth it;
// `close()` tears the runtime down (timers, fetches, wrappers, host functions). The page loader dispatches the
// document's readiness events and the renderer sends trusted native input through `JustPageInput`.
//
// Threading: one thread. Every member must be called on the thread that made the host (the page thread in the app,
// the Lab worker in Just Lab); `schedule` must run its work on that thread too.

import Foundation
import Just
#if canImport(UIKit)
import UIKit
#endif

nonisolated final class JustPageHost: JustInteractionHost, JustComputedStyleHost, JustElementGeometryHost, JustLayoutObservationHost, JustMediaQueryHost, JustViewportHost, JustFrameScheduler, @unchecked Sendable {

    // MARK: Configuration

    struct Config {
        var document: HNode
        var url: URL
        var userAgent: String
        var pageStorage: HydraPageStorage?
        var viewportWidth: Double = 390
        var viewportHeight: Double = 844
        var mediaQueryWidth: Double?
        var devicePixelRatio: Double = 3
        /// `navigator.platform` / `maxTouchPoints` / `hardwareConcurrency`, `screen.*` (the app's DeviceProfile).
        var platform: String = "iPhone"
        var maxTouchPoints: Int = 5
        var hardwareConcurrency: Int = 4
        var screenWidth: Int = 0, screenHeight: Int = 0, availWidth: Int = 0, availHeight: Int = 0
        var languages: [String] = ["en-US"]
        var prefersDark = false
        var initiallyHidden = false
        /// Cell bytes before an out-of-memory termination (0 = none).
        var memoryLimit = 0
        /// Prefix warn / error with the calling frame `[url:line:col] ` (JeffJS's `setConsoleCallerLocation`).
        var consoleCallerLocation = true
        /// Which URLs the page may reach (fetch / XHR / sendBeacon / script and module loads); nil = every URL (the
        /// browser). With a policy, WebSockets and workers are off (`HydraStreamPage`: AI-written content gets no
        /// network unless the app allows it). `HYDRADOM_JUST_NETWORK_POLICY_LEGACY=1` = the policy is ignored.
        var networkPolicy: (@Sendable (URL) -> Bool)? = nil
        var effectiveNetworkPolicy: (@Sendable (URL) -> Bool)? {
            ProcessInfo.processInfo.environment["HYDRADOM_JUST_NETWORK_POLICY_LEGACY"] == "1" ? nil : networkPolicy
        }
    }

    struct Hooks {
        /// Console line: level ("log" / "info" / "warn" / "error" / "debug"), text, category ("js" / "system").
        var console: (_ level: String, _ message: String, _ category: String) -> Void
        /// A node a script changed (childList target, attribute owner, character data).
        var mutated: ((HNode) -> Void)? = nil
        /// A child-list / character-data / shadow-root change at this node (called before `mutated`); attribute
        /// changes do not call it (the stream restyles an attribute-only change by invalidation sets).
        var structuralMutation: ((HNode) -> Void)? = nil
        /// An attribute change at this node, with the attribute's name (called before `mutated`).
        var attributeMutation: ((HNode, String) -> Void)? = nil
        var imageMutation: ((JustDOMMutation) -> Void)? = nil
        /// A focused control changed its caret without changing its rendered value.
        var textSelectionChanged: ((HNode, UInt64) -> Void)? = nil
        /// A cross-document navigation the page asked for (url, kind: assign / replace / reload).
        var navigate: ((_ url: String, _ kind: String) -> Void)? = nil
        /// The document's URL / entry changed without a load (url, kind: push / replaceState / traverse): Just's
        /// `JustNavigationHost.sessionHistoryChanged` (history.pushState, fragment navigations, in-document back).
        var sessionHistory: ((_ url: String, _ kind: String) -> Void)? = nil
        /// `history.go(delta)` left this document's entries (Just's `traverseHistory`): the host's history traverses.
        var traverseHistory: ((_ delta: Int) -> Void)? = nil
        var computedStyle: ((_ nodeID: UUID, _ property: String) -> String?)? = nil
        var computedDeclarations: ((_ node: HNode, _ pseudo: String?) -> [(name: String, value: String)]?)? = nil
        /// Layout rects of a node for the DOM adapter (bounds / fragments).
        var layout: JustPageLayoutRead? = nil
        var observationBox: ((HNode) -> JustLayoutBox?)? = nil
        var clippedBounds: ((HNode, HNode?) -> JustLayoutRect?)? = nil
        var elementMetric: ((HNode, JustElementMetric) -> Double)? = nil
        var potentiallyScrollableBodyAxes: ((HNode) -> JustScrollableAxes)? = nil
        var offsetParent: ((HNode) -> HNode?)? = nil
        var revealElement: ((HNode, JustScrollAlignment, JustScrollAlignment, JustScrollBehavior) -> Void)? = nil
        var scrollElement: ((HNode, Double?, Double?, Bool, JustScrollBehavior) -> Void)? = nil
        var focus: ((_ node: HNode, _ focused: Bool) -> Void)? = nil
        var submit: ((_ form: HNode, _ submitter: HNode?, _ entries: [URLQueryItem]) -> Void)? = nil
        /// Runs `work` on the host's thread after `delayMs`; nil = the caller drives the loop (`runUntilIdle`).
        var schedule: (@Sendable (_ delayMs: Double, _ work: @escaping @Sendable () -> Void) -> Void)? = nil
        /// Checked at interrupt points: true ends the running script (page abort / watch budget).
        var interrupt: (() -> Bool)? = nil
        /// True when the host's published layout is current (no script change since it, nothing to lay out). With
        /// it, a frame's Resize / Intersection observations wait for the next published layout (at most
        /// `observerWaitMs`) instead of forcing one; nil = observe at every frame (layout reads flush as needed).
        var layoutCurrent: (() -> Bool)? = nil
    }

    // MARK: State

    let config: Config
    let blobURLs: JustPageBlobURLs
    private var hooks: Hooks
    private(set) var runtime: JustRuntime?
    private(set) var context: JustContext?
    /// Error lines reported so far (the boot harness prints them).
    private(set) var errors: [String] = []
    private(set) var scriptsRun = 0
    nonisolated(unsafe) lazy var input = JustPageInput(page: self)
    private var wakeAt: Double?
    private var frameAt: Double?
    /// When the next animation frame is due: the display's vsync (JustFrameCadence.swift, the browser's rAF rule).
    private lazy var cadence: JustFrameCadence = {
        let c = JustFrameCadence()
        c.onVsync = { [weak self] in self?.vsyncFrameDue() }
        return c
    }()
    private var frameFromLink = false
    /// Clock time the first frame found the layout stale with observations to run (`hooks.layoutCurrent`).
    private var observerStaleSince: Double?
    private var pageShowing = false
    private var pageUnloading = false
    private var mediaWidth: Double?
    private var reducedMotion = false
    var smoothElementScrolls: [UUID: UUID] = [:]
    private var pendingElementScrollEvents: [(node: HNode, moved: Bool, finished: Bool)] = []
    private var navigationBox: NavigationBox?
    /// The page's Web Storage host (frames of another origin key their own partition in it; HydraCrossOriginFrames).
    private(set) var webStorageHost: JustWebStorageHost?
    /// A recent tap / key (the media transport's audible-play rule): what a frame needs to move the top page.
    private(set) var userActivationIsRecent: () -> Bool = { false }
    private var canvasHost: JustPageCanvasHost?
    #if !os(watchOS)
    private var webGLHost: JustPageWebGLHost?
    #endif
    private(set) var frameHost: JustPageFrameHost?

    /// The realm a media element's node lives in: a frame realm for a frame document's `<video>` / `<audio>`, else
    /// the page's. The media host is shared with frame realms (`configureFrameRealm`), and its replies (connected,
    /// metadata, time, failure, a native play tap) looked only in the page realm, so a frame's video never heard back
    /// (an embed's player stayed white with its spinner). `HYDRADOM_JB_FRAME_MEDIA_LEGACY=1`: the page realm only (old).
    func mediaContext(for node: HNode) -> JustContext? {
        if !Self.frameMediaLegacy, let frame = frameHost?.context(owning: node) {
            if Self.frameMediaDebug { print("[JustMedia] frame realm media \(node.id.uuidString.prefix(6)) \(frame.window.url.prefix(70))") }
            return frame
        }
        return context
    }
    static let frameMediaDebug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_MEDIA_DEBUG"] == "1"
    static let frameMediaLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JB_FRAME_MEDIA_LEGACY"] == "1"
        if on { print("[JustMedia] HYDRADOM_JB_FRAME_MEDIA_LEGACY=1: frame media replies go to the page realm") }
        return on
    }()
    #if os(watchOS)
    private var mediaHost: AnyObject?   // no AVFoundation transport on the watch (JustPageMediaHost is phone-only)
    #else
    private var mediaHost: JustPageMediaHost?
    #endif
    private var webSocketTransport: JustURLSessionWebSocketHost?
    /// EventSource streams (JustPageEventSourceHost.swift; there was no host, so every stream failed at once).
    private var eventSourceTransport: JustPageEventSourceHost?
    private var workerHost: JustPageWorkerScriptHost?
    private var memoryObserver: NSObjectProtocol?
    private let t0 = CFAbsoluteTimeGetCurrent()

    var isOpen: Bool { runtime.map { !$0.isTornDown } ?? false }

    // MARK: Boot

    init(config: Config, hooks: Hooks) {
        self.config = config
        self.blobURLs = JustPageBlobURLs(documentURL: config.url)
        self.hooks = hooks
        boot()
    }

    private func boot() {
        // 1. Runtime + context: the global is the Window.
        var opts = JustOptions().applyingEnvironment(ProcessInfo.processInfo.environment)
        opts.globalScope = .window
        opts.userAgent = config.userAgent
        if config.memoryLimit > 0 { opts.memoryLimit = config.memoryLimit }
        let rt = JustRuntime(options: opts)
        runtime = rt
        // Page scripts run saved bytecode when there is one (JustScriptCodeCache.swift; nil when off).
        rt.scriptCodeCache = JustScriptCodeCacheStore.shared

        // 2. Console routing (every realm of the runtime).
        let caller = config.consoleCallerLocation
        rt.consoleSink = { [weak self] m in
            guard let self else { return }
            let level: String
            switch m.level {
            case .log: level = "log"
            case .info: level = "info"
            case .warning: level = "warn"
            case .error: level = "error"
            case .debug: level = "debug"
            }
            var text = m.text
            if caller, (m.level == .warning || m.level == .error), !m.url.isEmpty {
                text = "[\(m.url):\(m.line):\(m.column)] " + text
            }
            if let s = m.stack, !s.isEmpty { text += "\n" + s }
            self.hooks.console(level, text, "js")
        }

        let ctx = rt.newContext()
        context = ctx

        // 3. Error reporter.
        rt.onError = { [weak self] e in self?.report("Uncaught", e) }
        rt.installPromiseRejectionEvents { [weak self] text, diagnostic in
            guard let self else { return }
            let label: String
            switch diagnostic {
            case .unhandled: label = "Unhandled Promise Rejection"
            case .mutedScript: label = "Unhandled Promise Rejection (muted script)"
            case .unattributed: label = "Unhandled Promise Rejection (unattributed)"
            }
            let line = label + ": " + text
            self.errors.append(line)
            self.hooks.console("error", line, "js")
        }
        if let interrupt = hooks.interrupt { rt.interruptHook = interrupt }

        // 4. Window values, timers, storage, fetch, navigation.
        let w = ctx.window
        w.url = config.url.absoluteString
        w.computedStyle = self
        w.layout = self
        w.frameScheduler = self
        w.mediaQueries = self
        if hooks.scrollElement != nil { w.viewportHost = self }
        mediaWidth = config.mediaQueryWidth
        w.animationInterpolate = { property, from, to, t in
            CSSAnimationInterpolation.interpolate(property: property, from: from, to: to, t: t)
        }
        w.animationEasing = { name, t in
            if name == "linear" { return t }
            return CSSAnimationTimeline.ease(CSSValueParser().parseTimingFunction(name), t)
        }
        w.parseCSSTransform = CSSValueParser.independentTransform
        w.cssSupports = { first, value in
            if let value { return CSSParser.cssSupports(property: first, value: value) }
            return CSSParser.cssSupports(conditionText: first)
        }
        var nav = JustNavigatorProfile()
        nav.userAgent = config.userAgent
        nav.platform = config.platform
        nav.maxTouchPoints = Int32(config.maxTouchPoints)
        nav.hardwareConcurrency = UInt64(max(1, config.hardwareConcurrency))
        nav.languages = config.languages.isEmpty ? ["en-US"] : config.languages
        nav.standalone = false
        w.navigator = nav
        let vw = Int(config.viewportWidth.rounded()), vh = Int(config.viewportHeight.rounded())
        w.viewport = JustViewport(width: vw, height: vh, devicePixelRatio: config.devicePixelRatio)
        var screen = JustScreen(width: config.screenWidth > 0 ? config.screenWidth : vw,
                                height: config.screenHeight > 0 ? config.screenHeight : vh)
        if config.availWidth > 0 { screen.availWidth = config.availWidth }
        if config.availHeight > 0 { screen.availHeight = config.availHeight }
        w.screen = screen
        w.prefersDark = config.prefersDark
        if hooks.navigate != nil {
            let box = NavigationBox { [weak self] url, kind in
                guard let self else { return }
                // A same-origin frame's `top.location = …` reaches this window's host directly: its sandbox still
                // applies (engine `incumbentContext`; JustPageFrameHost.allowsTopNavigation).
                if let frameHost = self.frameHost, let ctx = self.context, let caller = ctx.incumbentContext, caller !== ctx,
                   !frameHost.allowsTopNavigation(from: caller, to: url) { return }
                self.hooks.navigate?(url, kind)
            }
            box.session = { [weak self] url, kind in self?.hooks.sessionHistory?(url, kind) }
            box.traverse = { [weak self] delta in self?.hooks.traverseHistory?(delta) }
            navigationBox = box   // the window holds its host weakly
            w.navigation = box
        }
        ctx.installTimers()
        ctx.resetTimeOrigin()
        ctx.baseURL = config.url.absoluteString
        ctx.blobURLHost = blobURLs
        if let scheme = config.url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            HydraWebStorage.install()
            let storage = config.pageStorage ?? HydraPageStorage()
            webStorageHost = storage.host
            ctx.configureWebStorage(url: config.url, host: storage.host)
            ctx.installStorageManager(for: config.url, estimate: storage.estimateStorage(origin:))
            if let databases = HydraPageStorage.databases {
                ctx.indexedDBHost = JustIndexedDBHost(backend: databases)
            }
        }
        let fetch = ctx.fetchSettings
        let policy = config.effectiveNetworkPolicy
        fetch.host = JustPageFetchHost(policy: policy, wake: { [weak self] in self?.wakeSoon() })
        fetch.documentURL = config.url.absoluteString
        fetch.userAgent = config.userAgent
        if let scheme = config.url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            fetch.cookieJar = JustPageCookieJar(HydraCookieJars.countingJar(for: config.url))
        }

        let sockets = JustURLSessionWebSocketHost(pageCookieJar: fetch.cookieJar, userAgent: config.userAgent) { [weak self] in
            self?.wakeSoon()
        }
        webSocketTransport = sockets
        if policy == nil { ctx.webSocketHost = sockets }
        if !JustPageEventSourceHost.legacy {
            let streams = JustPageEventSourceHost(userAgent: config.userAgent, cookieJar: fetch.cookieJar, policy: policy) { [weak self] in
                self?.wakeSoon()
            }
            eventSourceTransport = streams
            ctx.eventSourceHost = streams
        }

        let workers = JustPageWorkerScriptHost(documentURL: config.url, userAgent: config.userAgent,
                                               cookies: fetch.cookieJar, blobURLs: blobURLs,
                                               wake: { [weak self] in self?.wakeSoon() })
        workerHost = workers
        if policy == nil { ctx.workerHost = workers }

        // 5. The DOM.
        justSetDocumentURL(config.url, for: config.document, layout: frameAwareLayout(hooks.layout))
        // `document.referrer` = the navigation request's Referer (as the JeffJS path's `__rnDocReferrer`).
        ctx.window.referrer = BrowserRequestContext.navigationReferrer(for: config.url)
        ctx.attachDocument(config.document.host, readyState: .loading, visibility: config.initiallyHidden ? .hidden : .visible)
        ctx.interactionHost = self
        ctx.elementGeometryHost = self
        configureTextControls(ctx) { [weak self] node in self?.hooks.mutated?(node) }
        ctx.formCheckedDidChange = { [weak self] target, checked in
            guard let self, let node = hnode(host: target) else { return }
            let changed = FormControlState.shared.setState(node, "checked", checked ? "" : nil)
            FormControlState.shared.setDirty(node, "checked", true)
            if changed { self.hooks.mutated?(node) }
        }
        // CSSOM insertRule / adoptedStyleSheets → the renderer's sheet overrides (JustPageSheetHooks.swift).
        installSheetHooks(ctx) { [weak self] node in self?.hooks.mutated?(node) }
        // `:defined` follows customElements.define (JustPageCustomElements.swift).
        installCustomElementDefinedHook(ctx) { [weak self] node in self?.hooks.mutated?(node) }
        if hooks.mutated != nil {
            ctx.domMutationHook = { [weak self] m in
                guard let self, let node = hnode(host: m.target) else { return }
                self.hooks.imageMutation?(m)
                self.frameHost?.mutated(m, node: node)
                if m.kind != .attributes { self.hooks.structuralMutation?(node) }
                else if let name = m.attributeName { self.hooks.attributeMutation?(node, name) }
                self.hooks.mutated?(node)
                if self.mediaHost != nil, m.kind == .childList,
                   case let host = node.host,
                   let media = self.context?.mediaElement(for: host),
                   hnode(host: host.justOwnerDocument) == self.config.document {
                    // The live tree's host object is transient and held weakly by the media element (JustPageMediaHost.useMedia).
                    withExtendedLifetime(host) { media.noteConnected() }
                    self.wakeSoon()
                }
            }
        }

        // Lifecycle: memory warnings collect on the host's thread.
        #if canImport(UIKit) && !os(watchOS)
        if let schedule = hooks.schedule {
            memoryObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                schedule(0) { [weak self] in self?.memoryWarning() }
            }
        }
        #endif
        // Safari surface gaps that Just lacks (JustPageCompat.swift; HYDRADOM_JUST_PAGE_COMPAT_LEGACY=1 = none).
        if let line = installPageCompat(ctx) { hooks.console(line.level, line.text, "system") }
        // Web APIs Safari has and Just lacked (JustPageWebAPIs.swift; HYDRADOM_JUST_WEB_APIS_LEGACY=1 = none).
        if let line = installPageWebAPIs(ctx) { hooks.console(line.level, line.text, "system") }
        // Debugging: `HYDRADOM_JUST_INJECT_JS=<file>` runs that script in every page realm before any page script.
        if let path = ProcessInfo.processInfo.environment["HYDRADOM_JUST_INJECT_JS"], !path.isEmpty,
           let src = try? String(contentsOfFile: path, encoding: .utf8) {
            let v = ctx.eval(source: src, filename: "<rn-inject>")
            if v.isException || ctx.hasException {
                let e = ctx.takeException()
                hooks.console("warn", "[Just] inject threw: " + describe(e), "system")
                ctx.release(e)
            } else { ctx.release(v) }
        }
        hooks.console("info", "[Just] runtime ready (window realm, \(Self.bootPlan.filter { $0.just == .native }.count) native boot steps)", "system")
    }

    /// A frame's script or link navigates the top page (the frame host checked the sandbox and the user activation).
    func navigateTop(_ url: String, kind: String) { hooks.navigate?(url, kind) }

    /// What a frame's realm shares with the page (canvas, media) and the parts that belong to its own document
    /// (workers load as `url`'s origin). The browser's `configureFrameRealm` (2026-12-23), without script fonts.
    func configureFrameRealm(_ child: JustContext, url: URL, document: HNode? = nil, base: URL? = nil) -> JustPageWorkerScriptHost {
        child.canvasHost = canvasHost
        child.canvasSerializationWake = { [weak self] in self?.wakeSoon() }
        if let document {
            // Script fonts in the frame: resolved against the frame document's base (the browser's configureFrameRealm).
            let fallback = base ?? url
            installScriptFonts(in: child, url: url) { DocumentBaseURL.of(document, fallback: fallback) }
        }
        #if !os(watchOS)
        child.mediaHost = mediaHost
        #endif
        let workers = JustPageWorkerScriptHost(documentURL: url, userAgent: config.userAgent,
                                               cookies: child.fetchSettings.cookieJar, blobURLs: blobURLs,
                                               wake: { [weak self] in self?.wakeSoon() })
        if config.effectiveNetworkPolicy == nil { child.workerHost = workers }
        return workers
    }

    /// Media queries in a frame's realm: its own viewport, the page's preferences.
    func matches(media: String, in w: JustHostWindow) -> Bool {
        let vp = w.viewport
        return PageRules.matchMedia(media, width: Double(vp.innerWidth), height: Double(vp.innerHeight),
                                    dpr: vp.devicePixelRatio, dark: w.prefersDark, reducedMotion: reducedMotion)
    }

    func installFrameHost(_ host: JustPageFrameHost) {
        guard let context, isOpen else { return }
        frameHost = host
        context.frameHost = host
        host.start()
    }

    /// Connects canvas bindings to the renderer before running any page scripts.
    func installCanvasHost(abortToken: AbortToken) {
        guard let context, isOpen else { return }
        let host = JustPageCanvasHost(abortToken: abortToken)
        canvasHost = host
        context.canvasHost = host
        context.canvasSerializationWake = { [weak self] in self?.wakeSoon() }
        #if !os(watchOS)
        let webGL = JustPageWebGLHost(token: abortToken)
        if webGL.install(in: context) {
            webGLHost = webGL
            context.canvasWebGLHost = webGL
        }
        #endif
    }

    /// `new FontFace(...)` / `document.fonts.add` in `ctx` (the page or a frame realm): the face loads through
    /// `WebFontRegistry.loadScriptFace` and is used for text once added (the browser's `installScriptFonts`, 5fcd575).
    func installScriptFonts(in ctx: JustContext, url: URL, base: @escaping () -> URL?) {
        guard !JustPageFonts.scriptLegacy else { return }
        let schedule = hooks.schedule, tasks = ctx.owner.taskPort
        ctx.scriptFontHost = JustPageFonts.scriptHost(pageURL: url, baseURL: { base() ?? url }, blobURLs: blobURLs,
                                                      allowing: config.effectiveNetworkPolicy) { [weak self] work in
            guard let schedule else { tasks.post { _ in work() }; return }
            schedule(0) {
                guard let self, self.isOpen else { return }
                work()
                self.finishHostTask()
            }
        }
    }

    func installFontHost(abortToken: AbortToken) {
        guard let ctx = context else { return }
        installScriptFonts(in: ctx, url: config.url) { [weak self] in
            guard let self else { return nil }
            return DocumentBaseURL.of(self.config.document, fallback: self.config.url)
        }
        let tasks = ctx.owner.taskPort
        ctx.fontFaceHost = JustFontHost(faces: { font, _ in
            JustPageFonts.faces(matching: font)
        }, load: { [weak self] ids, complete in
            guard let self else { return }
            let url = self.config.url
            let base = DocumentBaseURL.of(self.config.document, fallback: url)
            let schedule = self.hooks.schedule
            let allowing = self.config.effectiveNetworkPolicy   // a HydraDOM page's policy (nil = every URL)
            nonisolated(unsafe) let finish = complete
            Task { @MainActor [weak self] in
                guard let result = await JustPageFonts.load(ids, pageURL: url, baseURL: base, abortToken: abortToken,
                                                            allowing: allowing) else { return }
                if let schedule {
                    schedule(0) { [weak self] in
                        guard let self, self.isOpen else { return }
                        finish(result)
                        self.finishHostTask()
                    }
                } else {
                    tasks.post { _ in finish(result) }
                }
            }
        })
    }

    /// Installs the renderer's transport before any parser script can use a media element.
    func installMediaTransport(abortToken: AbortToken, mayPlayAudibly: @escaping () -> Bool) {
        userActivationIsRecent = mayPlayAudibly
        #if !os(watchOS)
        guard let runtime, let context, isOpen else { return }
        let host = JustPageMediaHost(page: self, port: runtime.taskPort, mayPlayAudibly: mayPlayAudibly)
        mediaHost = host
        context.mediaHost = host
        let document = config.document
        let baseURL = config.url
        HostHop.mainSync(abortToken, fallback: ()) {
            MediaElementCenter.shared.installPlaybackTransport(host, document: document, baseURL: baseURL)
        }
        #endif
    }

    // MARK: Scripts

    /// Runs a classic script (or a module when `module`), then a microtask checkpoint. False when it threw.
    @discardableResult
    func evaluate(_ source: String, filename: String, module: Bool = false) -> Bool {
        guard let ctx = context, isOpen else { return false }
        scriptsRun += 1
        let v = ctx.eval(source: source, filename: filename, kind: module ? .module : .global)
        var ok = true
        if v.isException || ctx.hasException {
            ok = false
            let e = ctx.takeException()
            report(filename, e)
            ctx.release(e)
        } else {
            ctx.release(v)
        }
        checkpoint()
        rearm()
        return ok
    }

    /// The text a console line shows for an exception: `name: message` and the stack.
    func describe(_ e: JustValue) -> String {
        guard let ctx = context else { return "exception" }
        var text = ctx.errorText(e) ?? "exception"
        if e.isObject {
            let s = ctx.get(e, "stack")
            if ctx.hasException { ctx.release(ctx.takeException()) }
            if let st = ctx.string(of: s), !st.isEmpty { text += "\n" + st }
            ctx.release(s)
        }
        return text
    }

    private func report(_ label: String, _ e: JustValue) {
        let line = "[Just] \(label): \(describe(e))"
        errors.append(line)
        hooks.console("error", line, "js")
    }

    /// Processes the microtasks and schedules any remaining promise rejection notifications.
    private func checkpoint() {
        guard let rt = runtime, let ctx = context, isOpen else { return }
        rt.drainMicrotasks()
        if ctx.hasException {
            let e = ctx.takeException()
            report("microtask", e)
            ctx.release(e)
        }
    }

    // MARK: Event loop

    /// Non-blocking: runs the tasks and timers that are due (bounded slice), a frame's animation callbacks when
    /// one is waiting, then re-arms through `schedule`. No-op while a script runs or after `close()`.
    func pump(sliceMs: Double = 8) {
        guard let rt = runtime, let ctx = context, isOpen, rt.isIdle else { return }
        let end = rt.clock.now + sliceMs
        while rt.clock.now < end, rt.tick() {
            if ctx.hasException { let e = ctx.takeException(); report("task", e); ctx.release(e) }
        }
        if let due = frameAt, rt.clock.now >= due { runFrame(ctx) }
        rearm()
    }

    /// Blocking (harness / Lab): runs the loop until nothing is pending or `budgetMs` passed; frames every ~16 ms.
    /// Returns the turns that ran something.
    @discardableResult
    func runUntilIdle(budgetMs: Double) -> Int {
        guard let rt = runtime, let ctx = context, isOpen else { return 0 }
        let deadline = rt.clock.now + budgetMs
        var turns = 0
        while isOpen, rt.clock.now < deadline {
            if let due = frameAt, rt.clock.now >= due { runFrame(ctx) }
            if frameAt == nil && rt.pendingTimerCount == 0 && rt.pendingTaskCount == 0 {
                break
            }
            turns += rt.runLoop(until: .deadline(min(deadline, rt.clock.now + 16)))
            if ctx.hasException { let e = ctx.takeException(); report("event loop", e); ctx.release(e) }
        }
        return turns
    }

    private func rearm() {
        guard let schedule = hooks.schedule, let rt = runtime, isOpen else { return }
        let now = rt.clock.now
        var target: Double?
        if rt.pendingTaskCount > 0 { target = now }
        if let next = rt.nextTimerDeadline { target = min(target ?? .infinity, max(now, next)) }
        if let frameAt { target = min(target ?? .infinity, frameAt) }
        guard let t = target else { return }
        if let armed = wakeAt, armed <= t { return }   // an earlier wake is already queued
        wakeAt = t
        schedule(max(0, t - now)) { [weak self] in
            guard let self else { return }
            guard self.wakeAt == t else { return }
            self.wakeAt = nil
            self.pump()
        }
    }

    func scheduleAnimationFrame() {
        guard frameAt == nil, let rt = runtime, isOpen, context?.documentVisibility == .visible, !pageUnloading else { return }
        // The first vsync after the request (a display link on this thread's run loop when the host pumps through
        // `schedule`), else the 60 Hz grid; `HYDRADOM_JUST_RAF_VSYNC_LEGACY=1` = request + 16 ms.
        if hooks.schedule != nil, cadence.requestVsync() { return }
        frameAt = cadence.gridDue(now: rt.clock.now)
        frameFromLink = false
        rearm()
    }

    /// The display link ticked with a frame wanted: the frame is due now.
    private func vsyncFrameDue() {
        guard let rt = runtime, isOpen, !pageUnloading else { return }
        if frameAt == nil || frameAt! > rt.clock.now { frameAt = rt.clock.now }
        frameFromLink = true
        rearm()
    }

    func layoutDidChange() {
        if context?.hasLayoutObservers == true || frameHost?.hasLayoutObservers == true { scheduleAnimationFrame() }
    }

    private func runFrame(_ ctx: JustContext) {
        if let due = frameAt, let rt = runtime { cadence.frameRan(due: due, now: rt.clock.now, viaLink: frameFromLink) }
        frameAt = nil
        if ctx.hasPendingAnimationFrame {
            ctx.runAnimationFrame(timestamp: (CFAbsoluteTimeGetCurrent() - t0) * 1000)
            checkpoint()
        }
        if observationsWaitForLayout(ctx) {
            frameHost?.runAnimationFrames()
            return
        }
        let observations = ctx.runLayoutObservations()
        if observations.resizeCallbacks > 0 || observations.intersectionEntries > 0 { checkpoint() }
        frameHost?.runAnimationFrames()
    }

    /// Observers fix (Just a documentation site load, 2026-12-24): Resize / Intersection Observer §3 observe in "update
    /// the rendering", after that frame's layout; the browser's layout there is incremental and cheap. Here every
    /// observation read of a stale layout forced a full one (`geometryFlush`): a documentation site's table-of-contents
    /// observer on Just (14k elements, ~2 s per full layout) forced one per frame and held the page thread. The frame
    /// now waits for the host's next published layout (`layoutDidChange` asks for a frame), as the JeffJS observer
    /// polyfill does (`observerReadsWithoutFlush` / `firstWaitMs`); after `observerWaitMs` with no current layout it
    /// observes the last published one (the host's observation reads never flush while this is on; the next publish
    /// observes again). A background pass on a 14k-element page can take seconds, and a forced flush joins it.
    /// `HYDRADOM_JUST_OBSERVER_WAIT_LEGACY=1` = observe at every frame; `HYDRADOM_JUST_OBSERVER_WAIT_DEBUG=1` prints
    /// `[JustObserverWait]`.
    private func observationsWaitForLayout(_ ctx: JustContext) -> Bool {
        guard !Self.observerWaitLegacy, let current = hooks.layoutCurrent, let rt = runtime, ctx.hasLayoutObservers else {
            observerStaleSince = nil
            return false
        }
        let now = rt.clock.now
        if current() {
            if Self.observerWaitDebug, let since = observerStaleSince {
                print(String(format: "[JustObserverWait] observed after a published layout, waited %.0f ms", now - since))
            }
            observerStaleSince = nil
            return false
        }
        let since = observerStaleSince ?? now
        if now - since >= Self.observerWaitMs {
            if Self.observerWaitDebug { print(String(format: "[JustObserverWait] no layout in %.0f ms: observing the last published one", now - since)) }
            observerStaleSince = nil
            return false
        }
        observerStaleSince = since
        // A published layout calls `layoutDidChange`; this re-check covers a layout that never comes.
        if frameAt == nil { frameAt = now + 50 }
        return true
    }
    nonisolated static let observerWaitLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_OBSERVER_WAIT_LEGACY"] == "1"
    nonisolated static let observerWaitDebug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_OBSERVER_WAIT_DEBUG"] == "1"
    nonisolated static let observerWaitMs: Double = Double(ProcessInfo.processInfo.environment["HYDRADOM_JUST_OBSERVER_WAIT_MS"] ?? "") ?? 1000

    func layoutBox(of element: JustHostNode) -> JustLayoutBox? {
        guard let node = hnode(host: element) else { return nil }
        if let frame = frameHost?.geometry(for: node) { return frame.read { $0.justObservationBox(node) } }
        return hooks.observationBox?(node)
    }

    func intersectionRect(of target: JustHostNode, root: JustHostNode?) -> JustLayoutRect? {
        guard let node = hnode(host: target) else { return nil }
        if let frame = frameHost?.geometry(for: node) { return frame.read { $0.justClippedBounds(node, root: hnode(host: root)) } }
        return hooks.clippedBounds?(node, hnode(host: root))
    }

    /// getBoundingClientRect / getClientRects: Just's tree has one layout reader for all its documents, so a frame
    /// document's nodes are answered from the frame's own layout (HydraFrameGeometry; the browser gives each frame
    /// document its own reader, 76226cb). `HYDRADOM_JB_FRAME_GEOMETRY_LEGACY=1`: the page's reader only (frame nodes 0x0).
    private func frameAwareLayout(_ page: JustPageLayoutRead?) -> JustPageLayoutRead? {
        guard let page, !HydraFrameGeometry.legacy else { return page }
        return { [weak self] node, query in
            if let frame = self?.frameHost?.geometry(for: node) {
                let rects = frame.read { geometry -> [CGRect] in
                    switch query {
                    case .bounds: return geometry.boundingClientRectIfPresent(node).map { [$0] } ?? []
                    case .fragments: return geometry.clientRects(node)
                    }
                }
                HydraFrameGeometry.log("rect <\(node.tagName ?? "#")> \(rects.first.map { "\($0)" } ?? "none")")
                return rects
            }
            return page(node, query)
        }
    }

    func matches(media: String) -> Bool {
        guard let w = context?.window else { return false }
        let vp = w.viewport
        return PageRules.matchMedia(media, width: mediaWidth ?? Double(vp.innerWidth),
                                               height: Double(vp.innerHeight), dpr: vp.devicePixelRatio,
                                               dark: w.prefersDark, reducedMotion: reducedMotion)
    }

    func updateViewport(width: Int, height: Int) {
        guard let ctx = context, isOpen else { return }
        let w = ctx.window
        guard w.viewport.innerWidth != width || w.viewport.innerHeight != height else { return }
        w.viewport.innerWidth = width
        w.viewport.outerWidth = width
        w.viewport.innerHeight = height
        w.viewport.outerHeight = height
        mediaWidth = Double(width)
        ctx.reportMediaQueryChanges()
        fire("resize")
        if ctx.reportVisualViewportChanges() { finishHostTask() }
        layoutDidChange()
    }

    func setMediaPreferences(dark: Bool? = nil, reduceMotion: Bool? = nil) {
        guard let ctx = context, isOpen else { return }
        if let dark { ctx.window.prefersDark = dark }
        if let reduceMotion { reducedMotion = reduceMotion }
        ctx.reportMediaQueryChanges()
        finishHostTask()
    }

    func scroll(toX x: Double, y: Double, behavior: JustScrollBehavior) {
        guard let root = config.document.children.first(where: { $0.tagName == "html" }) else { return }
        hooks.scrollElement?(root, x, y, false, behavior)
    }

    /// Any thread: a host answer (fetch) was posted; pump on the host's thread.
    func wakeSoon() {
        hooks.schedule?(0) { [weak self] in self?.pump() }
    }

    // MARK: Trusted native events and activation

    /// One host task can fire several events (for example, the compatibility sequence for one tap).
    func finishHostTask() {
        checkpoint()
        rearm()
    }

    func showPageAfterLoad() {
        guard let context, isOpen, !pageShowing, !pageUnloading else { return }
        pageShowing = true
        dispatchLifecycle("pageshow", in: context)
    }

    func showFrameAfterLoad(_ context: JustContext) {
        guard isOpen, !pageUnloading else { return }
        dispatchLifecycle("pageshow", in: context)
    }

    func changePageVisibility(_ state: JustDocumentVisibility) {
        guard let context, isOpen, !pageUnloading else { return }
        if state == .hidden { frameAt = nil; cadence.cancel() }
        if context.setDocumentVisibility(state) { finishHostTask() }
        for frame in frameHost?.lifecycleFrames() ?? [] {
            guard frameHost?.isLifecycleFrameActive(frame) == true else { continue }
            if frame.context.setDocumentVisibility(state) { finishHostTask() }
        }
        if state == .visible { scheduleAnimationFrame() }
    }

    /// The app's navigation owns teardown. A JS handler can report cancellation
    /// through its event, and navigation continues under the host's existing policy.
    func unloadPage(deadline: Double) -> (start: CFAbsoluteTime, end: CFAbsoluteTime)? {
        guard let context, isOpen, !pageUnloading else { return nil }
        pageUnloading = true
        frameAt = nil
        cadence.cancel()
        let frames = frameHost?.lifecycleFrames() ?? []
        return withLifecycleDeadline(deadline) { canDispatch in
            if canDispatch() { dispatchLifecycle("beforeunload", in: context) }
            for frame in frames {
                if canDispatch(), frameHost?.isLifecycleFrameActive(frame) == true {
                    dispatchLifecycle("beforeunload", in: frame.context)
                }
            }
            let timing = pageShowing ? hideAndUnload(context, canDispatch: canDispatch) : nil
            pageShowing = false
            for frame in frames where frame.showing {
                if frameHost?.isLifecycleFrameActive(frame) == true {
                    _ = hideAndUnload(frame.context, canDispatch: canDispatch)
                }
            }
            return timing
        }
    }

    func unloadFrame(_ context: JustContext, showing: Bool, navigating: Bool) {
        guard isOpen, !pageUnloading, PageRules.pageLifecycleEnabled else { return }
        withLifecycleDeadline(ProcessInfo.processInfo.systemUptime + PageRules.unloadBudget) { canDispatch in
            if navigating, canDispatch() { dispatchLifecycle("beforeunload", in: context) }
            if showing { _ = hideAndUnload(context, canDispatch: canDispatch) }
        }
    }

    private func withLifecycleDeadline<T>(_ deadline: Double, _ run: (() -> Bool) -> T) -> T {
        let runtime = self.runtime
        let previous = runtime?.interruptHook
        var eventDeadline = deadline
        runtime?.interruptHook = { (previous?() ?? false) || ProcessInfo.processInfo.systemUptime >= eventDeadline }
        defer { runtime?.interruptHook = previous }
        return run {
            let now = ProcessInfo.processInfo.systemUptime
            guard now < deadline, previous?() != true else { return false }
            eventDeadline = min(deadline, now + PageRules.unloadEventFloor)
            return true
        }
    }

    private func hideAndUnload(_ context: JustContext, canDispatch: () -> Bool)
        -> (start: CFAbsoluteTime, end: CFAbsoluteTime)? {
        if canDispatch() { dispatchLifecycle("pagehide", in: context) }
        if context.setDocumentVisibility(.hidden, notify: canDispatch()) { finishLifecycleDispatch(in: context) }
        guard canDispatch() else { return nil }
        let start = CFAbsoluteTimeGetCurrent()
        dispatchLifecycle("unload", in: context)
        return (start, CFAbsoluteTimeGetCurrent())
    }

    private func dispatchLifecycle(_ name: String, in context: JustContext) {
        let event: JustHostEvent
        switch name {
        case "pageshow", "pagehide": event = JustHostEvent(.pageTransition, name, bubbles: true, cancelable: true)
        case "beforeunload": event = JustHostEvent(.beforeUnload, name, cancelable: true)
        default: event = JustHostEvent(.event, name)
        }
        context.dispatchHostEvent(event, legacyTargetOverride: true)
        finishLifecycleDispatch(in: context)
    }

    private func finishLifecycleDispatch(in context: JustContext) {
        if context.hasException {
            let exception = context.takeException()
            context.release(exception)
        }
        if context.owner.isIdle { finishHostTask() }
    }

    func dispatchStyleEvent(_ kind: JustHostEvent.Kind, type: String, name: String, elapsed: Double, at node: HNode) {
        var event = JustHostEvent(kind, type, bubbles: true)
        event.cssName = name
        event.elapsedTime = elapsed.isFinite ? elapsed : 0
        dispatch(event, at: node)
        finishHostTask()
    }

    @discardableResult
    func dispatch(_ event: JustHostEvent, at node: HNode? = nil, relatedTarget: HNode? = nil,
                  legacyTargetOverride: Bool = false) -> Bool {
        guard let context, isOpen else { return false }
        let dispatchContext: JustContext
        if let node, let frameHost {
            guard let owner = frameHost.contextOwning(node) else { return false }
            dispatchContext = owner
        } else {
            dispatchContext = context
        }
        let related = relatedTarget.flatMap { related in
            frameHost == nil || frameHost?.contextOwning(related) === dispatchContext ? related : nil
        }
        let allowed = dispatchContext.dispatchHostEvent(event, target: node?.host, relatedTarget: related?.host,
                                                        legacyTargetOverride: legacyTargetOverride) ?? false
        if dispatchContext.hasException {
            let exception = dispatchContext.takeException()
            report(event.type, exception)
            dispatchContext.release(exception)
        }
        return allowed
    }

    @discardableResult
    func fire(_ type: String, at node: HNode? = nil, bubbles: Bool = false, cancelable: Bool = false,
              legacyTargetOverride: Bool = false) -> Bool {
        let allowed = dispatch(JustHostEvent(.event, type, bubbles: bubbles, cancelable: cancelable),
                               at: node, legacyTargetOverride: legacyTargetOverride)
        finishHostTask()
        return allowed
    }

    func setReadiness(_ state: JustDocumentReadyState) {
        guard let context, isOpen else { return }
        context.setDocumentReadyState(state)
        finishHostTask()
    }

    func justComputedStyle(_ element: JustHostNode, _ property: String) -> String? {
        guard let node = hnode(host: element) else { return nil }
        if let frame = frameHost?.geometry(for: node) {
            return frame.read { geometry -> String? in
                guard let style = geometry.snapshot.styles[node.id] else { return nil }
                return style.cssValue(for: property)
                    ?? (property == "transform" ? style.computedTransformCSS(borderBox: geometry.snapshot.rects[node.id]?.size ?? .zero) : nil)
            }
        }
        return hooks.computedStyle?(node.id, property)
    }

    func computedStyle(of element: JustHostNode, pseudoElement: String?) -> [(name: String, value: String)]? {
        guard let node = hnode(host: element) else { return nil }
        #if canImport(UIKit) && !os(watchOS)
        if let frameHost, let frame = frameHost.geometry(for: node) {
            let abort = frameHost.abortToken
            // A frame's element: the serializer over the frame's layout, on main as the page's hook does.
            nonisolated(unsafe) let snapshot = frame.read { $0.snapshot }
            let p = pseudoElement ?? ""
            let out: [(name: String, value: String)]? = HostHop.mainSync(abort, fallback: nil) {
                HydraStreamGeometry.declarations(node: node, pseudo: p, snapshot: snapshot)
            }
            HydraFrameGeometry.log("getComputedStyle <\(node.tagName ?? "#")> \(out?.count ?? 0) declarations")
            return out
        }
        #endif
        return hooks.computedDeclarations?(node, pseudoElement)
    }

    func metric(_ metric: JustElementMetric, of node: any JustHostNode) -> Double {
        guard let node = hnode(host: node) else { return 0 }
        if let frame = frameHost?.geometry(for: node) {
            let value = frame.read { $0.justMetric(node, metric) }
            HydraFrameGeometry.log("\(metric) <\(node.tagName ?? "#")> = \(value)")
            return value
        }
        return hooks.elementMetric?(node, metric) ?? 0
    }

    func potentiallyScrollableBodyAxes(_ body: any JustHostNode) -> JustScrollableAxes {
        guard let body = hnode(host: body) else { return [] }
        if let frame = frameHost?.geometry(for: body) { return frame.read { $0.justPotentiallyScrollableBodyAxes(body) } }
        return hooks.potentiallyScrollableBodyAxes?(body) ?? []
    }

    func offsetParent(of node: any JustHostNode) -> (any JustHostNode)? {
        guard let node = hnode(host: node) else { return nil }
        if let frame = frameHost?.geometry(for: node) { return frame.read { $0.offsetParent(node) }?.host }
        return hooks.offsetParent?(node)?.host
    }

    func scrollIntoView(_ element: any JustHostNode, block: JustScrollAlignment, inline: JustScrollAlignment, behavior: JustScrollBehavior) {
        guard let node = hnode(host: element) else { return }
        hooks.revealElement?(node, block, inline, behavior)
    }

    func scroll(_ node: any JustHostNode, left: Double?, top: Double?, relative: Bool, behavior: JustScrollBehavior) {
        guard let node = hnode(host: node) else { return }
        hooks.scrollElement?(node, left, top, relative, behavior)
    }

    /// Queue native scroll events after the running script and coalesce changes per frame.
    func queueElementScrollEvents(at node: HNode, moved: Bool, finished: Bool) {
        if moved { layoutDidChange() }
        guard let schedule = hooks.schedule else { return }
        if let index = pendingElementScrollEvents.firstIndex(where: { $0.node == node }) {
            pendingElementScrollEvents[index].moved = pendingElementScrollEvents[index].moved || moved
            pendingElementScrollEvents[index].finished = pendingElementScrollEvents[index].finished || finished
            return
        }
        pendingElementScrollEvents.append((node, moved, finished))
        guard pendingElementScrollEvents.count == 1 else { return }
        schedule(16) { [weak self] in
            guard let self, self.isOpen else { return }
            let events = self.pendingElementScrollEvents
            self.pendingElementScrollEvents.removeAll(keepingCapacity: true)
            for entry in events {
                let bubbles = entry.node == self.config.document
                if entry.moved { self.dispatch(JustHostEvent(.event, "scroll", bubbles: bubbles), at: entry.node) }
                if entry.finished { self.dispatch(JustHostEvent(.event, "scrollend", bubbles: bubbles), at: entry.node) }
            }
            self.finishHostTask()
        }
    }

    func justFocusChanged(to new: JustHostNode?, from old: JustHostNode?) {
        if let old = hnode(host: old) {
            input.endEdit(old)
            hooks.focus?(old, false)
        }
        if let new = hnode(host: new) {
            if let context = textControlContext(for: new) {
                if let selection = context.formTextSelectionForNativeEditor(new.host) {
                    mirrorTextSelection(new, selection, value: context.formControlValue(new.host))
                } else {
                    FormControlState.shared.clearTextSelection(for: new)
                }
            }
            hooks.focus?(new, true)
        }
    }

    func justActivate(_ element: JustHostNode, _ kind: JustActivationKind) -> Bool {
        guard let node = hnode(host: element) else { return false }
        switch kind {
        case .hyperlink:
            guard let href = node.attributes["href"],
                  let url = URL(string: href, relativeTo: DocumentBaseURL.of(node, fallback: config.url))?.absoluteURL
            else { return false }
            if url.scheme?.lowercased() == "javascript" {
                let raw = String(href.dropFirst("javascript:".count))
                evaluate(raw.removingPercentEncoding ?? raw, filename: config.url.absoluteString)
            } else if !input.captureLink(url.absoluteString, target: node.attributes["target"] ?? "") {
                hooks.navigate?(url.absoluteString, "link")
            }
            return true
        case .submit, .reset:
            return false
        }
    }

    func justSubmitForm(_ form: JustHostNode, submitter: JustHostNode?, entries: [JustFormSubmissionEntry]) -> Bool {
        guard isOpen, let form = hnode(host: form), let submit = hooks.submit else { return false }
        submit(form, hnode(host: submitter), entries.map { URLQueryItem(name: $0.name, value: $0.value) })
        return true
    }

    @discardableResult
    private func mirrorTextSelection(_ node: HNode, _ range: JustTextControlSelection, value: String) -> UInt64 {
        let offsets = NSRange(location: range.start, length: range.end - range.start)
        return FormControlState.shared.setTextSelection(offsets, value: value, for: node)
    }

    nonisolated static let selectMirrorLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUST_SELECT_MIRROR_LEGACY"] == "1"
        if on { print("[JustForms] select controls do not follow script (HYDRADOM_JUST_SELECT_MIRROR_LEGACY=1)") }
        return on
    }()
    nonisolated static let selectMirrorDebug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_SELECT_MIRROR_DEBUG"] == "1"

    func configureTextControls(_ context: JustContext, mutated: @escaping (HNode) -> Void) {
        context.formTextSelectionDidChange = { [weak self, weak context] target, selection in
            guard let self, let context, let node = hnode(host: target), hnode(host: context.focusedNode) == node else { return }
            let revision = self.mirrorTextSelection(node, selection, value: context.formControlValue(node.host))
            self.hooks.textSelectionChanged?(node, revision)
        }
        context.formValueDidChange = { [weak context] target, value in
            guard let node = hnode(host: target) else { return }
            if node.tagName == "select" {
                // The drawn control follows the page's selection (HYDRADOM_JUST_SELECT_MIRROR_LEGACY=1: it does not).
                guard !JustPageHost.selectMirrorLegacy, let context else { return }
                let selected = context.formSelectedOptions(target).compactMap { hnode(host: $0) }
                let picked = selected.first
                let shownChanged = FormControlState.shared.setShownOption(picked, of: node)
                // Every selected option, for the options' `:checked` (HYDRADOM_JUST_OPTION_CHECKED_LEGACY=1: not recorded).
                let checkedChanged = FormControlState.shared.setSelectedOptions(selected, of: node)
                if shownChanged || checkedChanged {
                    if JustPageHost.selectMirrorDebug {
                        print("[JustForms] select shows \(picked?.attributes["value"] ?? "none"), selected \(selected.count)")
                    }
                    mutated(node)
                }
                return
            }
            guard node.tagName == "input" || node.tagName == "textarea" else { return }
            let changed = FormControlState.shared.setState(node, "value", value)
            FormControlState.shared.setDirty(node, "value", true)
            if changed { mutated(node) }
        }
        context.formStateDidReset = { [weak self, weak context] target in
            guard let self, let context, let node = hnode(host: target) else { return }
            let changed = FormControlState.shared.resetControl(node)
            if hnode(host: context.focusedNode) == node, let selection = context.formTextSelectionForNativeEditor(node.host) {
                self.mirrorTextSelection(node, selection, value: context.formControlValue(node.host))
                mutated(node)
            } else if changed {
                mutated(node)
            }
        }
    }

    private func textControlContext(for node: HNode) -> JustContext? {
        guard isOpen else { return nil }
        if let frameHost { return frameHost.contextOwning(node) }
        return context
    }

    func setUserValue(_ value: String, for node: HNode, selectionAfterEdit: NSRange? = nil) {
        guard let context = textControlContext(for: node) else { return }
        context.setFormControlValue(node.host, value, userEdited: true)
        if let selection = selectionAfterEdit {
            context.hostTextSelectionChanged(node.host, .init(start: selection.location, end: NSMaxRange(selection)))
        }
    }

    func userTextSelectionChanged(for node: HNode, range: NSRange, value: String, initial: Bool) {
        guard let context = textControlContext(for: node), range.location != NSNotFound,
              context.formControlValue(node.host).utf16.elementsEqual(value.utf16) else { return }
        context.hostTextSelectionChanged(node.host, .init(start: range.location, end: NSMaxRange(range)), initial: initial)
        if context.owner.isIdle { finishHostTask() }
    }

    // MARK: Lifecycle

    /// UIApplication memory warning: collect cycles now and drop idle DOM wrappers.
    func memoryWarning() {
        guard let rt = runtime, let ctx = context, isOpen, rt.isIdle else { return }
        let freed = rt.collectGarbage()
        let swept = ctx.sweepDOMWrappers()
        hooks.console("info", "[Just] memory warning: \(freed) object(s) collected, \(swept) wrapper(s) dropped, \(rt.stats.bytes / 1024) KB live", "system")
    }

    /// Idle moment (the app's idle GC tick): collects when enough was allocated since the last run.
    func idleTick() {
        guard let rt = runtime, isOpen, rt.isIdle else { return }
        rt.idleTick()
    }

    /// Page close / navigation: ends the runtime (timers, fetches, wrappers, host functions go with it).
    /// Call with no script running; idempotent.
    func close() {
        if let o = memoryObserver { NotificationCenter.default.removeObserver(o); memoryObserver = nil }
        guard let rt = runtime, !rt.isTornDown else { return }
        closePageWebAPIs()
        smoothElementScrolls.removeAll()
        pendingElementScrollEvents.removeAll()
        cadence.invalidate()
        rt.interruptHook = nil
        #if !os(watchOS)
        webGLHost?.close()
        webGLHost = nil
        #endif
        canvasHost = nil
        frameHost?.close()
        frameHost = nil
        #if !os(watchOS)
        mediaHost?.close()
        #endif
        mediaHost = nil
        webSocketTransport?.invalidate()
        webSocketTransport = nil
        eventSourceTransport?.invalidate()
        eventSourceTransport = nil
        workerHost?.close()
        workerHost = nil
        justSetDocumentURL(nil, for: config.document)
        rt.teardown()
        blobURLs.close()
        context = nil
        navigationBox = nil
    }

    deinit {
        if let o = memoryObserver { NotificationCenter.default.removeObserver(o) }
    }

    /// The app console (`evaluateConsoleInput`): the completion value as text, or the exception.
    func evaluateConsoleInput(_ source: String) -> String {
        guard let ctx = context, isOpen else { return "Just runtime closed" }
        let v = ctx.eval(source: source, filename: "<console>")
        if v.isException || ctx.hasException {
            let e = ctx.takeException()
            defer { ctx.release(e) }
            checkpoint()
            return "Error: " + describe(e)
        }
        defer { ctx.release(v) }
        let text = ctx.toSwiftString(v) ?? "undefined"
        if ctx.hasException { ctx.release(ctx.takeException()) }
        checkpoint()
        rearm()
        return text
    }

    // MARK: Boot plan (JeffJS's boot steps on Just)

    enum Disposition: String { case native, notNeeded = "not needed", partial, missing }

    struct BootStep {
        /// JeffJS's step (bridge / polyfill / glue), in ScriptEngine.initialize's order.
        let jeffJS: String
        let just: Disposition
        let note: String
    }

    /// Every step of the JeffJS boot, in order, and what the Just path does instead. Nothing here is evaluated as JS.
    /// `HYDRADOM_JUST_NETWORK_DEBUG=1`: one `[JustNet] blocked …` line per request a `Config.networkPolicy` refused.
    static let networkDebug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_NETWORK_DEBUG"] == "1"

    static let bootPlan: [BootStep] = [
        BootStep(jeffJS: "<init> realm script (window alias, module registry)", just: .native,
                 note: "native Window realm and per-page module graph"),
        BootStep(jeffJS: "JeffJSStdLib.addIntrinsics (console, timers)", just: .native, note: "BRG-03 console, BRG-02 installTimers"),
        BootStep(jeffJS: "console callback + caller location", just: .native, note: "consoleSink → app console"),
        BootStep(jeffJS: "__nativeGetComputedStyleValue", just: .native, note: "JustComputedStyleHost queries renderer styles"),
        BootStep(jeffJS: "__nativeLocationDidChange", just: .native, note: "JustNavigationHost → onLocationChange"),
        BootStep(jeffJS: "JeffJSDOMBridge", just: .native, note: "DOM-19 + JustDOMAdapter (DOMNode is JustHostNode)"),
        BootStep(jeffJS: "JeffJSEventBridge", just: .native, note: "native listener storage, propagation and trusted input"),
        BootStep(jeffJS: "CSSOM style semantics (element.style)", just: .partial, note: "inline declarations, editable rules and constructed stylesheets shared across adopting scopes"),
        BootStep(jeffJS: "document.dispatchEvent", just: .native, note: "EventTarget on the document"),
        BootStep(jeffJS: "JeffJSStorageBridge (localStorage / sessionStorage)", just: .partial,
                 note: "origin-scoped HydraWebStorage files and per-browsing-session memory"),
        BootStep(jeffJS: "JeffJSFetchBridge", just: .partial,
                 note: "native fetch and XMLHttpRequest share the page's app cookie jar; app HTTP cache pending"),
        BootStep(jeffJS: "JeffJSWebSocketBridge", just: .native, note: "page-owned WebSockets with the app cookie jar"),
        BootStep(jeffJS: "JeffJSCookieBridge (document.cookie)", just: .native, note: "shared page cookie jar with HTTP-only filtering"),
        BootStep(jeffJS: "JeffJSIndexedDBBridge", just: .native, note: "origin-scoped IndexedDB with atomic on-disk transactions"),
        BootStep(jeffJS: "JeffJSVideoBridge / media bridge", just: .native, note: "HTMLMediaElement with the renderer's AVPlayer transport"),
        BootStep(jeffJS: "canvas bridge", just: .partial, note: "native CoreGraphics 2D drawing, pixel reads and bitmap export"),
        BootStep(jeffJS: "WebGL bridge", just: .partial, note: "WebGL 1 and 2 drawing, instancing and typed pixels through the app Metal renderer"),
        BootStep(jeffJS: "blob URL bridge", just: .native, note: "document-owned Blob URLs shared by fetch and script loaders"),
        BootStep(jeffJS: "BeaconAPI", just: .native, note: "sendBeacon shares the fetch group’s 64 KiB keepalive quota"),
        BootStep(jeffJS: "WebPlatformGlue (crypto.subtle, structuredClone)", just: .native, note: "Crypto / SubtleCrypto IDL, structuredClone builtin"),
        BootStep(jeffJS: "Passkeys", just: .missing, note: "HOST-10"),
        BootStep(jeffJS: "WebWorkers", just: .partial, note: "same-origin classic Worker"),
        BootStep(jeffJS: "ServiceWorkers", just: .missing, note: "HOST-10"),
        BootStep(jeffJS: "CacheStorageAPI", just: .missing, note: "HOST-10"),
        BootStep(jeffJS: "iframe frame bridge + frame realms + CrossOriginWindows", just: .partial,
                 note: "document realms per frame, cross-origin ones behind Just's WindowProxy views (HydraCrossOriginFrames)"),
        BootStep(jeffJS: "CSS.supports bridge", just: .native, note: "shared renderer CSS condition and declaration parser"),
        BootStep(jeffJS: "matchMedia bridge", just: .native, note: "native MediaQueryList reads the renderer’s query parser and current viewport"),
        BootStep(jeffJS: "interaction bridge (forms / focus)", just: .native, note: "JustInteractionHost connects native controls, validation and form submission"),
        BootStep(jeffJS: "JeffJSDynamicImportBridge", just: .native, note: "import() uses the page script loader"),
        BootStep(jeffJS: "JeffJSWebAPIsBridge (performance, TextEncoder, MessageChannel)", just: .native, note: "BRG IDL"),
        BootStep(jeffJS: "NavigationTiming", just: .partial, note: "legacy timing reads the page navigation timeline; modern navigation entries are pending"),
        BootStep(jeffJS: "__rnPageData + <poly:dynamic> (location, navigator, history, viewport)", just: .native,
                 note: "BRG-19 Window / Location / History / Navigator / Screen, set from Config"),
        BootStep(jeffJS: "jeffJSGlobalsPolyfill (DOMException, self, Event, CustomEvent)", just: .native, note: "BRG-01 / BRG-06"),
        BootStep(jeffJS: "fetchAndXHRPolyfill", just: .partial, note: "native fetch and asynchronous XMLHttpRequest"),
        BootStep(jeffJS: "indexedDBBridgeGlue", just: .native, note: "origin-scoped database and transactions"),
        BootStep(jeffJS: "datasetAndAttributesPolyfill", just: .partial, note: "native dataset, Attr, NamedNodeMap and reflected HTML attributes"),
        BootStep(jeffJS: "platformAPIsPolyfill", just: .partial, note: "performance, TextEncoder and CSS font loading native; clipboard and geolocation missing"),
        BootStep(jeffJS: "observerPolyfill (Intersection / Resize)", just: .native, note: "renderer layout and scroll updates drive native observation delivery"),
        BootStep(jeffJS: "computedStylePolyfill", just: .native, note: "native getComputedStyle backed by the renderer"),
        BootStep(jeffJS: "mutationObserverPolyfill", just: .native, note: "native MutationObserver and DOM change delivery"),
        BootStep(jeffJS: "documentAPIsPolyfill", just: .native, note: "Document, readyState, cookie and CSS font readiness native"),
        BootStep(jeffJS: "mediaElementPolyfill", just: .partial, note: "native playback, resource selection and events; MediaSource and tracks pending"),
        BootStep(jeffJS: "canvasElementPolyfill", just: .partial, note: "native canvas element and 2D context bindings"),
        BootStep(jeffJS: "webAPIsPolyfill", just: .partial, note: "URL, AbortController, Blob, Headers… native; the rest: DOM"),
        BootStep(jeffJS: "webAPIsPolyfillDeferred (Web Animations, customElements, ShadowRoot, Streams, URLPattern)", just: .partial, note: "native streams, shadow roots, autonomous custom elements and script-created animations. URLPattern is pending"),
        BootStep(jeffJS: "interactionPolyfill", just: .partial, note: "JustInteraction IDL"),
        BootStep(jeffJS: "chromeWindowAPIStubs", just: .notNeeded, note: "the IDL surface is the surface (HOST-09)"),
        BootStep(jeffJS: "<poly:symbol-fix>", just: .notNeeded, note: "JeffJS engine workaround"),
        BootStep(jeffJS: "WebGLPolyfill", just: .partial, note: "shared WebGL 1 and 2 JavaScript bindings to the native graphics bridge"),
        BootStep(jeffJS: "safariSurfacePolyfill + SafariSurfaceNative", just: .notNeeded, note: "IDL in WebKit order (HOST-09)"),
        BootStep(jeffJS: "GCD timers", just: .native, note: "Just timers, pumped by JustPageHost.pump"),
        BootStep(jeffJS: "forced layout flush (__rnGeo, CSSOM View)", just: .partial, note: "renderer-backed element geometry, hit testing and scrolling"),
        BootStep(jeffJS: "<poly:safari-surface-2> + SafariSurfaceOrder", just: .notNeeded, note: "HOST-09"),
        BootStep(jeffJS: "<poly:storage-estimate> (StorageManager)", just: .partial, note: "window-local storage and IndexedDB accounting"),
        BootStep(jeffJS: "page lifecycle events (readystatechange, DOMContentLoaded, load, pageshow, pagehide, visibilitychange)",
                 just: .partial, note: "native load, pageshow, pagehide and visibility events; BFCache admission is still JeffJS-only"),
    ]

    /// Globals a page commonly probes; `bootReport` lists the ones this realm lacks.
    static let probedGlobals = [
        "window", "self", "document", "location", "history", "navigator", "screen", "console", "performance",
        "setTimeout", "setInterval", "queueMicrotask", "requestAnimationFrame", "matchMedia", "getComputedStyle",
        "localStorage", "sessionStorage", "fetch", "Headers", "Request", "Response", "AbortController", "URL",
        "URLSearchParams", "TextEncoder", "TextDecoder", "Blob", "FormData", "crypto", "structuredClone",
        "MessageChannel", "BroadcastChannel", "WebSocket", "EventSource", "Event", "CustomEvent", "EventTarget",
        "DOMException", "Node", "Element", "HTMLElement", "Document", "Text", "MutationObserver",
        "IntersectionObserver", "ResizeObserver", "XMLHttpRequest", "indexedDB", "customElements", "CSS",
        "requestIdleCallback", "caches", "Worker", "ReadableStream", "Image", "HTMLCanvasElement",
    ]

    /// The boot report: the plan's counts, the gap list, and a live `typeof` probe of `probedGlobals`.
    func bootReport() -> [String] {
        var out: [String] = []
        let plan = Self.bootPlan
        func count(_ d: Disposition) -> Int { plan.filter { $0.just == d }.count }
        out.append("Just boot: \(plan.count) JeffJS steps — native \(count(.native)), not needed \(count(.notNeeded)), partial \(count(.partial)), missing \(count(.missing))")
        for s in plan where s.just != .native {
            out.append("  [\(s.just.rawValue)] \(s.jeffJS) — \(s.note)")
        }
        guard let ctx = context, isOpen else { out.append("runtime closed"); return out }
        let list = Self.probedGlobals.map { "'\($0)'" }.joined(separator: ",")
        let src = "(function(){var m=[];[\(list)].forEach(function(n){try{if(typeof globalThis[n]==='undefined')m.push(n);}catch(e){m.push(n+'!');}});return m.join(' ');})()"
        let v = ctx.eval(source: src, filename: "<just-boot-probe>")
        if v.isException || ctx.hasException {
            let e = ctx.takeException()
            out.append("probe threw: " + describe(e))
            ctx.release(e)
        } else {
            let missing = ctx.string(of: v) ?? ""
            ctx.release(v)
            let n = missing.split(separator: " ").count
            out.append("globals: \(Self.probedGlobals.count - n)/\(Self.probedGlobals.count) present" + (missing.isEmpty ? "" : "; missing: " + missing))
        }
        return out
    }
}

/// Each page owns the lifetime of the URLs it creates. Tuple origins can share a URL;
/// opaque documents can access only their own entries.
nonisolated final class JustPageBlobURLs: JustBlobURLHost {
    private let owner = UUID()
    private let documentURL: URL

    init(documentURL: URL) { self.documentURL = documentURL }

    func createObjectURL(_ blob: JustBlobContents) -> String? {
        BlobURLStore.create(bytes: Data(blob.bytes), type: blob.type, documentURL: documentURL, owner: owner)
    }

    func resolve(_ url: URL) -> BlobURLStore.Entry? {
        guard let entry = BlobURLStore.resolve(url),
              entry.owner == owner || JeffJSRequestHeaders.sameOrigin(documentURL, url) else { return nil }
        return entry
    }

    func resolveObjectURL(_ rawURL: String) -> JustBlobContents? {
        guard let url = URL(string: rawURL), let entry = resolve(url) else { return nil }
        return JustBlobContents(bytes: Array(entry.bytes), type: entry.type)
    }

    func revokeObjectURL(_ rawURL: String) {
        guard let url = URL(string: rawURL), resolve(url) != nil else { return }
        BlobURLStore.revoke(rawURL)
    }

    func close() { BlobURLStore.reset(owner: owner) }
    deinit { close() }
}

/// The window's navigation host (held weakly by the window, strongly by the page host).
nonisolated private final class NavigationBox: JustNavigationHost {
    let go: (String, String) -> Void
    init(_ go: @escaping (String, String) -> Void) { self.go = go }
    func navigate(to url: String, kind: JustNavigationKind) { go(url, kind.rawValue) }
    var session: ((String, String) -> Void)?
    var traverse: ((Int) -> Void)?
    func sessionHistoryChanged(url: String, kind: JustNavigationKind) { session?(url, kind.rawValue) }
    func traverseHistory(by delta: Int) { traverse?(delta) }
}

/// URLSession transport that also wakes the page's loop when an answer is posted (Just's loop has no wake of its
/// own for a host that does not block in `runLoop`).
nonisolated final class JustPageFetchHost: JustFetchHost, @unchecked Sendable {
    private let inner: JustURLSessionFetchHost
    private let wake: @Sendable () -> Void
    private let policy: (@Sendable (URL) -> Bool)?
    init(policy: (@Sendable (URL) -> Bool)? = nil, wake: @escaping @Sendable () -> Void) {
        self.wake = wake
        self.policy = policy
        inner = JustURLSessionFetchHost(configuration: justPageURLSessionConfiguration())
    }
    func startFetch(_ request: JustFetchHTTPRequest,
                    completion: @escaping @Sendable (Result<JustFetchHTTPResponse, JustFetchFailure>) -> Void) {
        let wake = self.wake
        if let policy, !(URL(string: request.url).map(policy) ?? false) {
            if JustPageHost.networkDebug { print("[JustNet] blocked fetch \(request.url)") }
            completion(.failure(JustFetchFailure(message: "Load failed")))   // WebKit's network-error text
            wake()
            return
        }
        inner.startFetch(request) { result in
            completion(result)
            wake()
        }
    }
    func cancelFetch(id: Int) { inner.cancelFetch(id: id) }
}

/// Bridges both the counting and raw variants of the app's persistent cookie store.
nonisolated private final class JustPageCookieJar: JustCookieJar {
    let wrapped: any JeffJSCookieJar
    init(_ wrapped: any JeffJSCookieJar) { self.wrapped = wrapped }
    func cookieHeader(for url: URL, sameSite: Bool) -> String? { wrapped.cookieHeader(for: url, sameSite: sameSite) }
    func store(setCookieLines: [String], for url: URL) { wrapped.store(setCookieLines: setCookieLines, for: url) }
    func documentCookie(for url: URL) -> String { wrapped.documentCookie(for: url) }
    func setDocumentCookie(_ cookieString: String, for url: URL) { wrapped.setDocumentCookie(cookieString, for: url) }
}

// MARK: - Seams to JeffJS's DOMNode tree
//
// The page host names nodes `HNode`. These are the only calls that still need the DOMNode adapter (JustDOMAdapter) or
// JeffJS's HTML parser; a page on Just's own tree supplies an equivalent for each.

// Just's own tree (HYDRADOM_JUST_TREE): the same seams over `JustLiveTree`.

/// Records a document's URL in its tree (`document.URL`; the base URL is the tree's `<base href>` lookup) and, for
/// the tree's main document, the layout reader behind getBoundingClientRect / getClientRects (one per tree).
nonisolated func justSetDocumentURL(_ url: URL?, for document: HNode, baseURL: URL? = nil,
                                    layout: JustPageLayoutRead? = nil) {
    let tree = document.tree
    tree.setDocumentURL(document.lid, url?.absoluteString)
    // A stream page's document (`HNode.document()`) is not its tree's `document`: it still owns the tree's layout
    // reader (HydraStreamGeometry.swift, `JustTreeGeometryOwner`; `HYDRADOM_STREAM_TREE_DOCUMENT_LEGACY=1` = old).
    let isMain = document.lid == tree.document
    guard isMain || !JustTreeGeometryOwner.legacy else { return }
    if url == nil {
        if JustTreeGeometryOwner.release(tree, document.lid, isMain: isMain) { tree.geometryProvider = nil }
        return
    }
    guard let layout else { return }
    JustTreeGeometryOwner.claim(tree, document.lid)
    tree.geometryProvider = { [unowned(unsafe) tree] id, query in
        layout(HNode(tree: tree, id: id), query).map {
            JustLayoutRect(x: Double($0.minX), y: Double($0.minY), width: Double($0.width), height: Double($0.height))
        }
    }
}

typealias JustPageLayoutRead = @Sendable (HNode, JustLiveGeometryQuery) -> [CGRect]

/// `document.write` input stream on Just's tree: `JustLiveDocumentWriter` (Just's tokenizer and tree builder kept
/// between chunks, building straight into the document; parser-inserted scripts are reported at their end tag and
/// `duringScript` sets the insertion point for their writes), the same contract as JeffJS's `HTMLDocumentWriteStream`.
/// `HYDRADOM_JUSTTREE_WRITE_REPARSE_LEGACY=1`: the old trial path (re-parse everything written into a detached document on
/// each `advance` and move its children over; written / streamed scripts never run). `HYDRADOM_PAGE_DEBUG=1` prints
/// the mode (`[JustTree]`).
nonisolated final class JustDocumentWriteParser {
    enum Progress {
        case inputNeeded
        case script(HNode)
        case finished
    }

    static let reparseLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_WRITE_REPARSE_LEGACY"] == "1"

    private let document: HNode
    private let writer: JustLiveDocumentWriter?
    // Legacy re-parse state.
    private var buffer = ""
    private var parsedCount = 0
    private var closed = false
    private var done = false

    init(document: HNode, scriptingEnabled: Bool) {
        self.document = document
        writer = Self.reparseLegacy ? nil
            : JustLiveDocumentWriter(tree: document.tree, document: document.lid, scriptingEnabled: scriptingEnabled)
        if ProcessInfo.processInfo.environment["HYDRADOM_PAGE_DEBUG"] == "1" {
            print(writer == nil
                  ? "[JustTree] document.write stream: re-parse mode (legacy), written scripts do not run"
                  : "[JustTree] document.write stream: incremental (JustLiveDocumentWriter), scripts at their end tag")
        }
    }

    func write(_ html: String, atInsertionPoint: Bool) {
        if let writer { writer.write(html, atInsertionPoint: atInsertionPoint) } else { buffer += html }
    }
    func closeInput() {
        if let writer { writer.closeInput() } else { closed = true }
    }
    func duringScript<T>(_ run: () -> T) -> T {
        if let writer { return writer.duringScript(run) }
        return run()
    }

    func advance() -> Progress {
        if let writer {
            switch writer.advance() {
            case .inputNeeded: return .inputNeeded
            case .script(let id): return .script(HNode(tree: document.tree, id: id))
            case .finished: return .finished
            }
        }
        if done { return .finished }
        if buffer.utf8.count != parsedCount {
            parsedCount = buffer.utf8.count
            let parsed = HNode(tree: document.tree, id: document.tree.parseDetachedDocument(buffer))
            document.clearChildren()
            for child in parsed.children { document.appendChild(child) }
            document.setQuirksMode(parsed.quirksMode)
            parsed.tree.release(parsed.lid)   // the emptied parse document
        }
        if closed { done = true; return .finished }
        return .inputNeeded
    }
}
