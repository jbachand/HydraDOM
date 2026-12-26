#if canImport(UIKit) && !os(watchOS)
import Combine
import Foundation
import Just
import SwiftUI
import UIKit

// MARK: - HydraPage: a URL loaded by the HydraDOM package (2026-12-22)
//
// The package's own page loader, independent of the browser's `PageEngine`:
//   1. fetch the document (`HTMLFetcher`, the renderer's HTTP cache, `DeviceProfile.active.userAgent`, which is
//      HydraDOM's WebView identity unless the host app picks `.safari`) and parse it (`HTMLParser`);
//   2. fetch every `<link rel=stylesheet>` in parallel, then the `@import`s of those sheets and of `<style>` text
//      (`HydraSheetImports`, up to 4 levels; a sheet's imports cascade just before its own rules);
//   3. paint once, then run the page's scripts on Just (`JustPageHost`: window realm, timers, fetch, storage,
//      cookies) with Just's own HTML script model, as the browser does (`ScriptEngine.initializeJust`): every
//      `<script>` is replayed through `scriptCreatedByParser` / `parserPrepareScript`, so classic, `async`, `defer`
//      and `type=module` scripts (with their import graph, `JustPageScriptLoader`) run in HTML order; then
//      DOMContentLoaded, pending async scripts (5 s cap), load, and the event loop, on the page thread
//      (`HydraPageThread.swift`: `HydraScriptCore`; main with `HYDRADOM_PAGE_THREAD_LEGACY=1` or on DOMNode);
//   4. cascade the sheets in tree order (a `media` list or `@import` condition that does not match the viewport is
//      left out, re-checked on resize), lay out, and publish a frame; a script's DOM change re-renders on the next main-queue turn.
// `<iframe>`s: the shared `NestedBrowsingContextStore` loads each frame (src / srcdoc), `HydraRenderView` paints
// it, a same-origin frame's scripts run in its own Just realm (`JustPageFrameHost`), and the frames delay `load`.
// `document.write` from a parser-run script inserts after the script (Just's parser-write model over the parsed
// tree). Gaps (next): one page at a time (the frame store is process-wide), no images' load-event delay, no
// navigation (links call `onNavigate`, which the host decides). Switches: `HYDRADOM_PAGE_SCRIPTS=0` (no scripts),
// `HYDRADOM_PAGE_IMPORTS=0` (no `@import`), `HYDRADOM_PAGE_MEDIA_LEGACY=1` (only `print` media evaluated),
// `HYDRADOM_PAGE_FRAMES=0` (iframes paint empty), `HYDRADOM_PAGE_DEBUG=1` (prints `[HydraPage]` lines, with the
// script phases' times).
//
// Layout reads (2026-12-22): script geometry reads (offset* / client* / scroll*, getBoundingClientRect,
// getClientRects, offsetParent, IntersectionObserver / ResizeObserver boxes, getComputedStyle values) answer from a
// `CSSOMViewGeometry` fed after every layout, the same class the browser uses. A read after a script changed the DOM
// first lays out again (the forced layout flush): the page thread waits in `HostHop.mainSync` while main renders,
// as in the browser; a read with no script change since the published layout answers on the page thread.
// `HYDRADOM_PAGE_GEOMETRY=0` = no layout hooks (reads answer 0, the first cut's behaviour).
//
// Render off main (stage 2, `HydraRenderThread.offMain`): steps 3-4's cascade and layout are `HydraPageRenderer`'s,
// on the page thread between page tasks (a script change schedules it, at most one per display frame); a forced
// flush runs it inline in the read, and main only takes the finished frame. `HYDRADOM_RENDER_OFF_MAIN_LEGACY=1` =
// `render()` on main (stage 1).

/// One rendered frame of a `HydraPage`.
struct HydraPageFrame {
    let document: HNode
    let styles: [UUID: ResolvedStyle]
    let rects: [UUID: CGRect]
    let hints: RendererLayoutHints
    let viewport: CSSViewport
    let baseURL: URL
    let token: Int
    /// Per-node script-change counts (`HydraScriptCore.mutationState`): the renderer's `renderTokens`.
    var renderTokens: [UUID: Int] = [:]
}

