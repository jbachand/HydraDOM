#if canImport(UIKit) && !os(watchOS)
import Combine
import Foundation
import Just
import QuartzCore
import SwiftUI
import UIKit

// MARK: - HydraStreamPage: HTML that arrives in pieces (2026-12-23, streaming demo)
//
// An AI answer (or any producer) streams HTML, CSS and plain JS as text; HydraDOM shows it as it lands, like a
// browser loading a slow page, with no WebView:
//   * Parse: one `JustDocumentWriteParser` (JustLab/JustPageHost.swift): JeffJS's `HTMLDocumentWriteStream` on the
//     DOMNode tree, Just's `JustLiveDocumentWriter` on Just's tree (the package default); both are the ordinary tree
//     builder fed in chunks. A half-written tag or entity waits for its next chunk; text already received is
//     inserted, so words appear as they stream.
//   * Scripts: a `</script>` hands the element to Just's HTML script model (`scriptCreatedByParser` /
//     `parserPrepareScript` / `executePendingParsingBlockingScript`), as `HydraPage` does after a whole parse;
//     the stream holds the rest of its input until the script ran. `finish()` closes the input, runs deferred
//     scripts, fires DOMContentLoaded and load. Page thread (2026-12-23, `HydraPageThread.swift`): stage 2 runs the
//     whole pipeline (`HydraStreamPipeline`: tree builder, style, layout) on the page thread with the scripts, so a
//     parser-inserted script runs inline as when unthreaded and a geometry read lays out in place; main sends
//     chunks and display-link ticks and receives finished frames. Stage 1 (`HYDRADOM_RENDER_OFF_MAIN_LEGACY=1`):
//     the pipeline on main, each script on the page thread while the stream is paused (its `toMain` answer
//     resumes it), forced layouts through `mainSync`.
//   * Render: at most once per display frame (`CADisplayLink`), and not while a `<style>` is half received (its
//     partial sheet would flash). Style is incremental: a frame restyles only new elements, the nodes scripts
//     changed (with their subtrees) and the structural neighbours of new elements (parent, previous sibling);
//     a sheet change or a `:has(` sheet restyles in full. Layout is a full `CSSLayoutEngine` pass that hands the
//     previous `CSSLayoutMemo` over, so unchanged subtrees replay instead of laying out again.
//   * User state: the document is only ever appended to, so a control the user typed in, its focus, and the
//     scroll position stay; the renderer patches the same document.
//   * Network: `HydraNetworkPolicy` (default `.none`): fetch / XHR / sendBeacon / script loads (Just,
//     `JustPageHost.Config.networkPolicy`), images and `@font-face` sources (`HydraRendererView.allowsNetworkURL`)
//     and `<link rel=stylesheet>` sheets are refused unless the policy allows them; WebSockets and workers are off
//     under any policy. `<video>` / `<audio>` sources too (`JustPageMediaHost.refusedByPolicy` with the transport, and
//     `MediaElementCenter.setNetworkPolicy` for the controller's own fetch and the poster, 2026-12-26).
//     Canvas `drawImage` / `createImageBitmap` of a remote image too (`CanvasBitmapStore.setNetworkPolicy`, 2026-12-26).
//     Page features (font host, media transport, iframes, @import, sheet waits) are on every page; their fetches obey
//     the policy too (HydraStreamEveryPage.swift, 2026-12-26).
//   * Several pages at once: each `HydraStreamPage` has its own document, Just runtime and layout memo. Shared
//     process-wide: `CSSAtRuleRegistry.shared` (@font-face list of the last
//     cascade), `WebFontRegistry.shared` (reset when a view sees a new base URL), `FormControlState.shared` (keyed by
//     node, so fine). Per page since 2026-12-26: `NestedBrowsingContextStore.shared` (iframes; `registerPage`: each
//     page's frames keep its policy, hooks and load gate) and `MediaElementCenter.shared` (`registerPage`: each page's
//     media keep its transport); `close` drops only the page's own (`HYDRADOM_PER_PAGE_STORES_LEGACY=1`: newest wins).
// Switches: `HYDRADOM_STREAM_STYLE_FULL=1` (full cascade every frame), `HYDRADOM_STREAM_VERIFY=1` (every
// incremental frame is also laid out from a full cascade; mismatching rects are counted and printed),
// `HYDRADOM_STREAM_DEBUG=1` (`[HydraStream]` lines, incl. parse / style splits), `HYDRADOM_LAYOUT_MEMO=0` (no layout reuse),
// `HYDRADOM_STREAM_WALK_BATCH_LEGACY=1` (frame walks unbatched).

/// Which URLs content in a HydraDOM page may reach.
nonisolated public struct HydraNetworkPolicy: Sendable {
    public let allows: @Sendable (URL) -> Bool
    /// `.all`: the page is a browser page (no policy reaches Just, so WebSockets and workers are on, and the page's
    /// navigations reach `HydraStreamPage.onNavigationRequest`). `HYDRADOM_STREAM_ALL_POLICY_LEGACY=1`: `.all` is a
    /// policy like any other (old: WebSockets and workers off, `location` / form navigations dropped).
    public let isUnrestricted: Bool
    public init(allows: @escaping @Sendable (URL) -> Bool) { self.allows = allows; isUnrestricted = false }
    private init(unrestricted: Bool) { allows = { _ in true }; isUnrestricted = unrestricted }
    /// No network at all (the default for AI-written content).
    public static let none = HydraNetworkPolicy { _ in false }
    /// Every URL (a browser).
    public static let all = HydraNetworkPolicy(unrestricted: !allPolicyLegacy)
    static let allPolicyLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_ALL_POLICY_LEGACY"] == "1"
        if on { print("[HydraStream] .all is an ordinary policy: no WebSockets / workers / page navigations (HYDRADOM_STREAM_ALL_POLICY_LEGACY=1)") }
        return on
    }()
    /// Only these hosts (exact match, lowercased).
    public static func hosts(_ hosts: Set<String>) -> HydraNetworkPolicy {
        let lowered = Set(hosts.map { $0.lowercased() })
        return HydraNetworkPolicy { url in url.host.map { lowered.contains($0.lowercased()) } ?? false }
    }
}

/// What a stream page has done so far (timings in ms, main thread).
nonisolated public struct HydraStreamStats: Sendable {
    public var chunks = 0
    public var bytes = 0
    public var renders = 0
    public var fullCascades = 0
    public var incrementalCascades = 0
    public var parseMs = 0.0
    public var scriptMs = 0.0
    public var styleMs = 0.0
    public var layoutMs = 0.0
    /// The longest single render (style + layout + frame publish).
    public var maxRenderMs = 0.0
    public var scriptsRun = 0
    public var scriptErrors = 0
    public var paints = 0
    public var verifyMismatches = 0
    public var blockedRequests = 0
    public var nodes = 0
}