@MainActor
final class HydraPage: ObservableObject {
    nonisolated static let scriptsEnabled = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_SCRIPTS"] != "0"
    nonisolated static let debug = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_DEBUG"] == "1"
    nonisolated static let framesEnabled = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_FRAMES"] != "0"
    nonisolated static let geometryEnabled = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_GEOMETRY"] != "0"
    /// `HYDRADOM_IMAGE_RELAYOUT_LEGACY=1`: an image decoded into a box laid out without its pixels does not lay the
    /// page out again (HydraPage and HydraStreamPage; the image stayed 0 x 0 until something else changed).
    nonisolated static let imageRelayoutLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_RELAYOUT_LEGACY"] == "1"
        if on { print("[HydraPage] no relayout when an image decodes (HYDRADOM_IMAGE_RELAYOUT_LEGACY=1)") }
        return on
    }()

    @Published private(set) var frame: HydraPageFrame?
    @Published private(set) var failure: String?
    /// Console lines from the page (level, text); the host may show them.
    @Published private(set) var console: [String] = []

    let host = HydraStaticHost()
    private var document: HNode?
    /// Owns the tree `document` lives in (Just's tree; nil for JeffJS's).
    private var treeOwner: AnyObject?
    private var baseURL: URL?
    private var size: CGSize = .zero
    private var colorScheme: CSSViewport.ColorScheme = .light
    /// Fetched `<link>` sheet text by absolute URL (kept across re-renders).
    private var linkedSheets: [URL: String] = [:]
    private var renderQueued = false
    /// A script changed the DOM since the last layout (a geometry read lays out first).
    private var layoutDirty = false
    /// The page-thread half: the Just runtime and the geometry its reads answer from. Its abort token is retired when
    /// this page is left, so a late frame callback cannot touch the next page's frames.
    private var core = HydraScriptCore()
    private var abort: AbortToken { core.abort }
    private(set) var forcedLayouts = 0
    private var token = 0
    private var loadTask: Task<Void, Never>?
    /// Stage 2: the page-thread render pass of the current load (nil until its sheets are in, and in stage 1).
    private var renderer: HydraPageRenderer?

    init() {
        HydraPageThread.configure()
        HydraRenderThread.announce()
        core.flushOnMain = { [weak self] in self?.flushLayout() }
        host.onImageDecoded = { [weak self] node in self?.imageDecoded(node) }
    }

    /// An image decoded; its natural-size stamp is already written (stage 2: posted to the page thread before this).
    /// A box laid out without its pixels lays out again, through the render request path of the mode.
    private func imageDecoded(_ node: HNode) {
        // The rect first: `tagName` is a tree read (a lock the page thread may hold), needed only for an empty box.
        guard !Self.imageRelayoutLegacy, let r = frame?.rects[node.id], r.width < 1 || r.height < 1,
              node.tagName == "img" else { return }
        log("image decoded into an empty box: relayout")
        if let renderer {
            HydraRenderThread.run { renderer.requestRender() }
        } else {
            layoutDirty = true
            scheduleRender()
        }
    }

    // As HydraStreamPage: the last release can come from the page thread; an isolated deinit hops to main.
    isolated deinit { core.shutdown() }

    // MARK: Load

    func load(_ url: URL, size: CGSize, dark: Bool) {
        self.size = size
        colorScheme = dark ? .dark : .light
        loadTask?.cancel()
        core.shutdown()
        core = HydraScriptCore()
        core.flushOnMain = { [weak self] in self?.flushLayout() }
        renderer = nil
        host.treeWriter = nil
        loadTask = Task { [weak self] in await self?.run(url) }
    }

    func resize(_ newSize: CGSize) {
        guard newSize != size, newSize.width > 0 else { return }
        size = newSize
        let w = Int(newSize.width), h = Int(newSize.height)
        if HydraRenderThread.offMain, renderer == nil { return }   // stage 2, sheets still loading: the renderer takes `size`
        if let renderer {   // stage 2: the viewport and the relayout on the page thread, in that order
            let core = core
            HydraRenderThread.run {
                if let page = core.page, page.isOpen { HydraMainStall.js { page.updateViewport(width: w, height: h) } }
                renderer.size = newSize
                renderer.render(forced: false)
            }
            return
        }
        core.onPage { $0.updateViewport(width: w, height: h) }
        scheduleRender()
    }

    private func log(_ s: @autoclosure () -> String) {
        if Self.debug { print("[HydraPage] " + s()) }
    }

    private func run(_ url: URL) async {
        let t0 = CFAbsoluteTimeGetCurrent()
        let ua = DeviceProfile.active.userAgent
        let fetcher = HTMLFetcher()
        do {
            let (html, finalURL) = try await fetcher.fetchWithFinalURL(url: url, userAgent: ua)
            if Task.isCancelled { return }
            let parsed = HydraParse.parse(html, scriptingEnabled: Self.scriptsEnabled)   // HYDRADOM_PARSER
            let doc = parsed.document
            let base = DocumentBaseURL.of(doc, fallback: finalURL)
            document = doc; treeOwner = parsed.owner; baseURL = base
            log("document \(finalURL.absoluteString) \(html.utf8.count) bytes, base \(base.absoluteString)")

            // Linked sheets in parallel, then their @imports (and those of <style> text).
            var linkURLs: [URL] = []
            var inlineCSS: [String] = []
            doc.forEachInTreeOrder { node in
                if node.tagName == "link" {
                    let rel = (node.attributeValue("rel") ?? "").lowercased().split(separator: " ")
                    if rel.contains("stylesheet"), !rel.contains("alternate"),
                       let href = node.attributeValue("href"), let u = URL(string: href, relativeTo: base)?.absoluteURL {
                        linkURLs.append(u)
                    }
                } else if node.tagName == "style" {
                    inlineCSS.append(CSSOMSheetOverrides.cssText(ofStyleElement: node))
                }
            }
            var sheets = await Self.fetchSheets(linkURLs, fetcher: fetcher, userAgent: ua)
            if HydraSheetImports.enabled {
                let roots = linkURLs.compactMap { u in sheets[u].map { (text: $0, base: u) } } + inlineCSS.map { (text: $0, base: base) }
                sheets.merge(await HydraSheetImports.fetchAll(roots: roots, fetcher: fetcher, userAgent: ua)) { a, _ in a }
            }
            linkedSheets = sheets
            log("sheets \(sheets.count) (\(linkURLs.count) linked)")
            if Task.isCancelled { return }
            // <iframe>s: the process-wide nested browsing-context store loads each frame's document (src / srcdoc);
            // HydraRenderView paints them (HydraFrameLayouts) and repaints when one changes. One page at a time.
            if HydraPage.framesEnabled {
                NestedBrowsingContextStore.shared.reset(url: finalURL, baseURL: base, userAgent: ua)
                NestedBrowsingContextStore.shared.startFrames(in: doc)
            }
            if HydraRenderThread.offMain {
                // Stage 2: style and layout belong to the page thread from here on; the first paint is its first job.
                let r = HydraPageRenderer(core: core, document: doc, baseURL: base, linkedSheets: sheets, size: size,
                                          colorScheme: colorScheme) { [weak self] out in self?.receive(out) }
                renderer = r
                core.flushOnPage = { [weak r] in r?.flush() }
                core.onMutation = { [weak r] in r?.scheduleRender() }
                host.treeWriter = { body in HydraRenderThread.run(body) }
                HydraRenderThread.run { r.render(forced: false) }
            } else {
                render()   // first paint before scripts run
            }

            if Self.scriptsEnabled { await runScripts(document: doc, url: finalURL, fetcher: fetcher, userAgent: ua) }
            if let r = renderer { HydraRenderThread.run { r.render(forced: false) } } else { render() }
            log(String(format: "loaded in %.0f ms", (CFAbsoluteTimeGetCurrent() - t0) * 1000))
            HydraMainStall.mark("loaded")
        } catch {
            failure = "\(error.localizedDescription)"
            log("failed: \(error)")
        }
    }

    nonisolated static func fetchSheets(_ urls: [URL], fetcher: HTMLFetcher, userAgent: String) async -> [URL: String] {
        await withTaskGroup(of: (URL, String?).self) { group in
            for u in Set(urls) { group.addTask { (u, try? await fetcher.fetchStylesheet(url: u, userAgent: userAgent)) } }
            var out: [URL: String] = [:]
            for await (u, text) in group { if let text { out[u] = text } }
            return out
        }
    }

    private func runScripts(document doc: HNode, url: URL, fetcher: HTMLFetcher, userAgent: String) async {
        var config = JustPageHost.Config(document: doc, url: url, userAgent: userAgent)
        config.viewportWidth = Double(size.width)
        config.viewportHeight = Double(size.height)
        config.devicePixelRatio = Double(UIScreen.main.scale)
        config.prefersDark = colorScheme == .dark
        // Page -> main: console lines and DOM-change notices, coalesced (inline when the page runs on main).
        let console = MainBatch<String>(inlineWhenMain: true) { [weak self] lines in
            self?.console.append(contentsOf: lines)
            if Self.debug { for l in lines { print("[HydraPage] console " + l) } }
        }
        let mutations = MainBatch<Int>(inlineWhenMain: true) { [weak self] items in
            guard let self else { return }
            self.mutationsSinceRender += items.count
            if self.renderer != nil { return }   // stage 2: the page thread renders on its own
            // Already laid out by a forced flush the page asked for after these changes: nothing to do.
            guard self.core.needsLayout || HydraScriptCore.mutationNoticeLegacy else { return }
            self.layoutDirty = true; self.scheduleRender()
        }
        let log: @Sendable (String) -> Void = { s in if HydraPage.debug { print("[HydraPage] " + s) } }
        await core.runPageScripts(config: UncheckedSend(config), fetcher: fetcher, userAgent: userAgent,
                                  console: console, mutations: mutations, log: log)
    }

    // MARK: Layout reads

    /// The forced layout flush: a geometry read after a DOM change lays out now (main; the page thread waits).
    private func flushLayout() {
        guard layoutDirty || core.needsLayout else { return }
        forcedLayouts += 1
        render()
    }

    // MARK: Render

    private func scheduleRender() {
        guard !renderQueued else { return }
        renderQueued = true
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.renderWhenOpen() } }
    }

    /// The browser's rendering opportunity (`RenderCadenceGate`, PageThread.swift): with page JS on the page thread,
    /// a mutation-driven render waits for a task boundary, or `HYDRADOM_RENDER_PROGRESS_MS` (1500) into a long task, so
    /// main's cascade and layout do not hold the tree against the running task frame after frame. A forced flush
    /// (a script's geometry read) never waits. `HYDRADOM_RENDER_CADENCE=0` = render on every notice (A/B).
    private var cadence = RenderCadenceGate()
    private func renderWhenOpen() {
        if HostHop.threaded, RenderCadenceGate.enabled, !cadence.open() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
                MainActor.assumeIsolated { self?.renderWhenOpen() }
            }
            return
        }
        renderQueued = false
        render()
    }

    private var mutationsSinceRender = 0
    private var renderCount = 0

    /// UI tests: the shown frame's `<img>` boxes (`imgs=WxH;…` in tree order) and its render token. Reads the tree on
    /// main (test inspection only).
    var testState: String {
        guard let f = frame else { return "no frame" }
        var images: [String] = []
        var stack: [HNode] = [f.document]
        while let n = stack.popLast() {
            if n.tagName == "img", let r = f.rects[n.id] { images.append("\(Int(r.width))x\(Int(r.height))") }
            stack.append(contentsOf: n.children.reversed())
        }
        return "token=\(f.token) imgs=\(images.joined(separator: ";"))"
    }

    /// Stage 2: a frame the page thread finished. Main only builds the renderer's hints and shows it.
    private func receive(_ out: HydraPageRenderer.Output) {
        guard let r = renderer, out.renderer === r else { return }   // a frame of the previous load
        forcedLayouts = out.forced
        HydraMainStall.main(.frame) {
            frame = HydraPageFrame(document: r.document, styles: out.styles, rects: out.layout.rects,
                                   hints: RendererLayoutHints(out.layout), viewport: out.viewport, baseURL: r.baseURL,
                                   token: out.token, renderTokens: out.renderTokens)
        }
    }

    private func render() {
        guard let doc = document, let base = baseURL, size.width > 0 else { return }
        let tRender = CFAbsoluteTimeGetCurrent()
        let (seq, renderTokens) = core.mutationState()
        var tCascaded = tRender
        var tLaidOut = tRender
        defer {
            renderCount += 1
            if Self.debug {
                print(String(format: "[HydraPage] render #%d %.0f ms forced=%d mutations=%d cascade=%.0f layout=%.0f", renderCount,
                             (CFAbsoluteTimeGetCurrent() - tRender) * 1000, forcedLayouts, mutationsSinceRender,
                             (tCascaded - tRender) * 1000, (max(tLaidOut, tCascaded) - tCascaded) * 1000))
            }
            mutationsSinceRender = 0
        }
        let viewport = CSSViewport(width: Double(size.width), height: Double(size.height), colorScheme: colorScheme,
                                   devicePixelRatio: Double(UIScreen.main.scale))
        let styles = HydraStaticPage.cascade(document: doc, baseURL: base, viewport: viewport,
                                             linkedSheets: linkedSheets)
        tCascaded = CFAbsoluteTimeGetCurrent()
        let layout = CSSLayoutEngine.computeLayoutSynchronously(
            root: doc, styleMap: styles, viewport: viewport, textMeasurer: CoreTextMeasurer(),
            threadName: "HydraPage.layout")
        tLaidOut = CFAbsoluteTimeGetCurrent()
        HydraMainStall.noteRender(styleNs: UInt64((tCascaded - tRender) * 1e9), layoutNs: UInt64((tLaidOut - tCascaded) * 1e9))
        layoutDirty = false
        if Self.geometryEnabled {
            var snap = CSSOMViewGeometry.Snapshot()
            snap.rects = layout.rects
            snap.visualRects = layout.visualRects
            snap.inlinePaintBoxes = layout.inlinePaintBoxes
            snap.fixedNodeIDs = layout.fixedNodeIDs
            snap.styles = styles
            snap.viewport = CGSize(width: viewport.width, height: viewport.height)
            snap.rootSnap = CSSScrollSnap.rootInfo(document: doc, styles: styles, rects: layout.rects,
                                                   visualRects: layout.visualRects, fixedNodeIDs: layout.fixedNodeIDs,
                                                   viewport: snap.viewport)
            core.publish(snap, seq: seq)   // the page thread adopts it, then runs its layout steps
        }
        token &+= 1
        frame = HydraPageFrame(document: doc, styles: styles, rects: layout.rects, hints: RendererLayoutHints(layout),
                               viewport: viewport, baseURL: base, token: token, renderTokens: renderTokens)
    }
}