@MainActor
public final class HydraStreamPage: ObservableObject {
    /// The page fills its host and owns the scroll (a browser tab, not an answer in a chat): set before the first
    /// render. The renderer then keeps the Metal view stationary over the scroll view (`allowsStationaryBackend`).
    public var ownsScroll = false
    /// Pull to refresh on the page's scroll view (`HydraStreamScrollBehaviors`): nil = none. The browser reloads.
    public var onPullToRefresh: (@MainActor () async -> Void)?
    nonisolated static let styleFull = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_STYLE_FULL"] == "1"
    nonisolated static let verify = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_VERIFY"] == "1"
    nonisolated static let debug = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_DEBUG"] == "1"
    nonisolated static let sheetSignatureCacheLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SHEET_SIGNATURE_CACHE_LEGACY"] == "1"
        if on { print("[HydraStream] sheet signature read every render (HYDRADOM_SHEET_SIGNATURE_CACHE_LEGACY=1)") }
        return on
    }()
    nonisolated static let attributeRecordLegacy = ProcessInfo.processInfo.environment["HYDRADOM_ATTRIBUTE_RECORD_LEGACY"] == "1"
    /// A script change with no attribute in it (form state the page's engine reports: a select's selected options, a
    /// checkbox's checkedness, a control's value; a sheet hook; an image settling) restyles the node's subtree, as before
    /// the keyed restyle: the attribute sets found "attributes unchanged" and restyled nothing, so `option:checked` kept
    /// the first option's style after a script `selectedIndex` (StreamPageScriptStateTests).
    /// `HYDRADOM_STATE_CHANGE_LEGACY=1` = such a change goes through the attribute sets (old: restyles nothing).
    nonisolated static let stateChangeLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STATE_CHANGE_LEGACY"] == "1"
        if on { print("[HydraStream] a state-only script change restyles through the attribute sets (HYDRADOM_STATE_CHANGE_LEGACY=1)") }
        return on
    }()
    nonisolated static let structuralSetsLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STRUCTURAL_SETS_LEGACY"] == "1"
        if on { print("[HydraStream] a child-list change restyles the node's subtree (HYDRADOM_STRUCTURAL_SETS_LEGACY=1)") }
        return on
    }()
    nonisolated static let attributeSetsLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_ATTRIBUTE_SETS_LEGACY"] == "1"
        if on { print("[HydraStream] an attribute change restyles the element's subtree (HYDRADOM_ATTRIBUTE_SETS_LEGACY=1)") }
        return on
    }()
    nonisolated static let sheetDeltaLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SHEET_DELTA_LEGACY"] == "1"
        if on { print("[HydraStream] any sheet change cascades the whole page (HYDRADOM_SHEET_DELTA_LEGACY=1)") }
        return on
    }()
    nonisolated static let hasFullCascadeLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_HAS_FULL_CASCADE_LEGACY"] == "1"
        if on { print("[HydraStream] :has() sheets cascade the whole page every render (HYDRADOM_HAS_FULL_CASCADE_LEGACY=1)") }
        return on
    }()
    nonisolated static let scrollLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_SCROLL_LEGACY"] == "1"
        if on { print("[HydraStream] native scrolls not sent to the page (HYDRADOM_STREAM_SCROLL_LEGACY=1)") }
        return on
    }()
    /// A node a script changed also restyles what a `+` / `~` selector reaches from it (the invalidation sets'
    /// `siblingCombinator`: the following siblings, and their subtrees, that carry the subject features), as the
    /// browser's `KeyedStyleInvalidation` does. `HYDRADOM_STREAM_SIBLING_INVALIDATION_LEGACY=1`: only its subtree (old;
    /// `#c:checked ~ #x` stayed stale after the checkbox changed).
    nonisolated static let siblingInvalidationLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_SIBLING_INVALIDATION_LEGACY"] == "1"
        if on { print("[HydraStream] script changes restyle the node's subtree only (HYDRADOM_STREAM_SIBLING_INVALIDATION_LEGACY=1)") }
        return on
    }()
    /// `HYDRADOM_STREAM_WALK_BATCH_LEGACY=1`: the per-frame document walks (sheet signature, new nodes, link sheets,
    /// first-text check) read the tree call by call instead of in one read batch (Just's tree; no-op on DOMNode).
    nonisolated static let walkBatchLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_WALK_BATCH_LEGACY"] == "1"
        if on { print("[HydraStream] frame walks unbatched (HYDRADOM_STREAM_WALK_BATCH_LEGACY=1)") }
        return on
    }()

    @Published private(set) var frame: HydraPageFrame?
    @Published public private(set) var console: [String] = []
    /// What the page has done so far (the pipeline's numbers as of its last message to main).
    public private(set) var stats = HydraStreamStats()
    /// Called on the main thread after a frame reached the screen: its render token, and whether that frame had
    /// text in the body (the first such paint is the first contentful paint).
    public var onPaint: ((_ token: Int, _ contentful: Bool) -> Void)?
    private var frameContentful = false
    private var paintTimingSent = false
    /// A link the user tapped (the host decides whether to open it).
    public var onNavigate: ((URL) -> Void)?
    /// A navigation the page itself asked for (browser pages, `network: .all`): `location` assign / replace / reload,
    /// a script-followed link, a form submission (GET in the URL, POST with its body). The host loads it
    /// (`HydraStreamBrowser` does). Pages under any other policy never ask.
    public var onNavigationRequest: ((HydraNavigationRequest) -> Void)?
    /// Same-document history (pushState / replaceState / traversal) the page reported (HydraStreamHistory.swift).
    var onSessionHistory: ((HydraSessionHistoryEvent) -> Void)?
    /// The load event has run (after `finish()`).
    public var onLoaded: (() -> Void)?
    public private(set) var loaded = false
    /// `alert()` text for the host to show (the script does not wait for it to be dismissed).
    public var onAlert: ((String) -> Void)?
    /// `app.send(name, data)` from the page: the name and `data` as JSON. Page scripts are not trusted: check both.
    /// Only calls that follow a tap or typing arrive (`HydraHostBridge`).
    public var onAction: ((_ name: String, _ json: String) -> Void)?
    /// Uncaught script errors so far, during the load and from later taps and timers.
    @Published public private(set) var scriptErrors: [String] = []
    public let baseURL: URL
    public let network: HydraNetworkPolicy
    public private(set) var finished = false

    let document: HNode
    private(set) lazy var host = HydraStreamHost(page: self)
    /// The page-thread half: the Just runtime and the geometry its reads answer from.
    let core = HydraScriptCore()
    /// Moves the native views for script scrolls (HydraStreamScroll.swift; the root only when `ownsScroll`).
    let scriptScroller = HydraScriptScroller()
    /// The frame's snap positions as the pipeline computed them (token, info): no main-thread tree walk.
    var rootSnapOfFrame: (token: Int, info: ScrollSnapInfo?)?
    /// Parse, style and layout (`HydraStreamPipeline`): on the page thread in stage 2, on main in stage 1.
    let pipe: HydraStreamPipeline
    private let scriptsEnabled: Bool
    private var colorScheme: CSSViewport.ColorScheme
    private var size: CGSize = .zero
    private var displayLink: CADisplayLink?
    private var idleTicks = 0
    private var ticks = 0
    /// A tick sent to the pipeline that has not answered yet (stage 2: at most one in flight).
    private var tickInFlight = false
    /// The height of the last frame's root box (computed with the frame, where the tree is read).
    private var laidOutHeight: CGFloat = 1

    public init(baseURL: URL = URL(string: "https://answer.invalid/")!, dark: Bool = false,
                network: HydraNetworkPolicy = .none, scripts: Bool = true, limits: HydraScriptLimits = .none) {
        self.baseURL = baseURL
        self.network = network
        self.colorScheme = dark ? .dark : .light
        self.scriptsEnabled = scripts && HydraPage.scriptsEnabled
        HydraPageThread.configure()
        HydraRenderThread.announce()
        document = HNode.document()
        // Several pages at once: the page's media keep their own transport and state (MediaElementCenter.registerPage,
        // 2026-12-26; HYDRADOM_PER_PAGE_STORES_LEGACY=1 = one document at a time).
        MediaElementCenter.shared.registerPage(document, baseURL: baseURL)
        // `<video>` / `<audio>` sources and posters obey the policy (MediaElementCenter.setNetworkPolicy, 2026-12-26).
        if !network.isUnrestricted { MediaElementCenter.shared.setNetworkPolicy(network.allows, document: document) }
        // Canvas `drawImage` / `createImageBitmap` image loads too (CanvasBitmapStore.setNetworkPolicy, 2026-12-26).
        if !network.isUnrestricted { CanvasBitmapStore.shared.setNetworkPolicy(network.allows, document: document) }
        pipe = HydraStreamPipeline(document: document, baseURL: baseURL, network: network, core: core,
                                   scriptsEnabled: scriptsEnabled, colorScheme: colorScheme,
                                   userAgent: DeviceProfile.active.userAgent, scale: Double(UIScreen.main.scale))
        pipe.toMain = { [weak self] message in self?.receive(message) }
        core.flushOnMain = { [weak pipe] in pipe?.flushLayout() }
        if HydraRenderThread.offMain {
            // Stage 2: a script's read lays out on the page thread itself; a script change marks the pipeline there.
            core.flushOnPage = { [weak pipe] in pipe?.flushLayout() }
            if !HydraStreamViewport.readFlushLegacy { core.readNeedsLayout = { [weak pipe] in pipe?.readNeedsLayout ?? false } }
            core.onMutation = { [weak pipe] in pipe?.scriptChanged() }
        }
        core.bridge.limits = limits
        core.bridge.onAlert = { [weak self] text in self?.onAlert?(text) }
        core.bridge.onAction = { [weak self] name, json in self?.onAction?(name, json) }
        // A browser page knows its page area before its first script (HydraStreamViewport.swift): layout reads in the
        // head lay out, and `innerHeight` is the page area from the start.
        if network.isUnrestricted, let initial = HydraStreamViewport.initialPageSize() { resize(initial) }
        if scriptsEnabled { bootScripts() }
        HydraStreamFonts.register(self)   // web fonts relayout (HydraStreamFonts.swift)
    }

    // The last reference can drop on the page thread (a finished page-thread task's closure after a navigation replaced
    // the page: a social site's redirect crashed in `assumeIsolated`): an isolated deinit runs on main, hopping when it
    // has to (a browser app real-site pass, no switch: the old path trapped).
    isolated deinit { close() }

    /// Tears the page down (its Just runtime and display link).
    public func close() {
        displayLink?.invalidate(); displayLink = nil
        core.shutdown()
        MediaElementCenter.shared.setNetworkPolicy(nil, document: document)
        CanvasBitmapStore.shared.setNetworkPolicy(nil, document: document)
        // Only this page's frames and media go; other open pages keep theirs (2026-12-26).
        MediaElementCenter.shared.unregisterPage(document)
        HydraStreamFrames.closePage(document: document)
    }

    // MARK: Input

    /// The next piece of the document (any split: mid-tag, mid-word, mid-entity).
    public func append(_ chunk: String) {
        guard !finished, !chunk.isEmpty else { return }
        let pipe = pipe
        pipe.onPipe { pipe.append(chunk) }
        markDirty()
    }

    /// End of input: close the parser, run deferred scripts, DOMContentLoaded, load.
    public func finish() {
        guard !finished else { return }
        finished = true
        let pipe = pipe
        pipe.onPipe { pipe.finish() }
        markDirty()
    }

    /// A message from the pipeline (inline in stage 1, `HostHop.toMain` in stage 2).
    private func receive(_ m: HydraStreamPipeline.Message) {
        stats = m.stats
        switch m.kind {
        case .frame(let out):
            frameContentful = out.contentful
            laidOutHeight = out.contentHeight
            rootSnapOfFrame = (out.token, out.rootSnap)
            frame = HydraPageFrame(document: document, styles: out.styles, rects: out.layout.rects,
                                   hints: RendererLayoutHints(out.layout), viewport: out.viewport, baseURL: baseURL,
                                   token: out.token, renderTokens: out.renderTokens)
        case .dirty:
            markDirty()
        case .loaded:
            markDirty()
            HydraMainStall.mark("stream-loaded")
            if !loaded { loaded = true; onLoaded?() }
        case .ticked:
            break
        }
    }

    // MARK: Scripts

    private func bootScripts() {
        let ua = DeviceProfile.active.userAgent
        var config = JustPageHost.Config(document: document, url: baseURL, userAgent: ua)
        config.devicePixelRatio = Double(UIScreen.main.scale)
        config.prefersDark = colorScheme == .dark
        // The viewport scripts see before the view's first size arrives (`resize` updates it): the screen's, not
        // Just's 390 x 844 default (HydraPage passes its known size).
        let screen = UIScreen.main.bounds.size
        config.viewportWidth = Double(screen.width)
        config.viewportHeight = Double(screen.height)
        HydraStreamViewport.configure(&config, knownSize: size, browsing: network.isUnrestricted)   // HydraStreamViewport.swift
        let browsing = network.isUnrestricted
        // Page features on every page, fetches under its policy (HydraStreamEveryPage.swift); navigations stay browser-only.
        let features = HydraStreamEveryPage.installs(browsing: browsing)
        let framePolicy: (@Sendable (URL) -> Bool)? = browsing ? nil : network.allows
        if HydraStreamEveryPage.debug, !browsing { print("[EveryPage] \(features ? "installing" : "skipping") page features on a policy page") }
        if !browsing {   // a browser page passes no policy: WebSockets and workers stay on
            let allows = network.allows
            config.networkPolicy = { url in allows(url) }
        }
        config.memoryLimit = core.bridge.limits.memoryBytes
        // Page -> main: console lines and the nodes scripts changed, coalesced (inline when the page runs on main).
        let console = MainBatch<String>(inlineWhenMain: true) { [weak self] lines in
            self?.console.append(contentsOf: lines)
            self?.collectErrors(lines)
            if Self.debug { for l in lines { print("[HydraStream] console " + l) } }
        }
        // The nodes themselves wait in the core until the next render takes them (`takeMutations`). Stage 2: the
        // page thread marks the pipeline itself (`core.onMutation`); this notice only wakes the display link.
        let mutations = MainBatch<Int>(inlineWhenMain: true) { [weak self] _ in
            guard let self else { return }
            if HydraRenderThread.offMain { self.markDirty(); return }
            guard self.core.needsLayout || HydraScriptCore.mutationNoticeLegacy else { return }   // a forced flush did it
            self.pipe.scriptChanged()
            self.markDirty()
        }
        // Page -> main: navigations the page asked for (never inline: a script is running when one arrives). The
        // last one of a batch wins, as a later `location` assignment replaces an earlier pending one.
        let navigations = MainBatch<HydraNavigationRequest>(inlineWhenMain: false) { [weak self] requests in
            guard let self, let last = requests.last else { return }
            if HydraStreamBrowser.debug { print("[HydraStreamURL] page asks to navigate (\(last.kind.rawValue)) \(last.url.absoluteString)") }
            self.onNavigationRequest?(last)
        }
        // Same-document history -> the browser (HydraStreamHistory.swift; made here, on main).
        let sessionHistoryHooks = UncheckedSend(browsing ? makeSessionHistoryHooks() : nil)
        if features { HydraStreamFrames.resetStore(url: baseURL, userAgent: ua, policy: framePolicy, document: document) }   // iframes (HydraStreamFrames.swift)
        let core = self.core
        let streamHost = UncheckedSend(self.host)
        let boxed = UncheckedSend(config)
        let scriptScroller = self.scriptScroller
        scriptScroller.ownsRootScroll = { [weak self] in self?.ownsScroll == true }
        scriptScroller.page = self
        HostHop.toHost {
            var hooks = JustPageHost.Hooks(
                console: { level, message, _ in
                    if Self.debug, level == "error" { print(String(format: "[HydraStream] page error t=%.3f", CACurrentMediaTime())) }
                    console.add("[\(level)] \(message)")
                },
                mutated: { [weak core] node in core?.noteMutation(node); mutations.add(1) },
                structuralMutation: { [weak core] node in core?.noteStructuralMutation(node) },
                attributeMutation: { [weak core] node, name in core?.noteAttributeMutation(node, name) },
                schedule: HydraScriptCore.schedule(core.abort))
            core.bridge.install(&hooks)
            // Image events / natural sizes / decode() / new Image() (the browser app's Just image host;
            // HydraPageImages.swift).
            let mutated = hooks.mutated
            let images = HydraPageImages.legacy ? nil
                : HydraPageImages(core: core, baseURL: boxed.value.url, changed: { mutated?($0) })
            if let images { hooks.imageMutation = images.noteMutationHook() }
            if !HydraStreamLinkEvents.legacy {   // stylesheet links inserted after `load` (HydraStreamLinkEvents.swift)
                let imageHook = hooks.imageMutation
                hooks.imageMutation = { [weak core] m in imageHook?(m); if let core { HydraStreamLinkEvents.noteMutation(core, m) } }
            }
            if browsing {
                // A browser page: its own navigations go to the host, and layout reads are HydraPage's full set
                // (clipped bounds, scrollable body axes, offsetParent; a metric lays out only when its op needs it).
                hooks.navigate = { url, kind in
                    if let r = HydraNavigationRequest(page: url, kind: kind, base: boxed.value.url) { navigations.add(r) }
                }
                hooks.submit = { form, submitter, entries in
                    guard let r = HydraNavigationRequest.formSubmission(form: form, submitter: submitter, entries: entries,
                                                                         documentURL: boxed.value.url) else {
                        if HydraStreamBrowser.debug { print("[HydraStreamURL] form submission with no navigation") }
                        return
                    }
                    navigations.add(r)
                }
                if let history = sessionHistoryHooks.value { hooks.sessionHistory = history.0; hooks.traverseHistory = history.1 }
            }
            if !HydraStreamInteraction.legacy {
                // A script focus / blur: `:focus` and the keyboard (HydraStreamInteraction.swift).
                let bridge = core.bridge
                hooks.focus = { node, focused in
                    let gesture = bridge.hadRecentUserInput
                    nonisolated(unsafe) let n = node
                    HostHop.toMain { streamHost.value.interactionScriptFocus(n, focused: focused, userGesture: gesture) }
                }
            }
            if !HydraStreamInteraction.scriptSelectionLegacy {
                // Script `setSelectionRange` / `select()` on the focused field moves the native caret.
                hooks.textSelectionChanged = { node, revision in
                    nonisolated(unsafe) let n = node
                    HostHop.toMain { streamHost.value.interactionScriptSelection(n, revision: revision) }
                }
            }
            core.installGeometryHooks(&hooks, full: features, metricChecksOp: features, transformFromRects: features)
            if features { HydraStreamGeometry.installComputedDeclarations(&hooks, core: core) }   // HydraStreamGeometry.swift
            core.installScrollHooks(&hooks, scroller: scriptScroller)   // HydraStreamScroll.swift
            guard !core.abort.isRetired else { return }
            let page = HydraMainStall.js { JustPageHost(config: boxed.value, hooks: hooks) }
            core.page = page
            core.installFragmentScroll(page, scroller: scriptScroller)   // HydraStreamScroll.swift
            guard let ctx = page.context else { return }
            // document.elementFromPoint from the painter's hit regions (HydraPressables.swift; an earlier build).
            HydraPressables.installHitTest(ctx, core: core) { streamHost.value.attachedRenderView }
            if let images { core.images = images; images.attach(to: page) }
            page.installCanvasHost(abortToken: core.abort)   // <canvas> 2D and WebGL (stream-demo 3151dfe)
            HydraStreamInteraction.installPageEvents(page)   // hashchange / popstate reach window (HydraStreamInteraction.swift)
            HydraPageSelection.installStream(page) { streamHost.value.attachedRenderView }   // HydraTextSelection.swift
            if features {
                // Script `FontFace` loads and media elements' playback transport, as the browser installs them (their
                // fetches obey `config.networkPolicy`: HydraStreamEveryPage.swift).
                page.installFontHost(abortToken: core.abort)
                let input = core.bridge
                page.installMediaTransport(abortToken: core.abort) { input.hadRecentUserInput }
                HydraStreamViewport.installPageShims(page)   // HydraStreamViewport.swift: <dialog> methods
                HydraTopLayer.install(page, mutated: hooks.mutated, attributeMutation: hooks.attributeMutation)   // popovers, showModal
                HydraPressables.installVideoShim(ctx)   // getVideoPlaybackQuality / rVFC (HydraPressables.swift)
                HydraStreamFrames.install(page: page, core: core, userAgent: ua)
            }
            let loader = JustPageScriptLoader(page: page, fetcher: HTMLFetcher(), userAgent: ua)
            ctx.scriptLoader = loader.fetchClassic
            ctx.installModuleLoader(host: loader) { message in console.add("[warn] \(message)") }
            core.bridge.attach(to: page, exposesApp: !browsing) { console.add("[warn] " + $0) }
            ctx.scriptingEnabled = true
        }
    }

    /// Evaluates `source` in the page's Just realm (a host's JS console): `completion` gets the completion value as
    /// text, or "Error: …" for an exception, on main. `echo` adds `[input] source` and `[result] value` (or
    /// `[error] …`) to `console`. Nothing runs on a closed page (no completion). `HYDRADOM_STREAM_DEBUG=1` prints it.
    public func evaluate(_ source: String, echo: Bool = true, completion: ((String) -> Void)? = nil) {
        if echo { console.append("[input] " + source) }
        if Self.debug { print("[HydraStream] evaluate \(source.prefix(120))") }
        let done = UncheckedSend(completion)
        core.onPage { page in
            let result = page.evaluateConsoleInput(source)
            HostHop.toMain { [weak self] in
                guard let self else { return }
                if Self.debug { print("[HydraStream] evaluate -> \(result.prefix(200))") }
                if echo { self.console.append((result.hasPrefix("Error: ") ? "[error] " : "[result] ") + result) }
                done.value?(result)
                self.markDirty()
            }
        }
    }

    private func collectErrors(_ lines: [String]) {
        for l in lines where l.hasPrefix("[error] [Just] ") { scriptErrors.append(String(l.dropFirst("[error] [Just] ".count))) }
    }

    /// Switches the page between its light and dark styles (a full restyle).
    func setDark(_ dark: Bool) {
        let scheme: CSSViewport.ColorScheme = dark ? .dark : .light
        guard scheme != colorScheme else { return }
        colorScheme = scheme
        core.onPage { $0.setMediaPreferences(dark: dark) }
        let pipe = pipe
        pipe.onPipe { pipe.setColorScheme(scheme) }
        markDirty()
    }

    // MARK: Render

    func resize(_ newSize: CGSize) {
        guard newSize.width > 0, newSize != size else { return }
        size = newSize
        if ownsScroll { HydraStreamViewport.lastPageSize = newSize; seedSafeArea() }   // HydraStreamSafeArea.swift
        let (w, h) = HydraStreamViewport.innerSize(newSize)   // HydraStreamViewport.swift
        if HydraStreamViewport.debug { print("[HydraViewport] page area \(w)x\(h) owns scroll=\(ownsScroll) under home indicator=\(ownsScroll && HydraStreamViewport.viewportFillsBottomSafeArea)") }
        core.onPage { $0.updateViewport(width: w, height: h) }
        let pipe = pipe
        pipe.onPipe { pipe.resize(newSize) }
        markDirty()
    }

    func markDirtyForSafeArea() { markDirty() }

    private func markDirty() {
        if displayLink == nil {
            let link = CADisplayLink(target: HydraStreamTick(self), selector: #selector(HydraStreamTick.tick))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        if displayLink?.isPaused == true { displayLink?.isPaused = false }
        idleTicks = 0
    }

    fileprivate func tick() {
        ticks += 1
        if Self.debug, ticks % 30 == 0 { log("tick \(ticks) chunks=\(stats.chunks) paused=\(displayLink?.isPaused ?? true) inFlight=\(tickInFlight)") }
        // Stage 2: one tick at a time goes to the page thread, which renders between page tasks (a busy page
        // thread answers late; main just keeps vsyncing).
        guard !tickInFlight else { return }
        tickInFlight = true
        let pipe = pipe
        pipe.onPipe {
            let worked = pipe.tick()
            HostHop.toMain { [weak self] in
                guard let self else { return }
                self.tickInFlight = false
                // The link keeps running while content arrives (toggling it per chunk skipped vsyncs: a render
                // only landed when the producer stalled); it pauses after half a second with nothing new.
                if worked { self.idleTicks = 0 } else {
                    self.idleTicks += 1
                    if self.idleTicks > 30 { self.displayLink?.isPaused = true }
                }
            }
        }
    }

    private func log(_ s: @autoclosure () -> String) {
        if Self.debug { print("[HydraStream] " + s()) }
    }

    /// The page has a Just runtime (scripts on).
    var scriptsRunning: Bool { scriptsEnabled }
    /// A host-side change (a rejected edit put back) needs a new frame. Any thread: marks the pipeline where it runs.
    nonisolated func markDirtyFromHost(pipe: HydraStreamPipeline, node: HNode? = nil) {
        nonisolated(unsafe) let n = node
        pipe.onPipe { pipe.hostChanged(n); pipe.scriptChanged() }
        HostHop.toMain { [weak self] in self?.markDirty() }
    }
    func markDirtyFromHost(node: HNode? = nil) { markDirtyFromHost(pipe: pipe, node: node) }
    /// Web faces arrived (HydraStreamFonts.swift): relayout, full only if the layout generation moved.
    func markDirtyForFonts() {
        let pipe = pipe
        pipe.onPipe { pipe.scriptChanged() }
        markDirty()
    }

    func didPaint() {
        stats.paints += 1
        if !paintTimingSent { paintTimingSent = HydraPaintTiming.didPaint(core: core, contentful: frameContentful) }   // HydraPaintTiming.swift
        onPaint?(frame?.token ?? 0, frameContentful)
    }
}

// MARK: - The stream's parse, style and layout (stage 2: the page thread)

/// Everything of a stream page that reads or writes its tree: the tree builder, the incremental cascade, layout
/// and the geometry publish. Confined to one thread: the page thread when `HydraRenderThread.offMain` (serialized
/// with page JS, so its read batches never meet a page write and a forced flush is a plain call), main otherwise
/// (stage 1: the page thread waits in `mainSync` for `flushLayout`). Main talks to it with `onPipe`, it answers
/// with `toMain` messages.
nonisolated final class HydraStreamPipeline: @unchecked Sendable {
    enum Kind { case frame(FrameOut), dirty, loaded, ticked }
    struct FrameOut {
        let styles: [UUID: ResolvedStyle]
        let layout: CSSLayoutEngine.LayoutResult
        let viewport: CSSViewport
        let token: Int
        let contentful: Bool
        let contentHeight: CGFloat
        let renderTokens: [UUID: Int]
        /// The viewport's snap positions, computed here with the geometry (`snap.rootSnap`): main's fling snapping
        /// reads them instead of walking the tree (HydraStreamScroll.swift `rootSnapInfo`).
        var rootSnap: ScrollSnapInfo? = nil
    }
    struct Message: @unchecked Sendable { let kind: Kind; let stats: HydraStreamStats }

    let document: HNode
    private let baseURL: URL
    private let network: HydraNetworkPolicy
    private let core: HydraScriptCore
    private let stream: JustDocumentWriteParser
    private let scriptsEnabled: Bool
    private let userAgent: String
    private let scale: Double
    /// Main's receiver (set once, before the first message).
    nonisolated(unsafe) var toMain: (@MainActor @Sendable (Message) -> Void)?

    private(set) var stats = HydraStreamStats()
    private var finished = false
    /// A parser-inserted script is running on the page thread: the stream waits for its answer.
    private var scriptInFlight = false
    /// A parser script waiting for script-blocking sheets, and since when.
    private var scriptBlockedNode: HNode?
    private var scriptBlockedSince: CFTimeInterval?
    private var colorScheme: CSSViewport.ColorScheme
    private var size: CGSize = .zero
    private let measurer = CoreTextMeasurer()
    private var styles: [UUID: ResolvedStyle] = [:]
    /// The cascade of the current sheets (rebuilt when they change).
    private var resolver: StyleResolver?
    /// `@container` query containers as the last layout measured them (HydraStreamContainerQueries.swift).
    private var containerTable = ContainerQueryTable()
    private let containerSink = ContainerQuerySink()
    private var sheetSignature: Int?
    /// A resize / colour-scheme change waits for a full cascade: the sheet delta (unchanged sheets, 0 rules) must
    /// not swallow it (HydraStreamViewport.viewportRestyleLegacy).
    private var viewportRestyle = false
    /// The page area's overlap with the screen's unsafe edges (HydraStreamSafeArea.swift); nil = not a URL page.
    private(set) var rawSafeArea: CSSEdgeInsets?
    private var sheetsUseHas = false
    private var memo: CSSLayoutMemo?
    private var memoViewport: CGSize = .zero
    /// The incremental relayout's base and records (HydraStreamRelayout.swift).
    let relayout = HydraStreamRelayoutState()
    private var token = 0
    private var dirty = false
    private var layoutDirty = false
    private var hasFrame = false
    private var frameContentful = false
    private var scriptMutated: [UUID: HNode] = [:]
    /// `:hover` / `:active` / `:focus` / `:target` as the styles saw them (HydraStreamInteraction.swift).
    private let interaction = HydraStreamInteractionTracker()
    private var linkedSheets: [URL: String] = [:]
    private var requestedSheets = Set<URL>()
    /// The tail of the input since its last `<style` / `</style` (whether a sheet is half received).
    private var insideStyle = false
    private var scanTail = ""
    private var treeAdvanceMs = 0.0     // debug: time in the tree builder's `advance` alone
    private var treeAdvances = 0
    private var styleSplitMs = (signature: 0.0, affected: 0.0, cascade: 0.0)   // debug: where style time goes
    private(set) var heldTicks = 0
    private var cadence = RenderCadenceGate()
    /// Stage 2: how soon a tick may render again after an expensive render (HydraStreamCadence.swift).
    private var renderGap = HydraStreamRenderGap()
    /// `@import`s are fetched and the first paint waits for its sheets: every page since 2026-12-26 (a browser page only
    /// with `HYDRADOM_NONBROWSING_FEATURES_LEGACY=1`); the fetches obey `sheetPolicy` (HydraStreamEveryPage.swift).
    private let sheetFeatures: Bool
    /// The page's policy for `@import` fetches (nil on a browser page; `<link>` sheets check `network.allows`).
    private let sheetPolicy: (@Sendable (URL) -> Bool)?
    /// `<link>` sheets (and their imports) requested and not answered yet (render-blocking, browser pages).
    private var pendingSheets = 0
    private var firstSheetRequestAt: CFTimeInterval?
    private var importRoots = Set<Int>()
    /// `HYDRADOM_STREAM_IMPORTS_LEGACY=1`: browser pages skip `@import` (old: an imported sheet never applied).
    nonisolated static let importsLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_IMPORTS_LEGACY"] == "1"
        if on { print("[HydraStream] @import not fetched (HYDRADOM_STREAM_IMPORTS_LEGACY=1)") }
        return on
    }()
    /// `HYDRADOM_STREAM_RENDER_BLOCKING_LEGACY=1`: a browser page paints before its `<link>` sheets arrive (old: an
    /// unstyled first frame). Otherwise the first paint waits for them, at most `renderBlockingTimeout` (the
    /// browser's 3 s) after the first request.
    nonisolated static let renderBlockingLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_RENDER_BLOCKING_LEGACY"] == "1"
        if on { print("[HydraStream] first paint does not wait for sheets (HYDRADOM_STREAM_RENDER_BLOCKING_LEGACY=1)") }
        return on
    }()
    static let renderBlockingTimeout: CFTimeInterval = 3

    init(document: HNode, baseURL: URL, network: HydraNetworkPolicy, core: HydraScriptCore, scriptsEnabled: Bool,
         colorScheme: CSSViewport.ColorScheme, userAgent: String, scale: Double) {
        self.document = document
        self.baseURL = baseURL
        self.network = network
        self.core = core
        self.scriptsEnabled = scriptsEnabled
        self.colorScheme = colorScheme
        self.userAgent = userAgent
        self.scale = scale
        sheetFeatures = HydraStreamEveryPage.installs(browsing: network.isUnrestricted)
        sheetPolicy = network.isUnrestricted ? nil : network.allows
        stream = JustDocumentWriteParser(document: document, scriptingEnabled: scriptsEnabled)
    }

    /// Runs `body` on the pipeline's thread: the page thread in stage 2 (inline when already there), main in
    /// stage 1 (inline when already there). Fire and forget.
    func onPipe(_ body: @escaping @Sendable () -> Void) {
        if HydraRenderThread.offMain { HydraRenderThread.run(body) } else { HostHop.toMain { body() } }
    }

    private func send(_ kind: Kind) {
        let m = Message(kind: kind, stats: stats)
        guard let toMain else { return }
        HostHop.toMain { toMain(m) }
    }

    private func log(_ s: @autoclosure () -> String) {
        if HydraStreamPage.debug { print("[HydraStream] " + s()) }
    }

    @inline(__always) private func batched<T>(_ body: () -> T) -> T {
        HydraStreamPage.walkBatchLegacy ? body() : document.withReadBatch(body)
    }

    // MARK: Input

    func append(_ chunk: String) {
        guard !finished else { return }
        stats.chunks += 1
        stats.bytes += chunk.utf8.count
        trackStyleState(chunk)
        stream.write(chunk, atInsertionPoint: false)
        advance()
    }

    func finish() {
        guard !finished else { return }
        finished = true
        insideStyle = false
        stream.closeInput()
        advance()
    }

    private func trackStyleState(_ chunk: String) {
        // Keep the last few bytes so a tag split across chunks is still seen.
        let text = (scanTail + chunk).lowercased()
        if let open = text.range(of: "<style", options: .backwards) {
            let close = text.range(of: "</style", options: .backwards)
            insideStyle = close.map { $0.lowerBound < open.lowerBound } ?? true
        } else if text.range(of: "</style", options: .backwards) != nil {
            insideStyle = false
        }
        scanTail = String(text.suffix(8))
    }

    /// Runs the tree builder over what it has, stopping at a script until it ran (on the page thread).
    private func advance() {
        let t0 = CACurrentMediaTime()
        // Only a step in which the tree builder changed the tree makes the next layout full (HydraStreamParserRecord.swift).
        var built = HydraStreamParserRecord.legacy
        defer {
            stats.parseMs += (CACurrentMediaTime() - t0) * 1000
            dirty = true
            if built { relayout.parserSinceBase = true }
            else if HydraStreamRelayout.debug { print("[HydraRelayout] parser step built nothing") }
        }
        if scriptInFlight { return }
        while true {
            let a0 = HydraStreamPage.debug ? CACurrentMediaTime() : 0
            let v0 = built ? nil : HydraStreamParserRecord.version(document)
            let s0 = HydraStreamParserRecord.version(document)
            let progress = stream.advance()
            if !built, v0 == nil || HydraStreamParserRecord.version(document) != v0 { built = true }
            if s0 == nil || HydraStreamParserRecord.version(document) != s0 { core.parserChangedTree() }   // HydraStreamParserSync.swift
            if HydraStreamPage.debug { treeAdvanceMs += (CACurrentMediaTime() - a0) * 1000; treeAdvances += 1 }
            switch progress {
            case .inputNeeded:
                return
            case .script(let node):
                guard scriptsEnabled else { continue }
                if holdForScriptBlockingSheets(node) { return }   // waits for earlier sheets (below)
                if runParserScript(node) { return }   // paused until the page thread answers
            case .finished:
                log(String(format: "parse: %.2f ms in %d tree-builder advances, %.2f ms total parse (scripts %.2f ms)",
                           treeAdvanceMs, treeAdvances, stats.parseMs + (CACurrentMediaTime() - t0) * 1000, stats.scriptMs))
                log(String(format: "style so far: %.2f ms = sheet signature %.2f + affected nodes %.2f + cascade %.2f",
                           stats.styleMs, styleSplitMs.signature, styleSplitMs.affected, styleSplitMs.cascade))
                finishScripts()
                return
            }
        }
    }

    /// Hands a parser-inserted script to the page thread (prepare, then run it once it may). True when the stream
    /// must wait: the answer resumes it. Stage 2 (already on the page thread) and unthreaded, the script runs inline;
    /// stage 1, the answer comes back with `toMain`. A script that must wait for its source is retried every 5 ms,
    /// the stream held meanwhile.
    private func runParserScript(_ node: HNode) -> Bool {
        scriptInFlight = true
        final class Inline: @unchecked Sendable { var value = true }
        let inline = Inline()
        nonisolated(unsafe) let n = node
        let doc = UncheckedSend(document)
        let done: @Sendable (_ ran: Bool, _ ms: Double, _ errors: Int) -> Void = { [weak self] ran, ms, errors in
            guard let self else { return }
            self.onPipe {
                self.scriptInFlight = false
                self.stats.scriptMs += ms
                if ran { self.stats.scriptsRun += 1 }
                self.stats.scriptErrors = max(self.stats.scriptErrors, errors)
                if !inline.value { self.advance(); self.send(.dirty) }
            }
        }
        core.runParserScript(n, document: doc, done: done)
        inline.value = false
        return scriptInFlight
    }

    // MARK: Script-blocking style sheets (port of PageEngine's script-blocking wait, an earlier build)

    /// `HYDRADOM_STREAM_SCRIPT_BLOCKING_LEGACY=1`: a parser-inserted script runs while earlier `<link>` sheets are
    /// still loading (old). HTML (and WebKit, and the browser app with `sheetBlockingTimeout`): a parser-inserted
    /// script waits for the script-blocking style sheets before it, so its style / layout reads see the page's CSS; a
    /// social site's feed scripts after its body stylesheet measured an unstyled page.
    nonisolated static let scriptBlockingLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_SCRIPT_BLOCKING_LEGACY"] == "1"
        if on { print("[HydraStream] parser scripts do not wait for sheets (HYDRADOM_STREAM_SCRIPT_BLOCKING_LEGACY=1)") }
        return on
    }()
    /// The browser app's safety net (`HYDRADOM_SHEET_BLOCKING_TIMEOUT_MS`, default 20 s).
    nonisolated static let scriptBlockingTimeout: CFTimeInterval = {
        if let v = ProcessInfo.processInfo.environment["HYDRADOM_SHEET_BLOCKING_TIMEOUT_MS"], let ms = Double(v), ms > 0 { return ms / 1000 }
        return 20
    }()

    /// True when `node` must wait for sheets requested before it (it is run by `resumeScriptBlockedIfReady`).
    private func holdForScriptBlockingSheets(_ node: HNode) -> Bool {
        guard sheetFeatures, !Self.scriptBlockingLegacy else { return false }
        fetchNewSheets()   // request the sheets parsed so far
        guard pendingSheets > 0 else { scriptBlockedSince = nil; return false }
        let now = CACurrentMediaTime()
        let since = scriptBlockedSince ?? now
        guard now - since < Self.scriptBlockingTimeout else {
            log("script-blocking sheets: \(pendingSheets) still pending after \(Int(Self.scriptBlockingTimeout)) s, running the script")
            scriptBlockedSince = nil
            return false
        }
        scriptBlockedSince = since
        scriptBlockedNode = node
        scriptInFlight = true
        log("script waits for \(pendingSheets) sheets")
        let remaining = Self.scriptBlockingTimeout - (now - since)
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining + 0.01) { [weak self] in
            self?.onPipe { self?.resumeScriptBlockedIfReady() }
        }
        return true
    }

    /// A sheet answered (or the timeout passed): run the held script and parse on.
    private func resumeScriptBlockedIfReady() {
        guard let node = scriptBlockedNode else { return }
        let timedOut = scriptBlockedSince.map { CACurrentMediaTime() - $0 >= Self.scriptBlockingTimeout } ?? true
        guard pendingSheets <= 0 || timedOut else { return }
        log(String(format: "script-blocking sheets done after %.0f ms%@", (CACurrentMediaTime() - (scriptBlockedSince ?? 0)) * 1000,
                   timedOut ? " (timeout)" : ""))
        scriptBlockedNode = nil
        scriptBlockedSince = nil
        scriptInFlight = false
        if !runParserScript(node) { advance() }
        dirty = true
        send(.dirty)
    }

    private func finishScripts() {
        guard scriptsEnabled else { return }
        nonisolated(unsafe) let doc = document
        let core = core
        core.onPage { [weak self] page in
            guard let ctx = page.context else { return }
            page.pump()
            HydraStreamMedia.scriptsDidRun(document: doc, token: core.abort)
            page.setReadiness(.interactive)
            ctx.finishParsing(doc.host) {
                guard page.isOpen else { return }
                HydraMainStall.js {
                    let images = self?.core.images
                    images?.scanDocument(doc)
                    _ = page.fire("DOMContentLoaded", at: doc, bubbles: true)
                    HydraStreamFrames.parentParsed(core)
                    let finish: () -> Void = {
                        guard page.isOpen else { return }
                        page.setReadiness(.complete)
                        _ = page.fire("load", legacyTargetOverride: true)
                        page.showPageAfterLoad()
                        page.pump()
                    }
                    // The window `load` waits for the document's images (HydraPageImages.waitForDocumentImages). ...
                    // and for its frames (HydraStreamFrames.waitForFrames, as HydraPage). ... and for its stylesheets,
                    // which get `load` / `error` (HydraStreamLinkEvents.swift, the browser app
                    // waitForDocumentStylesheets).
                    let framesThenFinish: () -> Void = {
                        HydraStreamLinkEvents.waitForStylesheets(core, document: doc) { HydraStreamFrames.waitForFrames(core, document: doc, finish) }
                    }
                    if let images, !HydraPageImages.loadWaitLegacy { images.waitForDocumentImages(doc, framesThenFinish) }
                    else { framesThenFinish() }
                }
                let errors = page.errors.count
                guard let self else { return }
                self.onPipe {
                    self.stats.scriptErrors = errors
                    self.dirty = true
                    self.send(.loaded)
                }
            }
            page.pump()
        }
    }

    // MARK: State from main

    func setColorScheme(_ scheme: CSSViewport.ColorScheme) {
        colorScheme = scheme
        sheetSignature = nil
        viewportRestyle = true
        dirty = true
    }

    /// HydraStreamSafeArea.swift: the page area's insets (`seed` only before the view reported its frame).
    func setRawSafeArea(_ raw: CSSEdgeInsets, seed: Bool = false) {
        if seed, rawSafeArea != nil { return }
        guard raw != rawSafeArea else { return }
        rawSafeArea = raw
        dirty = true
        renderGap.urgent = true
    }

    func resize(_ newSize: CGSize) {
        // The same size again (main's initial guess, then the view's own size): nothing to restyle.
        // `HYDRADOM_STREAM_RENDER_GAP_LEGACY=1` keeps the old full sheet re-read.
        // Floating-point noise (382.00000000000006 vs 382.0 from two size sources) is the same size: it would
        // otherwise restyle, drop the layout memo and make the next layout full (`full(viewport)`).
        if !HydraStreamRenderGap.legacy, abs(newSize.width - size.width) < 0.01, abs(newSize.height - size.height) < 0.01 {
            return
        }
        if HydraStreamPage.debug { log("resize \(size.width)x\(size.height) -> \(newSize.width)x\(newSize.height)") }
        // A real size change: viewport units and media queries need a full cascade, not the sheet delta.
        if abs(newSize.width - size.width) > 0.01 || abs(newSize.height - size.height) > 0.01 {
            if HydraStreamViewport.debug { print("[HydraViewport] pipeline viewport \(size) -> \(newSize): full cascade") }
            viewportRestyle = true
        }
        // A sub-pixel settle of the first size guess (main's `initialPageSize`, then the view's own) is not worth
        // jumping the render gap for; a real resize is.
        let real = abs(newSize.width - size.width) >= 1 || abs(newSize.height - size.height) >= 1
        size = newSize
        sheetSignature = nil   // media queries: restyle in full
        dirty = true
        if real || HydraStreamRenderGap.legacy { renderGap.urgent = true }
    }

    /// A script (or a host-side restore) changed the DOM. Stage 2: the core's mutation hook on the page thread
    /// (no tree call here); stage 1: main's coalesced notice.
    func scriptChanged() {
        layoutDirty = true
        dirty = true
    }

    // MARK: Render

    /// The forced layout flush: a geometry read after a DOM change lays out now (stage 2: here, on the page thread;
    /// stage 1: main, while the page thread waits).
    func flushLayout() {
        guard layoutDirty || !hasFrame || core.needsLayout || readNeedsLayout else { return }
        render(forced: true)
    }

    /// A layout read before the first frame or after parsed / resized content lays out first, as the browser's
    /// `flushLayoutForGeometryRead`; not before a first paint that is waiting for its sheets (that would paint the
    /// page unstyled). HydraStreamViewport.swift; `HYDRADOM_STREAM_READ_FLUSH_LEGACY=1` = old (reads before the first
    /// frame answered 0).
    var readNeedsLayout: Bool {
        guard !HydraStreamViewport.readFlushLegacy, size.width > 0, dirty || layoutDirty || !hasFrame else { return false }
        if sheetFeatures, !hasFrame, pendingSheets > 0, let t = firstSheetRequestAt,
           CACurrentMediaTime() - t < Self.renderBlockingTimeout { return false }
        return true
    }

    /// One display-link tick: renders when something changed. Returns whether there was anything to do.
    func tick() -> Bool {
        // CSS animations: restyle the animated elements whose samples are stale (HydraStreamAnimations.swift).
        if hasFrame, !HydraStreamAnimations.legacy {
            if CSSAnimationTimeline.now() >= animationWakeAt { animationWakeAt = .infinity }
            let (stale, wake) = animations.take(document: document)
            if !stale.isEmpty {
                for n in stale { scriptMutated[n.id] = n; animationStale[n.id] = n }
                dirty = true
                layoutDirty = true
            } else if let wake { scheduleAnimationWake(wake) }
            // animationstart / animationiteration / animationend (HydraStreamStyleEvents.swift).
            if let eventWake = styleEvents.tickAnimations(document: document) { scheduleAnimationWake(eventWake) }
        }
        guard dirty else { return false }
        // A half-received sheet would flash unstyled or partially styled content: wait for its end tag.
        if insideStyle, hasFrame { heldTicks += 1; return true }
        // A browser page's first paint waits for its sheets (render-blocking), up to the timeout.
        if sheetFeatures, !hasFrame, !Self.renderBlockingLegacy {
            fetchNewSheets()
            if pendingSheets > 0, let t = firstSheetRequestAt, CACurrentMediaTime() - t < Self.renderBlockingTimeout {
                heldTicks += 1
                return true
            }
        }
        // Stage 1: a script's change waits for the page thread's task boundary (the browser's `RenderCadenceGate`;
        // see HydraPage.renderWhenOpen); the link asks again next frame. `HYDRADOM_RENDER_CADENCE=0` = no wait. Stage 2
        // runs between page tasks already.
        if !HydraRenderThread.offMain, layoutDirty, HostHop.threaded, RenderCadenceGate.enabled, !cadence.open() { return true }
        // Stage 2: an expensive render keeps the next tick render away for `factor` times its cost, so page JS
        // (React hydration) gets the thread between renders (HydraStreamCadence.swift).
        if HydraRenderThread.offMain, hasFrame, renderGap.holdTick() { heldTicks += 1; return true }
        render(forced: false)
        return true
    }

    /// The next animation wake already asked of main (a paused link sleeps through an `animation-delay`).
    private var animationWakeAt = Double.infinity
    private let animations = HydraStreamAnimations()
    /// CSS animation / transition events to the page (HydraStreamStyleEvents.swift).
    private lazy var styleEvents = HydraStreamStyleEvents { [core] node, animation, type, name, elapsed in
        core.postStyleEvent(node, animation: animation, type: type, name: name, elapsed: elapsed)
    }
    /// Animated elements restyled this frame whatever their attributes say (PageEngine's `forcedRestyleIDs`).
    private var animationStale: [UUID: HNode] = [:]
    private func scheduleAnimationWake(_ at: Double) {
        guard at < animationWakeAt - 0.0005, let toMain else { return }
        animationWakeAt = at
        let m = Message(kind: .dirty, stats: stats)
        let delay = max(0, at - CSSAnimationTimeline.now())
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { toMain(m) } }
    }

    private func render(forced: Bool) {
        guard size.width > 0 else { return }
        dirty = false
        layoutDirty = false
        let (seq, mutatedByScripts, renderTokens, structural, attributeNames) = core.takeMutationsWithKinds()
        scriptMutated.merge(mutatedByScripts) { a, _ in a }
        structurallyMutated.formUnion(structural)
        for (id, names) in attributeNames { mutatedAttributeNames[id, default: []].formUnion(names) }
        let r0 = CACurrentMediaTime()
        let viewport = CSSViewport(width: Double(size.width), height: Double(size.height), colorScheme: colorScheme,
                                   devicePixelRatio: scale)
        fetchNewSheets()
        if applySafeAreaInsets() { sheetSignature = nil; viewportRestyle = true }   // env(): HydraStreamSafeArea.swift

        // Style: full when the sheets changed, otherwise only what this frame added or scripts touched.
        let s0 = CACurrentMediaTime()
        var relayoutIn = relayoutInputs(mutated: scriptMutated, structural: structurallyMutated)
        var incAffected: (ids: Set<UUID>, nodes: [UUID: HNode])?
        let (signature, sheetText) = sheetsSignature()
        let s1 = CACurrentMediaTime()
        var s2 = s1
        var full = HydraStreamPage.styleFull || signature != sheetSignature
            || (sheetsUseHas && HydraStreamPage.hasFullCascadeLegacy) || styles.isEmpty
        // A sheet change (a retail site's CSS-in-JS appends <style> elements as components mount): restyle only the
        // elements a changed rule can reach (`StyleSheetDelta`, the browser's preciseSheetDeltaMarks), plus what
        // scripts touched; was a full cascade of the page (1-1.6 s on a retail site, inside a script's layout read).
        // `HYDRADOM_SHEET_DELTA_LEGACY=1` = full cascade on any sheet change (old).
        var deltaMarks: (Set<UUID>, [UUID: HNode])?
        if full, signature != sheetSignature, !HydraStreamPage.styleFull, !styles.isEmpty, !HydraStreamPage.sheetDeltaLegacy,
           !viewportRestyle || HydraStreamViewport.viewportRestyleLegacy,
           !(sheetsUseHas && HydraStreamPage.hasFullCascadeLegacy), let old = styledCollection,
           styledRegistry == CSSPropertyRegistry.shared.generation {
            let collection = CSSStyleSheetCollection(sheets: currentSheets(viewport))
            switch StyleSheetDelta.compute(from: old, to: collection) {
            case .full(let why):
                if HydraStreamPage.debug { log("sheet delta refused: \(why)") }
            case .delta(let d):
                if !d.features.isEmpty || d.rules == 0 || !d.wholeSelectors.isEmpty || !d.keyframeNames.isEmpty {
                    deltaMarks = batched { sheetDeltaMarks(d) }
                    full = false
                    sheetSignature = signature
                    sheetsUseHas = sheetText.contains(":has(")
                    resolver = StyleResolver(stylesheets: collection, viewport: viewport)
                    // New or changed @font-face rules change text metrics without changing any computed style: the
                    // layout memo would replay the old measurements (verify caught 14 boxes off), so lay out afresh.
                    if old.sheets.flatMap(\.fontFaces) != collection.sheets.flatMap(\.fontFaces) {
                        memo = nil
                        if HydraStreamPage.debug { log("sheet delta: @font-face changed, layout memo dropped") }
                    }
                    styledCollection = collection
                    if HydraStreamPage.debug { log("sheet delta: \(d.rules) rules -> \(deltaMarks?.0.count ?? 0) elements") }
                }
            }
        }
        if full {
            if HydraStreamPage.debug {
                print("[HydraStream] full cascade: sheets=\(signature != sheetSignature) has=\(sheetsUseHas) empty=\(styles.isEmpty)")
            }
            sheetSignature = signature
            viewportRestyle = false
            sheetsUseHas = sheetText.contains(":has(")
            let collection = CSSStyleSheetCollection(sheets: currentSheets(viewport))
            resolver = StyleResolver(stylesheets: collection, viewport: viewport)
            HydraStreamContainerQueries.adopt(&resolver, table: containerTable, sink: containerSink)
            styledCollection = collection
            styledRegistry = CSSPropertyRegistry.shared.generation
            styles = resolver!.resolveAll(root: document)
            relayout.documentOrder.invalidate()
            stats.fullCascades += 1
            interaction.noteFullCascade()
        } else {
            let mutatedSample = HydraStreamPage.debug ? scriptMutated.values.prefix(3).map { n in
                "\(n.tagName ?? "#\(n.nodeType)").\(n.attributes["class"]?.split(separator: " ").first ?? "")" }.joined(separator: ",") : ""
            let mutatedCount = scriptMutated.count
            var (ids, nodes) = affectedNodes()
            if let (dIDs, dNodes) = deltaMarks { ids.formUnion(dIDs); nodes.merge(dNodes) { a, _ in a } }
            let (iIDs, iNodes) = batched { interaction.marks(document: document, collection: styledCollection, signature: sheetSignature) }
            if !iIDs.isEmpty { ids.formUnion(iIDs); nodes.merge(iNodes) { a, _ in a } }
            if !animationStale.isEmpty {
                ids.formUnion(animationStale.keys); nodes.merge(animationStale) { a, _ in a }
            }
            s2 = CACurrentMediaTime()
            if HydraStreamPage.debug { log("affected \(ids.count) from \(mutatedCount) mutated [\(mutatedSample)]") }
            HydraStreamContainerQueries.adopt(&resolver, table: containerTable, sink: containerSink)
            if !ids.isEmpty, let resolver {
                resolver.resolveIncremental(root: document, styleMap: &styles, affectedNodeIDs: ids,
                                            affectedNodes: nodes, edit: relayoutIn.edit)
            }
            incAffected = (ids, nodes)
            relayoutNoteAttributes(&relayoutIn, lastStyled: lastStyledAttributes)
            stats.incrementalCascades += 1
        }
        if !HydraStreamPage.attributeSetsLegacy {
            // What the next attribute-only change compares with: the attributes each restyled element had now.
            batched {
                for n in scriptMutated.values where n.nodeType == .element { lastStyledAttributes[n.id] = n.attributes }
            }
        }
        scriptMutated.removeAll()
        animationStale.removeAll()
        structurallyMutated.removeAll()
        mutatedAttributeNames.removeAll()
        let s3 = CACurrentMediaTime()
        stats.styleMs += (s3 - s0) * 1000
        if HydraStreamPage.debug {
            styleSplitMs.signature += (s1 - s0) * 1000
            styleSplitMs.affected += (s2 - s1) * 1000
            styleSplitMs.cascade += (s3 - s2) * 1000
        }

        // transitionrun / start / end / cancel for what this cascade changed (HydraStreamStyleEvents.swift).
        styleEvents.afterCascade(document: document, styles: styles, candidates: full ? nil : incAffected?.nodes,
                                 fire: hasFrame)

        // Layout: the browser's incremental relayout (the subtree of the nearest layout boundary above what changed,
        // HydraStreamRelayout.swift) when the base allows it, otherwise a full pass with unchanged subtrees replayed
        // from the previous pass (CSSLayoutMemo).
        let l0 = CACurrentMediaTime()
        if memoViewport != size { memo = nil; memoViewport = size }
        let layoutFonts = WebFontRegistry.layoutGenerationNow
        var layoutMode = "full"
        var incremental: CSSLayoutEngine.LayoutResult?
        if !full, let inc = incAffected {
            (incremental, layoutMode) = relayoutTry(relayoutIn, affected: inc.ids, affectedNodes: inc.nodes, styles: styles,
                                                    viewport: viewport, size: size, measurer: measurer, memo: memo)
        }
        let lTry = CACurrentMediaTime()
        var layout: CSSLayoutEngine.LayoutResult
        if let incremental {
            layout = incremental
        } else {
            if incAffected != nil, HydraStreamPage.debug { layoutMode += String(format: " try=%.1f", (lTry - l0) * 1000) }
            layout = CSSLayoutEngine.computeLayoutSynchronously(
                root: document, styleMap: styles, viewport: viewport, textMeasurer: measurer,
                threadName: "HydraStream.layout", memo: memo, recordMemoFontGeneration: layoutFonts)
            memo = layout.memo
        }
        // `@container`: restyle what a container's measured size changes, lay out again (HydraStreamContainerQueries).
        if let settled = HydraStreamContainerQueries.settle(
            document: document, styles: &styles, resolver: &resolver, table: &containerTable, sink: containerSink,
            layout: layout, relayout: { [measurer, memo] st in
                CSSLayoutEngine.computeLayoutSynchronously(
                    root: document, styleMap: st, viewport: viewport, textMeasurer: measurer,
                    threadName: "HydraStream.layout", memo: memo, recordMemoFontGeneration: layoutFonts)
            }) {
            layout = settled
            memo = settled.memo
            incremental = nil
            layoutMode += " cq"
        }
        relayoutCommit(layout, incremental: incremental != nil, inputs: relayoutIn, affectedNodes: incAffected?.nodes ?? [:],
                       size: size, fontGeneration: layoutFonts, parserDone: finished && !scriptInFlight,
                       fullMs: (CACurrentMediaTime() - lTry) * 1000)
        if incremental == nil, finished, !scriptInFlight {   // the full commit just took a fresh child-list record
            HydraStreamRelayout.prune(&styles, attributes: &lastStyledAttributes, live: relayout.childIDLists,
                                      document: document)
        }
        let l1 = CACurrentMediaTime()
        stats.layoutMs += (l1 - l0) * 1000
        HydraMainStall.noteRender(styleNs: UInt64((s3 - s0) * 1e9), layoutNs: UInt64((l1 - l0) * 1e9))

        if HydraStreamPage.verify, !full { verifyAgainstFullCascade(layout: layout, viewport: viewport) }

        var snap = CSSOMViewGeometry.Snapshot()
        snap.rects = layout.rects
        snap.visualRects = layout.visualRects
        snap.inlinePaintBoxes = layout.inlinePaintBoxes
        snap.fixedNodeIDs = layout.fixedNodeIDs
        snap.styles = styles
        snap.viewport = CGSize(width: viewport.width, height: viewport.height)
        snap.rootSnap = HydraStreamScroll.rootSnap(document: document, layout: layout, styles: styles, viewport: snap.viewport)
        if HydraRenderThread.offMain {
            core.publishHere(snap, seq: seq)   // this thread's own geometry; the layout steps follow as a task
        } else {
            core.publish(snap, seq: seq)   // the page thread adopts it, then runs its layout steps
        }

        if !frameContentful { frameContentful = batched { Self.hasBodyText(document) } }
        hasFrame = true
        token &+= 1
        stats.renders += 1
        stats.nodes = styles.count
        let height = batched { Self.contentHeight(document, rects: layout.rects, styles: styles) }
        let ms = (CACurrentMediaTime() - r0) * 1000
        stats.maxRenderMs = max(stats.maxRenderMs, ms)
        var out = FrameOut(styles: styles, layout: layout, viewport: viewport, token: token,
                           contentful: frameContentful, contentHeight: height, renderTokens: renderTokens)
        out.rootSnap = snap.rootSnap
        send(.frame(out))
        renderGap.noteRender(start: r0, end: CACurrentMediaTime(), forced: forced)
        log(String(format: "render %d %@ %@ %.1f ms (%d styles) held=%d chunks=%d t=%.3f thread=%@ sig=%.1f affected=%.1f cascade=%.1f layout=%.1f pre=%.1f post=%.1f mode=%@", token, full ? "full" : "inc", forced ? "flush" : "tick", ms, styles.count, heldTicks, stats.chunks, CACurrentMediaTime(), Thread.isMainThread ? "main" : "page", (s1 - s0) * 1000, (s2 - s1) * 1000, (s3 - s2) * 1000, (l1 - l0) * 1000, (s0 - r0) * 1000, (CACurrentMediaTime() - l1) * 1000, layoutMode))
    }

    /// The document's laid-out height (the root element's box), for a view sized to its content.
    private static func contentHeight(_ document: HNode, rects: [UUID: CGRect], styles: [UUID: ResolvedStyle]) -> CGFloat {
        guard let html = document.children.first(where: { $0.nodeType == .element }), let r = rects[html.id] else { return 1 }
        var h = r.maxY
        if let body = html.children.first(where: { $0.tagName == "body" }), let b = rects[body.id] {
            h = max(h, b.maxY + (styles[body.id]?.margin.bottom ?? 0))
        }
        return max(1, ceil(h))
    }

    /// Whether the body holds non-white-space text outside `<style>` / `<script>` (FCP's text condition).
    private static func hasBodyText(_ document: HNode) -> Bool {
        var stack: [HNode] = [document]
        while let n = stack.popLast() {
            if n.tagName == "style" || n.tagName == "script" || n.tagName == "head" { continue }
            if n.nodeType == .text, let t = n.textContent, t.contains(where: { !$0.isWhitespace }) { return true }
            stack.append(contentsOf: n.children)
        }
        return false
    }

    /// Elements with no style yet, the nodes scripts changed (and their subtrees), and each new element's parent
    /// and previous element sibling (`:empty`, `:last-child`, `+`).
    private var structurallyMutated = Set<UUID>()
    /// The attributes scripts changed per node since the last render (Just's mutation records).
    private var mutatedAttributeNames: [UUID: Set<String>] = [:]
    /// Each element's attributes when it was last restyled after a script change (`HydraStreamInvalidation`).
    private var lastStyledAttributes: [UUID: [String: String]] = [:]
    private var styledCollection: CSSStyleSheetCollection?
    private var styledRegistry = -1
    /// The elements a sheet delta can restyle (the browser's preciseSheetDeltaMarks): unstyled ones, ones carrying a
    /// changed rule's subject feature, ones a feature-less changed selector matches, ones animating a changed
    /// @keyframes; a hidden subtree is not entered (it restyles when revealed).
    private func sheetDeltaMarks(_ delta: StyleSheetDelta.Delta) -> (Set<UUID>, [UUID: HNode]) {
        let keyframeNames = delta.keyframeNames
        func animatesChangedKeyframes(_ style: ResolvedStyle) -> Bool {
            guard !keyframeNames.isEmpty else { return false }
            if style.animations.contains(where: { keyframeNames.contains($0.name.lowercased()) }) { return true }
            for pseudo in [style.beforePseudo, style.afterPseudo] {
                if let p = pseudo, p.style.animations.contains(where: { keyframeNames.contains($0.name.lowercased()) }) { return true }
            }
            return false
        }
        var ids = Set<UUID>()
        var nodes: [UUID: HNode] = [:]
        var stack = [document]
        while let n = stack.popLast() {
            if n.nodeType == .element {
                let style = styles[n.id]
                if style == nil || delta.features.matches(n) || (style.map(animatesChangedKeyframes) ?? false)
                    || delta.wholeSelectors.contains(where: { CSSSelectorMatcher.matches($0, node: n) }) {
                    ids.insert(n.id); nodes[n.id] = n
                }
                if let style, style.display == .none { continue }
            }
            for c in n.children where c.nodeType == .element || c.nodeType == .document { stack.append(c) }
        }
        return (ids, nodes)
    }

    private func affectedNodes() -> (Set<UUID>, [UUID: HNode]) {
        // One read batch for the walk (Just's tree: one hold of its lock; a plain call on DOMNode).
        batched { affectedNodesUnbatched() }
    }
    private func affectedNodesUnbatched() -> (Set<UUID>, [UUID: HNode]) {
        var ids = Set<UUID>()
        var nodes: [UUID: HNode] = [:]
        func add(_ n: HNode) { if n.nodeType == .element, ids.insert(n.id).inserted { nodes[n.id] = n } }
        func addSubtree(_ n: HNode) {
            var stack = [n]
            while let c = stack.popLast() { add(c); stack.append(contentsOf: c.children) }
        }
        var stack: [HNode] = [document]
        let recordAttributes = !HydraStreamPage.attributeSetsLegacy && !HydraStreamPage.attributeRecordLegacy
        while let n = stack.popLast() {
            // The attributes an element is styled with, the first time the walk sees it unchanged (or new), so its
            // first class / id change restyles by the sets instead of its whole subtree.
            // `HYDRADOM_ATTRIBUTE_RECORD_LEGACY=1` = only nodes restyled after a script change are recorded.
            if recordAttributes, n.nodeType == .element, lastStyledAttributes.index(forKey: n.id) == nil,
               styles.index(forKey: n.id) == nil || scriptMutated.index(forKey: n.id) == nil {
                lastStyledAttributes[n.id] = n.attributes
            }
            if n.nodeType == .element, styles.index(forKey: n.id) == nil {
                add(n)
                if let p = n.parent {
                    add(p)
                    if let i = p.children.firstIndex(where: { $0 == n }) {
                        if let prev = p.children[..<i].last(where: { $0.nodeType == .element }) { add(prev) }
                    }
                }
            }
            stack.append(contentsOf: n.children)
        }
        var reachLog: [(Int, String)] = []
        func debugReach(_ n: HNode, _ how: String) {
            guard HydraStreamPage.debug else { return }
            reachLog.append((ids.count, "\(how):\(n.tagName?.lowercased() ?? "#\(n.nodeType)").\(n.attributeValue("class")?.split(separator: " ").first ?? "")"))
        }
        defer {
            if HydraStreamPage.debug, ids.count > 500 {
                var prev = 0, steps: [(Int, String)] = []
                for (c, l) in reachLog { steps.append((c - prev, l)); prev = c }
                let top = steps.sorted { $0.0 > $1.0 }.prefix(4).map { "\($0.1)+\($0.0)" }.joined(separator: " ")
                print("[HydraStream] reach \(ids.count): \(top) rest+\(ids.count - prev)")
            }
        }
        for n in scriptMutated.values {
            // An attribute-only change on an element styled before, with its attributes then known: the element plus
            // what the sheets' invalidation sets say the changed keys reach (the browser's keyed invalidation,
            // `attributeChangeScope` + `apply`). a retail site's Swiper writes `style` / `class` on 16 slides per
            // frame; each restyled its whole subtree (1 300+ elements, ~500 ms per script layout read).
            // `HYDRADOM_ATTRIBUTE_SETS_LEGACY=1` = every mutated node's subtree (old).
            if !HydraStreamPage.attributeSetsLegacy, n.nodeType == .element, !structurallyMutated.contains(n.id),
               styles.index(forKey: n.id) != nil, let old = lastStyledAttributes[n.id], let sets = resolver?.invalidationSets,
               HydraStreamPage.stateChangeLegacy || mutatedAttributeNames[n.id] != nil || old != n.attributes {
                HydraStreamInvalidation.attributeChange(n, old: old, sets: sets, styles: styles,
                                                        mark: add, includeSubtree: addSubtree)
                debugReach(n, "attr")
                continue
            }
            if !HydraStreamPage.attributeSetsLegacy, n.nodeType == .element, !structurallyMutated.contains(n.id),
               styles.index(forKey: n.id) != nil, let names = mutatedAttributeNames[n.id], let sets = resolver?.invalidationSets,
               HydraStreamInvalidation.attributeNamesChange(n, names: names, sets: sets, styles: styles,
                                                            mark: add, includeSubtree: addSubtree) {
                debugReach(n, "attrNames")
                continue
            }
            // A child-list / text change on a styled node: the new children are unstyled (the walk above takes
            // them); the node and what the structural sets reach from its children restyle, and a text change
            // restyles its parent only (`:empty`). Attribute changes in the same batch are covered when the old
            // attributes are known. `HYDRADOM_STRUCTURAL_SETS_LEGACY=1` = the node's whole subtree (old).
            if !HydraStreamPage.structuralSetsLegacy, structurallyMutated.contains(n.id), let sets = resolver?.invalidationSets {
                if n.nodeType == .element, styles.index(forKey: n.id) != nil {
                    HydraStreamInvalidation.childListChange(n, sets: sets, styles: styles,
                                                            oldChildIDs: relayout.base != nil && !HydraStreamRelayout.legacy ? relayout.childIDLists[n.id] : nil,
                                                            mark: add, includeSubtree: addSubtree)
                    if let old = lastStyledAttributes[n.id] {
                        HydraStreamInvalidation.attributeChange(n, old: old, sets: sets, styles: styles,
                                                                mark: add, includeSubtree: addSubtree)
                    } else if let names = mutatedAttributeNames[n.id],
                              !HydraStreamInvalidation.attributeNamesChange(n, names: names, sets: sets, styles: styles,
                                                                            mark: add, includeSubtree: addSubtree) {
                        addSubtree(n)
                    }
                    debugReach(n, "children")
                    continue
                }
                if n.nodeType == .text || n.nodeType == .comment {
                    if let p = n.parent { add(p) }
                    debugReach(n, "text")
                    continue
                }
            }
            if HydraStreamPage.debug, !structurallyMutated.contains(n.id), mutatedAttributeNames[n.id] == nil {
                log("state change on \(n.tagName ?? "#\(n.nodeType)"): subtree restyle")
            }
            addSubtree(n)
            debugReach(n, "subtree")
        }
        // `:has()` (a retail site, a search site): a change can flip a `:has()` on any ancestor, so the changed and new
        // nodes' ancestors restyle too (the browser's handling of anything inside `:has()`, StyleInvalidationSets).
        // Before, a sheet with `:has(` made every render a full cascade: a retail site re-cascaded the whole page for
        // each layout read its scripts made, held the page thread for seconds, and its lazy images never loaded.
        // `HYDRADOM_HAS_FULL_CASCADE_LEGACY=1` = a full cascade every render (old).
        if sheetsUseHas, !HydraStreamPage.hasFullCascadeLegacy {
            var seeds = Array(nodes.values)
            seeds.append(contentsOf: scriptMutated.values)
            var seen = Set<UUID>()
            for n in seeds {
                var cur = n.parent
                while let c = cur, seen.insert(c.id).inserted {
                    add(c)
                    cur = c.parent
                }
            }
        }
        // Following siblings a `+` / `~` selector reaches from a changed node (any key of it may have changed: the
        // stream keeps no attribute history, so every subject feature in `siblingCombinator` is a candidate).
        if !HydraStreamPage.siblingInvalidationLegacy, let sets = resolver?.invalidationSets {
            let sib = sets.siblingCombinator
            if !sib.siblings.isEmpty || !sib.siblingSubtrees.isEmpty {
                for n in scriptMutated.values where n.nodeType == .element {
                    var next = n.elementSibling(forward: true)
                    while let s = next {
                        if sib.siblings.matches(s) || styles.index(forKey: s.id) == nil { add(s) }
                        if !sib.siblingSubtrees.isEmpty {
                            var stack = [s]
                            while let c = stack.popLast() {
                                if sib.siblingSubtrees.matches(c) { add(c) }
                                stack.append(contentsOf: c.children.filter { $0.nodeType == .element })
                            }
                        }
                        next = s.elementSibling(forward: true)
                    }
                }
            }
        }
        return (ids, nodes)
    }

    /// The document's sheets in tree order (`HydraStaticPage.cascade`'s rules without `@import`: a streamed answer
    /// fetches nothing it was not allowed to).
    private func currentSheets(_ viewport: CSSViewport) -> [CSSStyleSheet] {
        if sheetFeatures, !Self.importsLegacy {   // HydraPage's list: each sheet's fetched @imports just before it
            return HydraStaticPage.sheets(document: document, baseURL: DocumentBaseURL.of(document, fallback: baseURL), viewport: viewport,
                                         linkedSheets: linkedSheets)
        }
        var sheets: [CSSStyleSheet] = []
        let baseURL = DocumentBaseURL.of(document, fallback: baseURL)
        document.forEachInTreeOrder { node in
            if node.tagName == "style" || node.tagName == "link",
               !HydraSheetImports.mediaMatches(node.attributeValue("media"), viewport: viewport) { return }
            if node.tagName == "style" {
                sheets.append(CSSParser.parse(CSSOMSheetOverrides.cssText(ofStyleElement: node), sourceURL: baseURL))
            } else if node.tagName == "link", let href = node.attributeValue("href"),
                      let u = URL(string: href, relativeTo: baseURL)?.absoluteURL, let text = linkedSheets[u] {
                sheets.append(CSSParser.parse(text, sourceURL: u))
            }
        }
        return sheets
    }

    /// The last signature and the state it was read in: the walk (every node; a retail site's inline CSS is large) ran
    /// on every render, about 20 ms of each. It is read again only when the parser added content, an override / adopted
    /// sheet changed, a linked sheet arrived, or a script touched a style / link element or one's parent.
    /// `HYDRADOM_SHEET_SIGNATURE_CACHE_LEGACY=1` = read every render (old).
    private var signatureCache: (sig: Int, text: String, overrides: UInt64, linked: Int, chunks: Int)?
    /// The style / link elements the last read found: one removed (its parent is what a removal reports, and it no
    /// longer lists the element) makes the next render read again.
    private var signatureSheetNodes: [HNode] = []
    private func sheetsSignature() -> (Int, String) {
        let overrides = CSSOMSheetOverrides.shared.generation
        if !HydraStreamPage.sheetSignatureCacheLegacy, let c = signatureCache, c.overrides == overrides,
           c.linked == linkedSheets.count, c.chunks == stats.chunks, finished,
           !batched({ scriptMutated.values.contains(where: Self.touchesSheets)
               || signatureSheetNodes.contains(where: { !HydraRenderView.isInDocumentOnTreeThread($0) }) }) {
            return (c.sig, c.text)
        }
        if HydraStreamPage.debug, let c = signatureCache {
            log("sheet signature re-read: overrides=\(c.overrides != overrides) linked=\(c.linked != linkedSheets.count) chunks=\(c.chunks != stats.chunks) finished=\(finished)")
        }
        let r = batched { sheetsSignatureUnbatched() }
        signatureCache = (r.0, r.1, overrides, linkedSheets.count, stats.chunks)
        signatureSheetNodes = signatureNodesFound
        return r
    }
    /// A script change that can alter the sheet set: a style / link element itself, a text child of one, or a parent
    /// whose children include one (an insertion or removal reports the parent).
    private static func touchesSheets(_ n: HNode) -> Bool {
        func isSheet(_ x: HNode) -> Bool { x.tagName == "style" || x.tagName == "link" || x.tagName == "base" }
        if isSheet(n) { return true }
        if let p = n.parent, isSheet(p) { return true }
        if n.children.contains(where: isSheet) { return true }
        return false
    }
    private var signatureNodesFound: [HNode] = []
    private func sheetsSignatureUnbatched() -> (Int, String) {
        var hasher = Hasher()
        var all = ""
        signatureNodesFound.removeAll(keepingCapacity: true)
        document.forEachInTreeOrder { node in
            if node.tagName == "style" || node.tagName == "link" || node.tagName == "base" { signatureNodesFound.append(node) }
            if node.tagName == "base" { hasher.combine(node.attributeValue("href")) }   // the sheets' URLs follow it
            if node.tagName == "style" {
                let t = CSSOMSheetOverrides.cssText(ofStyleElement: node)
                hasher.combine(t); all += t
            } else if node.tagName == "link" {
                hasher.combine(node.attributeValue("href")); hasher.combine(node.attributeValue("media"))
            }
        }
        hasher.combine(linkedSheets.count)
        if !HydraStaticPage.adoptedSheetsLegacy {   // document.adoptedStyleSheets
            let adopted = CSSOMSheetOverrides.shared.adoptedSheets(in: document)
            for a in adopted { hasher.combine(a.text); all += a.text }
        }
        return (hasher.finalize(), all)
    }

    private func fetchNewSheets() {
        batched {
            if HydraStreamSheetScan.canSkip(state: &sheetScan, finished: finished && !scriptInFlight, chunks: stats.chunks,
                                            overrides: CSSOMSheetOverrides.shared.generation, baseURL: baseURL,
                                            mutated: scriptMutated, structural: structurallyMutated) { return }
            fetchNewSheetsUnbatched()
        }
    }
    /// What the last whole-document sheet scan saw (HydraStreamSheetScan.swift).
    private var sheetScan = HydraStreamSheetScan.State()
    private func fetchNewSheetsUnbatched() {
        let imports = sheetFeatures && !Self.importsLegacy
        let baseURL = DocumentBaseURL.of(document, fallback: baseURL)   // `<base href>`; HydraPage does the same
        document.forEachInTreeOrder { node in
            if imports, node.tagName == "style" {
                let text = CSSOMSheetOverrides.cssText(ofStyleElement: node)
                if text.contains("@import") { fetchImports(of: text, base: baseURL) }
                return
            }
            guard node.tagName == "link",
                  (node.attributeValue("rel") ?? "").lowercased().split(separator: " ").contains("stylesheet"),
                  let href = node.attributeValue("href"),
                  let url = URL(string: href, relativeTo: baseURL)?.absoluteURL,
                  requestedSheets.insert(url).inserted else { return }
            guard network.allows(url) else {
                stats.blockedRequests += 1
                if JustPageHost.networkDebug { print("[JustNet] blocked stylesheet \(url.absoluteString)") }
                return
            }
            let ua = userAgent
            noteSheetRequested()
            Task.detached { [weak self] in
                let text = try? await HTMLFetcher().fetchStylesheet(url: url, userAgent: ua)
                guard let self else { return }
                self.onPipe {
                    self.pendingSheets -= 1
                    defer { self.resumeScriptBlockedIfReady() }
                    if HydraStreamPage.debug { self.log("sheet \(text == nil ? "failed" : "\(text!.utf8.count) bytes") \(url.absoluteString) pending=\(self.pendingSheets)") }
                    guard let text else { self.dirty = true; self.send(.dirty); return }
                    self.linkedSheets[url] = text
                    if imports, text.contains("@import") { self.fetchImports(of: text, base: url) }
                    self.dirty = true
                    self.send(.dirty)
                }
            }
        }
    }

    private func noteSheetRequested() {
        pendingSheets += 1
        if firstSheetRequestAt == nil { firstSheetRequestAt = CACurrentMediaTime() }
    }

    /// Fetches the `@import`s reachable from one sheet's text (once per text), HydraPage's `HydraSheetImports.fetchAll`.
    private func fetchImports(of text: String, base: URL) {
        var h = Hasher(); h.combine(text); h.combine(base)
        let policy = sheetPolicy
        guard importRoots.insert(h.finalize()).inserted,
              HydraSheetImports.imports(in: text, base: base).contains(where: { policy == nil || HydraSheetImports.allowed($0, policy!) })
        else { return }
        let ua = userAgent
        noteSheetRequested()
        Task.detached { [weak self] in
            let got = await HydraSheetImports.fetchAll(roots: [(text: text, base: base)], fetcher: HTMLFetcher(), userAgent: ua,
                                                       allowing: policy)
            guard let self else { return }
            self.onPipe {
                self.pendingSheets -= 1
                defer { self.resumeScriptBlockedIfReady() }
                self.log("imports of \(base.absoluteString): \(got.count) sheets")
                self.linkedSheets.merge(got) { a, _ in a }
                self.dirty = true
                self.send(.dirty)
            }
        }
    }

    private func verifyAgainstFullCascade(layout: CSSLayoutEngine.LayoutResult, viewport: CSSViewport) {
        // The same sheets the full path uses (HydraStaticPage.cascade misses script-built sheets).
        let fullStyles = StyleResolver(stylesheets: CSSStyleSheetCollection(sheets: currentSheets(viewport)), viewport: viewport)
            .resolveAll(root: document)
        let plain = CSSLayoutEngine.computeLayoutSynchronously(
            root: document, styleMap: fullStyles, viewport: viewport, textMeasurer: measurer,
            threadName: "HydraStream.verify")
        var bad = 0
        var shown = 0
        var byID: [UUID: HNode] = [:]
        if plain.rects.contains(where: { layout.rects[$0.key] != $0.value }) {
            var st: [HNode] = [document]
            while let c = st.popLast() { byID[c.id] = c; st.append(contentsOf: c.children) }
        }
        // HYDRADOM_FLUSH_VERIFY's rule: a box differs by more than 0.01 px; the topmost ones are shown (where it starts).
        func near(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) < 0.01 && abs(a.minY - b.minY) < 0.01 && abs(a.width - b.width) < 0.01 && abs(a.height - b.height) < 0.01
        }
        let differing = plain.rects.filter { e in layout.rects[e.key].map { !near($0, e.value) } ?? true }
            .sorted { $0.value.minY < $1.value.minY }
        for (id, r) in differing {
            bad += 1
            if shown < 4, let n = byID[id] {
                shown += 1
                print("[HydraStream] verify differs: <\(n.tagName ?? "?") class=\(n.attributes["class"]?.prefix(60) ?? "")> \(r) vs \(layout.rects[id].map { "\($0)" } ?? "nil")")
            }
        }
        if bad > 0 || fullStyles.count != styles.count {
            stats.verifyMismatches += 1
            print("[HydraStream] verify: \(bad) rects differ, styles \(styles.count) vs \(fullStyles.count)")
        }
    }
}

// MARK: - Parser-inserted scripts (page thread)

nonisolated extension HydraScriptCore {
    /// Prepares a parser-inserted script and runs it once it may (an external one waits for its source: the loop is
    /// pumped and the run retried every 5 ms). `done(ran, ms, errors)` runs on the page thread when it is over.
    func runParserScript(_ node: HNode, document: UncheckedSend<HNode>, done: @escaping @Sendable (Bool, Double, Int) -> Void) {
        nonisolated(unsafe) let n = node
        // Stage 2 (the stream's parser is on the page thread already): inline, as unthreaded.
        let body: @JeffJSHostActor @Sendable () -> Void = { [self] in
            guard let page, page.isOpen, !abort.isRetired, let ctx = page.context else { done(false, 0, 0); return }
            let s0 = CACurrentMediaTime()
            let blocking = HydraMainStall.js { () -> Bool in
                ctx.scriptCreatedByParser(n.host)
                return ctx.parserPrepareScript(n.host)
            }
            let ms = (CACurrentMediaTime() - s0) * 1000
            // An inline script runs inside prepare: a termination it left pending (time limit) would fail the next
            // script before its first statement. Report and clear it now (HydraHostBridge per-script budget).
            if !HydraHostBridge.perScriptBudgetLegacy, ctx.hasException { HydraMainStall.js { page.finishHostTask() } }
            guard blocking else { done(false, ms, page.errors.count); return }
            executeBlocking(page, ctx, document, spent: ms, done: done)
        }
        if HostHop.threaded, HostHop.onHostThread { JeffJSHostActor.assumeIsolated { body() } } else { HostHop.toHost(body) }
    }

    private func executeBlocking(_ page: JustPageHost, _ ctx: JustContext, _ document: UncheckedSend<HNode>, spent: Double,
                                 done: @escaping @Sendable (Bool, Double, Int) -> Void) {
        let s0 = CACurrentMediaTime()
        let ran = HydraMainStall.js { () -> Bool in
            guard ctx.executePendingParsingBlockingScript(in: document.value.host) else { return false }
            page.finishHostTask()
            return true
        }
        let ms = spent + (CACurrentMediaTime() - s0) * 1000
        if ran { done(true, ms, page.errors.count); return }
        let retry = DispatchWorkItem { [weak self] in
            JeffJSHostActor.assumeIsolated {
                guard let self, self.page === page, page.isOpen, !self.abort.isRetired else { done(false, ms, 0); return }
                HydraMainStall.js { page.pump() }
                self.executeBlocking(page, ctx, document, spent: ms, done: done)
            }
        }
        HostHop.hostAfter(.now() + 0.005, execute: retry)
    }
}

/// The display link's target (a `CADisplayLink` retains it; it holds the page weakly).
private final class HydraStreamTick: NSObject {
    weak var page: HydraStreamPage?
    init(_ page: HydraStreamPage) { self.page = page }
    @objc func tick() { MainActor.assumeIsolated { page?.tick() } }
}

/// Input from the renderer goes to the page's Just runtime as trusted events.
@MainActor
final class HydraStreamHost: HydraPageHost {
    nonisolated static let tapReplyLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_TAP_REPLY_LEGACY"] == "1"
        if on { print("[HydraStream] tap replies as before: tapped links load twice (HYDRADOM_STREAM_TAP_REPLY_LEGACY=1)") }
        return on
    }()
    weak var page: HydraStreamPage?
    /// The page view (HydraStreamInteraction.swift: script focus raises its keyboard, fragment scrolls).
    weak var attachedRenderView: HydraRenderView?
    init(page: HydraStreamPage) { self.page = page }

    func handleRendererTap(node: HNode, at point: CGPoint, completion: ((Bool) -> Void)?) {
        interactionTapBegan(node)   // :hover / :active (HydraStreamInteraction.swift)
        let tapped = node
        let completion: ((Bool) -> Void)? = { [weak self] handled in
            self?.interactionTapEnded(tapped)
            completion?(handled)
        }
        // No scripts: the renderer follows the link itself (old: `false`, so links did nothing).
        guard let page, page.scriptsRunning else {
            HydraFormControlPickers.present(for: node, host: self, view: attachedRenderView)   // HydraFormControlPickers.swift
            completion?(!Self.tapReplyLegacy); return
        }
        nonisolated(unsafe) let n = node
        let reply = UncheckedSend(completion)
        let base = page.baseURL
        let core = page.core
        HostHop.toHost { [weak page] in
            guard let script = core.page, script.isOpen, !core.abort.isRetired else {
                HostHop.toMain { reply.value?(false) }
                return
            }
            core.bridge.noteUserInput()
            let outcome = HydraMainStall.js { script.input.tap(n, at: point) }
            let link = outcome.link, allows = outcome.allowsHostDefault
            // A label of a text field gives the field the keyboard (HydraStreamInteraction.swift).
            let labeled = UncheckedSend(allows ? HydraStreamInteraction.labeledTextControl(for: n) : nil)
            HostHop.toMain {
                if let control = labeled.value { page?.host.focusLabeledControl(control) }
                // A date / color / file input opens its native picker after an uncanceled click (HydraFormControlPickers).
                if allows, let host = page?.host { HydraFormControlPickers.present(for: n, host: host, view: host.attachedRenderView) }
                if let link, allows, let url = URL(string: link, relativeTo: base)?.absoluteURL {
                    page?.onNavigate?(url)
                    // The renderer reads the reply as "follow the link yourself": the page already took it, so
                    // `false` (a `true` here loaded every tapped link twice). `HYDRADOM_STREAM_TAP_REPLY_LEGACY=1` = old.
                    reply.value?(HydraStreamHost.tapReplyLegacy)
                    return
                }
                // Just ran the click and its activation behaviour: a canceled click must not be followed by the
                // renderer either (old: `!allows`, so a prevented link click was followed).
                reply.value?(HydraStreamHost.tapReplyLegacy ? !allows : false)
            }
        }
    }

    /// Unthreaded: the page's answer, as before. On the page thread: the edit is shown at once (`true`) and undone if
    /// the page rejects it (a canceled keydown / beforeinput), the browser's optimistic edit
    /// (`PageEngine.handleRendererTextInput`): the control gets the page's value back and repaints.
    func handleRendererTextInput(node: HNode, key: String?, code: String?, data: String?, inputType: String?,
                                 value: String, selectionAfterEdit: NSRange?) -> Bool {
        guard let page, page.scriptsRunning else { return true }
        if implicitSubmission(node, key: key, inputType: inputType) { return false }   // HydraStreamInteraction.swift
        nonisolated(unsafe) let n = node
        if !HostHop.threaded {
            guard let script = page.core.page, script.isOpen else { return true }
            page.core.bridge.noteUserInput()
            return HydraMainStall.js {
                script.input.edit(n, key: key, code: code, data: data, inputType: inputType, value: value,
                                  selectionAfterEdit: selectionAfterEdit)
            }
        }
        editSequence &+= 1
        let sequence = editSequence
        pendingEdits[node.id] = sequence
        page.core.onPage { [weak self, weak page, core = page.core] script in
            core.bridge.noteUserInput()
            let allowed = script.input.edit(n, key: key, code: code, data: data, inputType: inputType, value: value,
                                            selectionAfterEdit: selectionAfterEdit)
            let restored = allowed ? nil : script.context?.formControlValue(n.host)
            HostHop.toMain {
                guard let self, self.pendingEdits[n.id] == sequence else { return }
                self.pendingEdits[n.id] = nil
                guard let restored, restored != value, let page else { return }
                // Keep a newer edit or a separate script write.
                let visible = n.attributeValue("value")
                guard visible == value || visible == restored else { return }
                if HydraStreamPage.debug { print("[HydraStream] edit rejected by the page: restored") }
                FormControlState.shared.setState(n, "value", restored)
                page.markDirtyFromHost()
            }
        }
        return true
    }
    private var editSequence: UInt64 = 0
    private var pendingEdits: [UUID: UInt64] = [:]
    func handleRendererTextSelection(node: HNode, range: NSRange, value: String, initial: Bool) {
        forwardTextSelection(node, range: range, value: value, initial: initial)   // HydraStreamInteraction.swift
    }
    func handleRendererFocusChange(node: HNode, focused: Bool) {
        interactionNativeFocus(node, focused: focused)   // :focus (HydraStreamInteraction.swift)
        nonisolated(unsafe) let n = node
        page?.core.onPage { $0.input.focus(n, focused: focused) }
        page?.keyboardFocusDidChange(node, focused: focused)   // HydraStreamViewport.swift
    }
    /// The user scrolled the page: the page sees it as Safari's (`window.scrollX/Y`, `documentElement.scrollTop`, a
    /// `scroll` event at the document, IntersectionObserver / lazy loaders re-checked on the next frame). Without it
    /// the page's scroll position stayed 0 and script lazy loaders (a retail site's product images) never loaded
    /// anything below the first screen. Coalesced: one page-thread task carries the latest offset.
    /// `HYDRADOM_STREAM_SCROLL_LEGACY=1` = the page never hears of scrolls (old).
    func handleRendererScroll(offset visualTop: CGPoint) {
        guard !HydraStreamPage.scrollLegacy, let page else { return }
        // A script scroll's own callback / a deferred script scroll catching up (HydraStreamScroll.swift).
        guard let visualTop = HydraStreamScroll.legacy ? visualTop : page.scriptScroller.filterNativeScroll(visualTop) else { return }
        postPageScroll(visualTop)
    }
    /// The page thread hears the page's scroll position (`handleRendererScroll`, a deferred script scroll's end).
    func postPageScroll(_ visualTop: CGPoint) {
        guard !HydraStreamPage.scrollLegacy, let page else { return }
        let first = scrollInbox.put(visualTop)
        guard first else { return }
        if HydraStreamPage.debug { print(String(format: "[HydraStream] post scroll %.0f t=%.3f", visualTop.y, CACurrentMediaTime())) }
        let inbox = scrollInbox, core = page.core
        core.onPage { p in
            guard let offset = inbox.take() else { return }
            if HydraStreamPage.debug { print(String(format: "[HydraStream] page thread scroll %.0f t=%.3f", offset.y, CACurrentMediaTime())) }
            JeffJSHostActor.assumeIsolated { core.geometry.rootScroll = offset }
            guard let window = p.context?.window else { return }
            guard window.viewport.scrollX != offset.x || window.viewport.scrollY != offset.y else { return }
            window.viewport.scrollX = offset.x
            window.viewport.scrollY = offset.y
            if HydraStreamPage.debug { print("[HydraStream] page scroll \(Int(offset.y))") }
            p.layoutDidChange()
            p.fire("scroll", at: p.config.document, bubbles: true)
            p.finishHostTask()
        }
    }
    private let scrollInbox = HydraScrollInbox()
    /// An overflow scroller (carousel) was swiped: its `scrollLeft/Top` move and a `scroll` event fires at it, as in
    /// the browser (`ScriptEngine.nativeElementScroll`). Same legacy switch as the page scroll.
    func handleRendererElementScroll(node: HNode, offset: CGPoint) {
        guard !HydraStreamPage.scrollLegacy, let page else { return }
        nonisolated(unsafe) let n = node
        let core = page.core
        core.onPage { p in
            guard JeffJSHostActor.assumeIsolated({ core.geometry.noteUserScroll(n, to: offset) }) else { return }
            p.layoutDidChange()
            p.queueElementScrollEvents(at: n, moved: true, finished: false)
            p.finishHostTask()
        }
    }
    func handleRendererTouchPhase(node: HNode, phase: Int, at point: CGPoint) {
        nonisolated(unsafe) let n = node
        page?.core.onPage { $0.input.dragTouch(n, phase: phase, at: point) }
    }
    /// An image whose box was laid out without its pixels (no size yet) decoded: lay out again (its natural size
    /// stamp lands first: in stage 2 both go to the page thread in order). `HYDRADOM_IMAGE_RELAYOUT_LEGACY=1` = no
    /// relayout (the image stayed 0 x 0 until something else changed).
    func handleImageDidDecode(node: HNode, eventKey: String?) {
        // The element's `load` / `error` (the browser app `ScriptEngine.noteImageSettled`; HydraPageImages.swift).
        if let eventKey, let core = page?.core, core.images != nil {
            nonisolated(unsafe) let n = node
            core.onPage { _ in core.images?.noteSettled(n, eventKey: eventKey) }
        }
        // The rect first: `tagName` is a tree read (a lock the page thread may hold), needed only for an empty box.
        guard !HydraPage.imageRelayoutLegacy, let page, let r = page.frame?.rects[node.id], r.width < 1 || r.height < 1,
              node.tagName == "img" else { return }
        if HydraStreamPage.debug { print("[HydraStream] image decoded into an empty box: relayout") }
        page.markDirtyFromHost(node: node)
    }
    func handlePageScale(_ scale: CGFloat, fit: CGFloat) {}
    func hydraDidPaint(document: HNode, rects: [UUID: CGRect]?, viewportSize: CGSize, scroll: CGPoint) {
        page?.didPaint()
    }
    var reportsTextSelection: Bool { !HydraStreamHost.selectionLegacy }
    var extendsUnderBottomChrome: Bool { HydraRenderView.packageHostsCoverBottomSafeArea }
    /// A stream page is one answer inside a chat's scroll view: the Metal view stays inside the page (2026-12-24;
    /// stationary over the chat it covered the rest of the chat in white and hid the text editor, so testFormState
    /// could not type). `HYDRADOM_STREAM_STATIONARY_LEGACY=1` = stationary (old). A page that owns the screen's scroll
    /// (`HydraStreamPage.ownsScroll`, the URL browser) keeps the Metal view stationary over its scroll view, as the
    /// browser's pages do: inside the scrolling page the async Metal view moved with the content and its picture caught
    /// up a frame later, so drags trailed the finger (a browser app build 2, 2026-12-24).
    /// `HYDRADOM_URL_STATIONARY_LEGACY=1` = inside the page for URL pages too.
    var allowsStationaryBackend: Bool {
        HydraRenderView.streamStationaryLegacy || (page?.ownsScroll == true && !HydraRenderView.urlStationaryLegacy)
    }
    func hydraWillShowNewDocument() {}
    func hydraViewDidAttach(_ view: HydraRenderView) {
        attachedRenderView = view
        view.tapHaptics = !HydraTapHaptics.legacy   // HydraTapHaptics.swift
        attachTextSelection(view)   // page-text selection <-> the page's Selection (HydraTextSelection.swift)
        HydraStreamInteractionTest.start(self)
        guard let page else { return }
        page.scriptScroller.view = view
        page.scriptScroller.reportVisibleTop = { [weak self] p in self?.postPageScroll(p) }
    }
    /// Stage 2: the renderer's tree writes (image stamps, build writes) run on the page thread with the pipeline.
    var treeWriter: ((@escaping @Sendable () -> Void) -> Void)? {
        HydraRenderThread.offMain ? { body in HydraRenderThread.run(body) } : nil
    }
    /// The renderer's writes (image stamps) on the pipeline's thread: the next relayout lays their boxes out.
    var treeWrote: (@Sendable (HNode) -> Void)? {
        guard let pipe = page?.pipe else { return nil }
        return { [weak pipe] node in pipe?.hostWrote(node) }
    }
}

/// A streaming HydraDOM page in a scroll view. `scrolls: false` sizes the view to its content instead (one
/// message in a chat list).
public struct HydraStreamView: View {
    @ObservedObject var page: HydraStreamPage
    let scrolls: Bool

    public init(page: HydraStreamPage, scrolls: Bool = true) {
        self.page = page
        self.scrolls = scrolls
    }

    private func renderer(width: CGFloat) -> some View {
        Group {
            if let f = page.frame {
                HydraRendererView(host: page.host, document: f.document, styleMap: f.styles, rects: f.rects,
                                  hints: f.hints, baseURL: f.baseURL, viewport: f.viewport, renderToken: f.token,
                                  renderTokens: f.renderTokens, onNavigate: { url in page.onNavigate?(url) },
                                  allowsNetworkURL: { [policy = page.network] url in policy.allows(url) })
                    .frame(width: width)
            }
        }
    }

    public var body: some View {
        if scrolls {
            GeometryReader { geo in
                ScrollView { renderer(width: geo.size.width) }
                    .modifier(HydraStreamScrollBehaviors(page: page))   // scrollend, pull to refresh, root snap (HydraStreamScroll.swift)
                    .onAppear { page.resize(geo.size) }
                    .onChange(of: geo.size) { _, new in page.resize(new) }
                    .streamPageSafeArea(page, geo)   // env(safe-area-inset-*): HydraStreamSafeArea.swift
            }
            .streamPageFillsBottomSafeArea(page.ownsScroll)   // HydraStreamViewport.swift
            .streamPageIgnoresKeyboard(page.ownsScroll)   // HydraStreamViewport.swift
        } else {
            GeometryReader { geo in
                // A view that always exists: `renderer` is empty until the first frame, and an empty view never
                // appears, so the page never learned its width and never rendered.
                ZStack(alignment: .top) { Color.clear; renderer(width: geo.size.width) }
                    .onAppear { page.resize(CGSize(width: geo.size.width, height: 600)) }
                    .onChange(of: geo.size.width) { _, w in page.resize(CGSize(width: w, height: 600)) }
            }
            .frame(height: page.contentHeight)
        }
    }
}

// MARK: Inspection (the demo's checks and tests)

extension HydraStreamPage {
    private func element(id: String) -> HNode? {
        var stack: [HNode] = [document]
        while let n = stack.popLast() {
            if n.nodeType == .element, n.attributeValue("id") == id { return n }
            stack.append(contentsOf: n.children.reversed())
        }
        return nil
    }

    /// The text of the element with this id (its descendants' text in tree order), nil when absent.
    public func text(ofElementID id: String) -> String? {
        guard let e = element(id: id) else { return nil }
        var out = ""
        var stack: [HNode] = [e]
        while let n = stack.popLast() {
            if n.nodeType == .text { out += n.textContent ?? "" }
            stack.append(contentsOf: n.children.reversed())
        }
        return out
    }

    /// A form control's current value (what the user typed, else its initial value).
    public func controlValue(ofElementID id: String) -> String? {
        guard let e = element(id: id) else { return nil }
        return e.attributeValue("value")   // the control's state lives in `attributes` (FormControlState shadows the content attribute)
    }

    /// Types `value` into a control the way the renderer's text editor reports it (beforeinput / input).
    @discardableResult
    public func simulateUserEdit(elementID id: String, value: String) -> Bool {
        guard let e = element(id: id) else { return false }
        host.handleRendererFocusChange(node: e, focused: true)
        let ok = host.handleRendererTextInput(node: e, key: nil, code: nil, data: value, inputType: "insertReplacementText",
                                              value: value, selectionAfterEdit: nil)
        markDirtyFromHost()
        return ok
    }

    /// Taps the first `<button>` with this text, as the renderer reports a tap at its centre.
    @discardableResult
    public func simulateTap(buttonText: String) -> Bool {
        var stack: [HNode] = [document]
        while let n = stack.popLast() {
            if n.tagName == "button", let r = frame?.rects[n.id] {
                var text = ""
                var inner: [HNode] = [n]
                while let c = inner.popLast() {
                    if c.nodeType == .text { text += c.textContent ?? "" }
                    inner.append(contentsOf: c.children.reversed())
                }
                if text.trimmingCharacters(in: .whitespacesAndNewlines) == buttonText {
                    host.handleRendererTap(node: n, at: CGPoint(x: r.midX, y: r.midY), completion: nil)
                    markDirtyFromHost()
                    return true
                }
            }
            stack.append(contentsOf: n.children.reversed())
        }
        return false
    }

    /// For touch tests: the page's height, each button's centre and the visible text, on one line.
    public var testState: String {
        var buttons: [String] = []
        var images: [String] = []
        var links: [String] = []
        var fields: [String] = []
        var text = ""
        var stack: [HNode] = [document]
        while let n = stack.popLast() {
            if n.tagName == "style" || n.tagName == "script" || n.tagName == "head" { continue }
            if n.nodeType == .text { text += (n.textContent ?? "") + " " }
            if n.tagName == "button", let r = frame?.rects[n.id] { buttons.append("\(Int(r.midX)),\(Int(r.midY))") }
            if n.tagName == "img", let r = frame?.rects[n.id] { images.append("\(Int(r.width))x\(Int(r.height))") }
            if n.tagName == "a", n.attributeValue("href") != nil, let r = frame?.rects[n.id], r.width > 0 {
                links.append("\(Int(r.midX)),\(Int(r.midY))")
            }
            if n.tagName == "input" || n.tagName == "textarea", let r = frame?.rects[n.id], r.width > 0 {
                fields.append("\(Int(r.midX)),\(Int(r.midY))")
            }
            stack.append(contentsOf: n.children.reversed())
        }
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let imgs = images.isEmpty ? "" : " imgs=" + images.joined(separator: ";")
        // Links and text fields (page points), for the URL tests; left out when the page has none.
        let more = (links.isEmpty ? "" : " links=" + links.prefix(12).joined(separator: ";"))
            + (fields.isEmpty ? "" : " fields=" + fields.prefix(12).joined(separator: ";"))
        return "height=\(Int(contentHeight)) buttons=\(buttons.joined(separator: ";"))\(imgs)\(more) text=\(words)"
    }

    /// The document's laid-out height (the root element's box), for a view sized to its content (measured with the
    /// frame, where the tree is read).
    var contentHeight: CGFloat { frame == nil ? 1 : laidOutHeight }
}
#endif

// Stream-page only like the rest of this file (it was outside the condition: the browser app's Debug build,
// which has no HYDRADOM_ENGINE_JUST and so no Foundation import here, failed on it).
#if canImport(UIKit) && !os(watchOS)
/// The latest native scroll offset for the page thread: `put` says whether a task must be posted.
nonisolated final class HydraScrollInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: CGPoint?
    private var postedAt: CFTimeInterval = 0
    /// True when a task must be posted: none is pending, or the pending one was dropped (the page was not open
    /// yet: `onPage` drops work silently, which left the offset set and every later scroll unposted).
    func put(_ p: CGPoint) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        let post = offset == nil || now - postedAt > 0.25
        offset = p
        if post { postedAt = now }
        return post
    }
    func take() -> CGPoint? { lock.lock(); defer { lock.unlock() }; let p = offset; offset = nil; return p }
}
#endif