// MARK: - The render pass on the page thread (stage 2)

/// HydraPage's cascade and layout on the page thread, serialized with page JS (the browser's rendering steps run
/// between tasks). Confined to the page thread after `init`; it reads the tree while no script runs, so its walks
/// never meet a page write. Each frame goes to main through `deliver` (`HostHop.toMain`).
nonisolated final class HydraPageRenderer: @unchecked Sendable {
    struct Output: @unchecked Sendable {
        let renderer: HydraPageRenderer
        let styles: [UUID: ResolvedStyle]
        let layout: CSSLayoutEngine.LayoutResult
        let viewport: CSSViewport
        let token: Int
        let forced: Int
        let renderTokens: [UUID: Int]
    }
    let core: HydraScriptCore
    let document: HNode
    let baseURL: URL
    private let linkedSheets: [URL: String]
    var size: CGSize
    private let colorScheme: CSSViewport.ColorScheme
    private let scale: Double
    private let deliver: @MainActor @Sendable (Output) -> Void
    private var token = 0
    private var renders = 0
    private var forced = 0
    private var scheduled = false
    /// A host-side change (an image's natural size) the mutation count does not cover.
    private var hostDirty = false
    private var lastRenderNs: UInt64 = 0
    private var lastRenderCostNs: UInt64 = 0
    /// A mutation-driven render waits a display frame after the last one, and at least `gapFactor` times that render's
    /// cost (HydraPage restyles in full: a reference article's 400 ms cascades back to back pushed `load` out by ~0.9 s
    /// on the shared thread; 2 keeps rendering to about a third of it). A forced flush or a resize never waits.
    /// `HYDRADOM_RENDER_GAP_FACTOR` (default 2; 0 = once per frame).
    private static let frameNs: UInt64 = 16_666_667
    private static let gapFactor: Double = {
        let v = Double(ProcessInfo.processInfo.environment["HYDRADOM_RENDER_GAP_FACTOR"] ?? "") ?? 2
        if HydraPage.debug { print("[HydraPage] mutation renders wait \(v)x the last render's cost") }
        return max(0, v)
    }()

    @MainActor
    init(core: HydraScriptCore, document: HNode, baseURL: URL, linkedSheets: [URL: String], size: CGSize,
         colorScheme: CSSViewport.ColorScheme, deliver: @escaping @MainActor @Sendable (Output) -> Void) {
        self.core = core; self.document = document; self.baseURL = baseURL; self.linkedSheets = linkedSheets
        self.size = size; self.colorScheme = colorScheme; self.deliver = deliver
        scale = Double(UIScreen.main.scale)
    }

    /// Page thread: a script changed the DOM (the core's mutation hook; no tree call here). Coalesced: the render
    /// runs as its own page task, after the running one, no sooner than a frame after the last render.
    func scheduleRender() {
        guard !scheduled, !core.abort.isRetired else { return }
        scheduled = true
        let now = DispatchTime.now().uptimeNanoseconds
        let gap = max(Self.frameNs, UInt64(Double(lastRenderCostNs) * Self.gapFactor))
        let wait = lastRenderNs &+ gap > now ? lastRenderNs &+ gap &- now : 0
        let work: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.scheduled = false
            guard !self.core.abort.isRetired, self.hostDirty || !self.core.isLayoutClean else { return }
            self.render(forced: false)
        }
        if wait == 0 { HostHop.hostAsync(work) } else { HostHop.hostAfter(.now() + .nanoseconds(Int(wait)), execute: DispatchWorkItem(block: work)) }
    }

    /// Page thread: a host-side change needs a render (scheduled like a script change).
    func requestRender() {
        hostDirty = true
        scheduleRender()
    }

    /// Page thread: the forced flush (a script's geometry read after a DOM change).
    func flush() {
        guard !core.isLayoutClean else { return }
        forced += 1
        render(forced: true)
    }

    /// Page thread: cascade, layout, publish the geometry here and the frame to main.
    func render(forced isForced: Bool) {
        guard size.width > 0, !core.abort.isRetired else { return }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (seq, renderTokens) = core.mutationState()
        hostDirty = false
        let viewport = CSSViewport(width: Double(size.width), height: Double(size.height), colorScheme: colorScheme,
                                   devicePixelRatio: scale)
        let styles = HydraStaticPage.cascade(document: document, baseURL: baseURL, viewport: viewport,
                                             linkedSheets: linkedSheets)
        let t1 = DispatchTime.now().uptimeNanoseconds
        let layout = CSSLayoutEngine.computeLayoutSynchronously(
            root: document, styleMap: styles, viewport: viewport, textMeasurer: CoreTextMeasurer(),
            threadName: "HydraPage.layout")
        let t2 = DispatchTime.now().uptimeNanoseconds
        HydraMainStall.noteRender(styleNs: t1 &- t0, layoutNs: t2 &- t1)
        lastRenderNs = t2
        lastRenderCostNs = t2 &- t0
        renders += 1
        if HydraPage.geometryEnabled {
            var snap = CSSOMViewGeometry.Snapshot()
            snap.rects = layout.rects
            snap.visualRects = layout.visualRects
            snap.inlinePaintBoxes = layout.inlinePaintBoxes
            snap.fixedNodeIDs = layout.fixedNodeIDs
            snap.styles = styles
            snap.viewport = CGSize(width: viewport.width, height: viewport.height)
            snap.rootSnap = CSSScrollSnap.rootInfo(document: document, styles: styles, rects: layout.rects,
                                                   visualRects: layout.visualRects, fixedNodeIDs: layout.fixedNodeIDs,
                                                   viewport: snap.viewport)
            core.publishHere(snap, seq: seq)
        } else {
            core.publishHere(CSSOMViewGeometry.Snapshot(), seq: seq)
        }
        token &+= 1
        if HydraPage.debug {
            print(String(format: "[HydraPage] render #%d (page thread) %.0f ms forced=%d/%d cascade=%.0f layout=%.0f", renders,
                         Double(t2 &- t0) / 1e6, isForced ? 1 : 0, forced, Double(t1 &- t0) / 1e6, Double(t2 &- t1) / 1e6))
        }
        let out = Output(renderer: self, styles: styles, layout: layout, viewport: viewport, token: token, forced: forced,
                         renderTokens: renderTokens)
        let deliver = self.deliver
        HostHop.toMain { deliver(out) }
    }
}

// MARK: - The page's scripts (page thread)

nonisolated extension HydraScriptCore {
    /// Set from a script-loader callback; read by the loop that waits for it.
    private final class Flag: @unchecked Sendable { var value = false }

    /// Boots the page's Just runtime and runs its scripts in HTML order (HydraPage step 3). On the page thread;
    /// main is free meanwhile (its `await` returns when the load event has run).
    @JeffJSHostActor
    func runPageScripts(config boxed: UncheckedSend<JustPageHost.Config>, fetcher: HTMLFetcher, userAgent: String,
                        console: MainBatch<String>, mutations: MainBatch<Int>, log: @escaping @Sendable (String) -> Void) async {
        let config = boxed.value
        let doc = config.document
        let token = abort
        var hooks = JustPageHost.Hooks(
            console: { level, message, _ in console.add("[\(level)] \(message)") },
            mutated: { [weak self] node in self?.noteMutation(node, keep: false); mutations.add(1) },
            schedule: Self.schedule(token))
        if HydraPage.geometryEnabled { installGeometryHooks(&hooks, full: true, metricChecksOp: true, transformFromRects: true) }
        guard !token.isRetired else { return }
        let page = HydraMainStall.js { JustPageHost(config: config, hooks: hooks) }
        self.page = page
        guard let ctx = page.context else { return }
        page.installCanvasHost(abortToken: token)   // <canvas> 2D and WebGL (as HydraStreamPage, stream-demo 3151dfe)
        let loader = JustPageScriptLoader(page: page, fetcher: fetcher, userAgent: userAgent)
        ctx.scriptLoader = loader.fetchClassic
        ctx.installModuleLoader(host: loader) { message in
            console.add("[warn] \(message)")
            log("module: \(message)")
        }
        ctx.scriptingEnabled = true
        // Same-origin frames get their own realm and run their scripts (JustPageFrameHost, as in the browser).
        var frames: JustPageFrameHost?
        if HydraPage.framesEnabled {
            let host = JustPageFrameHost(page: page, token: token) { [weak page] child, frameURL in
                guard let page else { return }
                let loader = JustPageScriptLoader(page: page, fetcher: fetcher, userAgent: userAgent, documentURL: frameURL)
                child.scriptLoader = loader.fetchClassic
                child.installModuleLoader(host: loader)
                HydraFrameRealmParity.configure(child, page: page, frameURL: frameURL)   // HydraFrameRealmParity.swift
            }
            page.installFrameHost(host)
            frames = host
        }
        func isCurrent() -> Bool { self.page === page && page.isOpen && !token.isRetired && !Task.isCancelled }
        func turn() async {
            try? await Task.sleep(for: .milliseconds(5))
            if isCurrent() { HydraMainStall.js { page.pump() } }
        }

        // The tree is already parsed: replay the script boundaries in tree order while Just owns classic / async /
        // defer / module scheduling, currentScript and script events (ScriptEngine.initializeJust does the same).
        var scripts: [HNode] = []
        var stack: [HNode] = [doc]
        while let n = stack.popLast() {
            if n.tagName == "template", n.isHTMLNamespace { continue }
            if n.tagName == "script" { scripts.append(n) }
            stack.append(contentsOf: n.children.reversed())
        }
        let tScripts = CFAbsoluteTimeGetCurrent()
        func phase(_ name: String) { log(String(format: "phase %@ +%.0f ms", name, (CFAbsoluteTimeGetCurrent() - tScripts) * 1000)) }
        HydraMainStall.js { for s in scripts { ctx.scriptCreatedByParser(s.host) } }
        for s in scripts {
            guard isCurrent() else { return }
            if HydraMainStall.js({ ctx.parserPrepareScript(s.host) }) {
                while isCurrent(), !HydraMainStall.js({ ctx.executePendingParsingBlockingScript(in: doc.host) }) { await turn() }
            }
            HydraMainStall.js { page.finishHostTask() }
        }
        guard isCurrent() else { return }
        phase("parser scripts")
        let deferred = Flag()
        HydraMainStall.js {
            page.pump()
            page.setReadiness(.interactive)
            ctx.finishParsing(doc.host) { deferred.value = true }
        }
        while isCurrent(), !deferred.value { await turn() }
        guard isCurrent() else { return }
        phase("deferred scripts")
        HydraMainStall.js {
            _ = page.fire("DOMContentLoaded", at: doc, bubbles: true)
            frames?.finishParentParsing()
        }
        let deadline = CFAbsoluteTimeGetCurrent() + 5
        while isCurrent(), ctx.pendingScriptCount(in: doc.host) > 0, CFAbsoluteTimeGetCurrent() < deadline { await turn() }
        guard isCurrent() else { return }
        phase("async scripts")
        if frames != nil {   // HTML §4.8.5: the frames delay the embedder's load (5 s cap)
            let frameDeadline = Date().addingTimeInterval(5)
            func framesPending() -> Bool {   // the frame store is main's
                nonisolated(unsafe) let d = doc
                return HostHop.mainSync(token, fallback: false) {
                    NestedBrowsingContextStore.shared.contextsInTreeOrder(from: d).contains(where: { !$0.isComplete })
                }
            }
            while isCurrent(), Date() < frameDeadline, framesPending() { await turn() }
            guard isCurrent() else { return }
        }
        phase("frames")
        HydraMainStall.js {
            page.setReadiness(.complete)
            _ = page.fire("load", legacyTargetOverride: true)
            page.showPageAfterLoad()
            page.pump()
        }
        log("scripts \(scripts.count), errors \(page.errors.count)")
    }
}

/// A web page at a URL, loaded and rendered by HydraDOM (scripts on Just).
public struct HydraDOMURLView: View {
    let url: URL
    let dark: Bool
    let showsTestState: Bool
    let onNavigate: (URL) -> Void
    @StateObject private var page = HydraPage()

    /// `showsTestState`: a one-line `pageState` text under the page (`HydraPage.testState`, for UI tests).
    public init(url: URL, dark: Bool = false, showsTestState: Bool = false, onNavigate: @escaping (URL) -> Void = { _ in }) {
        self.url = url
        self.dark = dark
        self.showsTestState = showsTestState
        self.onNavigate = onNavigate
    }

    public var body: some View {
        GeometryReader { geo in
            ScrollView {
                if let f = page.frame {
                    HydraRendererView(host: page.host, document: f.document, styleMap: f.styles, rects: f.rects,
                                      hints: f.hints, baseURL: f.baseURL, viewport: f.viewport, renderToken: f.token,
                                      renderTokens: f.renderTokens, onNavigate: onNavigate)
                        .frame(width: geo.size.width)
                    if showsTestState {
                        Text(page.testState).font(.caption2).accessibilityIdentifier("pageState")
                    }
                } else if let failure = page.failure {
                    Text(failure).padding()
                }
            }
            .onAppear { page.load(url, size: geo.size, dark: dark) }
            .onChange(of: url) { _, new in page.load(new, size: geo.size, dark: dark) }
            .onChange(of: geo.size) { _, new in page.resize(new) }
        }
    }
}
#endif
