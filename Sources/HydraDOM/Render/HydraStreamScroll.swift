#if canImport(UIKit) && !os(watchOS)
import Foundation
import Just
import QuartzCore
import SwiftUI
import UIKit

// MARK: - Script scrolls on stream pages
//
// The browser's script-scroll path, ported to `HydraStreamPage` (the package's page; before this a script's
// `window.scrollTo/By`, `el.scrollTop = …`, `el.scrollTo/By`, `scrollIntoView` and `behavior: 'smooth'` moved
// nothing on screen: the stream page installed no `scrollElement` / `revealElement` hooks and no
// `CSSOMViewGeometry.scrollRequestHandler`, so `window.scrollY` changed in the page and the next finger scroll put
// it back; carousels with arrow buttons and "back to top" links did nothing).
//
// Ported from (the browser app):
//   page thread `ScriptEngine.justScrollElement` / `justApplyElementScroll` / the `revealElement` hook /
//                `updateScrollOffset` (renderengine/JS/ScriptEngine.swift) -> `HydraScriptCore.installScrollHooks`
//   main `PageEngine.scheduleScriptScroll` / `deferScriptRootScroll` / `handleRendererScroll`'s
//                script-initiated match / `scrollRenderView` (renderengine.swift)  -> `HydraScriptScroller`
//
//   HYDRADOM_SCRIPT_SCROLL_LEGACY=1   no script scrolls reach the screen (old)
//   HYDRADOM_SCRIPT_SCROLL_DEBUG=1    `[HydraScriptScroll]` lines (requests, applied offsets, deferrals)
//   HYDRADOM_SCRIPT_SCROLL_DEFER=0          no deferred root scroll (as in the browser)
//
// The page scroll view's own behaviours (`HydraStreamScrollBehaviors`, on `HydraStreamView`'s scroll view), from the
// browser's page `ScrollView` (renderengine.swift, `.loaded`):
//   `scrollend` at the document once a user scroll and its fling are at rest (`.onScrollPhaseChange` ->
//   `PageEngine.handleRendererScrollEnd` -> `ScriptEngine.dispatchScrollEnd`); `HYDRADOM_SCROLL_END_LEGACY=1` = none.
//   Pull to refresh reloads the page (`.refreshable` -> `engine.load(forceReload:)`), when the page's host sets
//   `HydraStreamPage.onPullToRefresh` (HydraStreamBrowser does); `HYDRADOM_PULL_REFRESH_LEGACY=1` = none.

nonisolated enum HydraStreamScroll {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SCRIPT_SCROLL_LEGACY"] == "1"
        if on { print("[HydraScriptScroll] script scrolls do not move the page (HYDRADOM_SCRIPT_SCROLL_LEGACY=1)") }
        return on
    }()
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_SCRIPT_SCROLL_DEBUG"] == "1"
    static let deferEnabled = ProcessInfo.processInfo.environment["HYDRADOM_SCRIPT_SCROLL_DEFER"] != "0"
    static let scrollEndLegacy = ProcessInfo.processInfo.environment["HYDRADOM_SCROLL_END_LEGACY"] == "1"
    static let pullRefreshLegacy = ProcessInfo.processInfo.environment["HYDRADOM_PULL_REFRESH_LEGACY"] == "1"
    static let rootSnapLegacy = ProcessInfo.processInfo.environment["HYDRADOM_ROOT_SNAP_LEGACY"] == "1"

    /// The viewport's scroll snap positions for the geometry (as `HydraPage` publishes them): a script scroll of a
    /// snapping root ends on a snap position (`CSSOMViewGeometry.setRootScroll`). Nil when the root does not snap
    /// (checked first, no tree walk). `HYDRADOM_ROOT_SNAP_LEGACY=1` = none (old).
    static func rootSnap(document: HNode, layout: CSSLayoutEngine.LayoutResult, styles: [UUID: ResolvedStyle], viewport: CGSize) -> ScrollSnapInfo? {
        guard !rootSnapLegacy else { return nil }
        return CSSScrollSnap.rootInfo(document: document, styles: styles, rects: layout.rects, visualRects: layout.visualRects,
                                      fixedNodeIDs: layout.fixedNodeIDs, viewport: viewport)
    }
}

// MARK: The page scroll view

/// `PageScrollSnapBehavior` (PageScrollSnap.swift, scroll snapping) on a stream page: a finger's fling of a
/// `scroll-snap-type` root comes to rest on a snap position (`CSSScrollSnap`, WebKit's choice). The positions are
/// computed on main from the page's frame once per frame token, only when the root's style snaps.
struct HydraStreamPageSnapBehavior: ScrollTargetBehavior {
    let page: HydraStreamPage

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        guard !HydraStreamScroll.rootSnapLegacy, let info = page.scriptScroller.rootSnapInfo(page), info.vertical,
              let shell = page.scriptScroller.view?.superview, let sv = RenderScrollGeometry.hostingScrollView(of: shell),
              sv.isDragging || sv.isTracking else { return }
        let doc = RenderScrollGeometry.documentView(of: shell)
        let inset = sv.adjustedContentInset.top
        func css(_ offsetY: CGFloat) -> CGFloat { doc.convert(CGPoint(x: 0, y: offsetY + inset), from: sv).y }
        func points(_ cssY: CGFloat) -> CGFloat { doc.convert(CGPoint(x: 0, y: cssY), to: sv).y - inset }
        let maxOffset = max(-inset, sv.contentSize.height + sv.adjustedContentInset.bottom - sv.bounds.height)
        guard target.rect.origin.y > -inset - 1 else { return }   // pull to refresh / top bounce: leave it
        let destination = css(target.rect.origin.y)
        let maxCSS = max(0, css(maxOffset))
        let origin = CSSScrollSnap.flingOriginY(info, current: css(sv.contentOffset.y), maxOffset: maxCSS)
        let r = CSSScrollSnap.closestY(info, destination: destination, origin: origin, velocity: context.velocity.dy, maxOffset: maxCSS)
        if CSSScrollSnap.debug || HydraStreamScroll.debug {
            print("[ScrollSnap] stream fling v=\(String(format: "%.2f", context.velocity.dy)) \(Int(origin)) → \(Int(destination)) → \(Int(r.offset)) node=\(r.nodeID != nil)")
        }
        RootScrollSnap.current.noteFling(r.nodeID)
        guard r.nodeID != nil else { return }
        target.rect.origin.y = min(max(points(r.offset), -inset), maxOffset)
    }
}

/// What the browser's page `ScrollView` does besides scrolling: `scrollend`, pull to refresh.
struct HydraStreamScrollBehaviors: ViewModifier {
    @ObservedObject var page: HydraStreamPage

    func body(content: Content) -> some View {
        let phased = content.scrollTargetBehavior(HydraStreamPageSnapBehavior(page: page)).onScrollPhaseChange { old, phase in
            guard !HydraStreamScroll.scrollEndLegacy, phase == .idle, old == .interacting || old == .decelerating else { return }
            page.host.handleRendererScrollEnd()
        }
        if let refresh = page.onPullToRefresh, !HydraStreamScroll.pullRefreshLegacy {
            phased.refreshable {
                if HydraStreamScroll.debug { print("[HydraScriptScroll] pull to refresh") }
                await refresh()
            }
        } else {
            phased
        }
    }
}

extension HydraStreamHost {
    /// The page scroll view's user scroll (finger, fling) came to rest: `scrollend` at the document, and the visual
    /// viewport's (`PageEngine.handleRendererScrollEnd` -> `ScriptEngine.dispatchScrollEnd`).
    func handleRendererScrollEnd() {
        guard !HydraStreamPage.scrollLegacy, let page else { return }
        if HydraStreamScroll.debug { print("[HydraScriptScroll] scrollend") }
        page.core.onPage { p in
            p.fire("scrollend", at: p.config.document, bubbles: true)
            if p.context?.reportVisualViewportScrollEnd() == true { p.finishHostTask() }
        }
    }
}

// MARK: Page thread

extension HydraScriptCore {
    /// Installs the page's scroll hooks (page thread, before `JustPageHost` is made) and routes the geometry's
    /// scroll requests to `scroller` on main.
    func installScrollHooks(_ hooks: inout JustPageHost.Hooks, scroller: HydraScriptScroller) {
        guard !HydraStreamScroll.legacy else { return }
        JeffJSHostActor.assumeIsolated {
            geometry.scrollRequestHandler = { [weak scroller] node, offset in scroller?.request(node: node, offset: offset) }
        }
        hooks.scrollElement = { [weak self] node, left, top, relative, behavior in
            guard let self else { return }
            JeffJSHostActor.assumeIsolated { self.scriptScroll(node, left: left, top: top, relative: relative, behavior: behavior) }
        }
        hooks.revealElement = { [weak self] node, block, inline, behavior in
            guard let self else { return }
            JeffJSHostActor.assumeIsolated { self.reveal(node, block: block, inline: inline, behavior: behavior) }
        }
    }

    /// A same-document fragment navigation the page made itself (`location.hash = …`, `history.back()` between
    /// fragments): Just reports it as a page event (`JustHostWindow.onPageEvent`, nothing else listened), and the
    /// browser scrolls to the fragment (HTML "scroll to the fragment"; the browser's `scrollToFragment`).
    /// Page thread, after the page exists. `HYDRADOM_SCROLL_RESTORE_LEGACY=1` = no scroll (old).
    func installFragmentScroll(_ page: JustPageHost, scroller: HydraScriptScroller) {
        guard !HydraStreamScroll.restoreLegacy, let window = page.context?.window else { return }
        let previous = window.onPageEvent
        window.onPageEvent = { [weak scroller] event in
            previous?(event)
            guard case .hashchange(_, let newURL) = event else { return }
            let fragment = URL(string: newURL)?.fragment
            HostHop.toMain { scroller?.scrollToFragment(fragment) }
        }
    }

    /// `ScriptEngine.updateScrollOffset`: the window's scroll follows the geometry's root scroll.
    @JeffJSHostActor
    private func syncWindowScroll(_ page: JustPageHost) {
        let offset = geometry.rootScroll
        guard let window = page.context?.window else { return }
        if window.viewport.scrollX != offset.x || window.viewport.scrollY != offset.y { page.layoutDidChange() }
        window.viewport.scrollX = offset.x
        window.viewport.scrollY = offset.y
    }

    /// `ScriptEngine.justApplyElementScroll`.
    @JeffJSHostActor
    private func applyScroll(_ page: JustPageHost, node: HNode, left: Double, top: Double) -> HNode? {
        switch geometry.setScrollPosition(node, x: left, y: top) {
        case .none: return nil
        case .element: return node
        case .root:
            syncWindowScroll(page)
            return page.config.document
        }
    }

    /// `ScriptEngine.justScrollElement`: instant scrolls apply now; smooth ones step every 16 ms (cubic in-out,
    /// 0.25-0.6 s by distance) and stop when something else moved the scroller.
    @JeffJSHostActor
    private func scriptScroll(_ node: HNode, left: Double?, top: Double?, relative: Bool, behavior: JustScrollBehavior) {
        guard let page else { return }
        prepareRead()
        page.smoothElementScrolls[node.id] = nil
        let from = geometry.scrollPosition(node)
        if HydraStreamScroll.debug {
            print("[HydraScriptScroll] script \(CSSOMViewGeometry.describe(node)) left=\(left.map { "\(Int($0))" } ?? "-") top=\(top.map { "\(Int($0))" } ?? "-") relative=\(relative) \(behavior.rawValue) from \(Int(from.x)),\(Int(from.y))")
        }
        guard behavior == .smooth else {
            let x = relative ? Double(from.x) + (left ?? 0) : (left ?? .nan)
            let y = relative ? Double(from.y) + (top ?? 0) : (top ?? .nan)
            if let target = applyScroll(page, node: node, left: x, top: y) {
                page.queueElementScrollEvents(at: target, moved: true, finished: true)
            }
            return
        }
        guard let to = geometry.scrollDestination(node, from: from, left: left, top: top, relative: relative), to != from else { return }
        let request = UUID()
        let nodeID = node.id
        page.smoothElementScrolls[nodeID] = request
        let n = node
        Task { @JeffJSHostActor [weak self, weak page] in
            guard let self, let page, self.page === page else { return }
            defer {
                if page.smoothElementScrolls[nodeID] == request { page.smoothElementScrolls[nodeID] = nil }
            }
            let distance = hypot(to.x - from.x, to.y - from.y)
            let duration = min(0.6, max(0.25, 0.15 + Double(distance) * 0.0003))
            let clock = ContinuousClock()
            let start = clock.now
            var last = from
            var eventTarget: HNode?
            while self.page === page && page.isOpen && page.smoothElementScrolls[nodeID] == request && CSSOMViewGeometry.isConnected(n) {
                let current = self.geometry.scrollPosition(n)
                guard abs(last.x - current.x) <= 1, abs(last.y - current.y) <= 1 else { return }   // a finger took it
                let elapsed = start.duration(to: clock.now).components
                let progress = min(1, (Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18) / duration)
                let eased = progress < 0.5 ? 4 * progress * progress * progress : 1 - pow(2 - 2 * progress, 3) / 2
                let x = Double(from.x) + Double(to.x - from.x) * eased
                let y = Double(from.y) + Double(to.y - from.y) * eased
                let target = self.applyScroll(page, node: n, left: x, top: y)
                if let target { eventTarget = target }
                if let eventTarget, target != nil || progress == 1 {
                    page.queueElementScrollEvents(at: eventTarget, moved: target != nil, finished: progress == 1)
                }
                if progress == 1 { return }
                last = self.geometry.scrollPosition(n)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    /// The browser's `revealElement` hook (`scrollIntoView`, `focus()`'s reveal).
    @JeffJSHostActor
    private func reveal(_ node: HNode, block: JustScrollAlignment, inline: JustScrollAlignment, behavior: JustScrollBehavior) {
        guard let page else { return }
        prepareRead()
        let vertical = CSSOMViewGeometry.Alignment(block.rawValue, default: .start)
        let horizontal = CSSOMViewGeometry.Alignment(inline.rawValue, default: .nearest)
        if HydraStreamScroll.debug {
            print("[HydraScriptScroll] scrollIntoView \(CSSOMViewGeometry.describe(node)) block=\(block.rawValue) inline=\(inline.rawValue) \(behavior.rawValue)")
        }
        if behavior == .smooth && geometry.keyboardInset == 0 {
            for (scroller, to) in geometry.scrollIntoViewDestinations(node, block: vertical, inline: horizontal) {
                guard let target = scroller ?? page.config.document.children.first(where: { $0.tagName == "html" }) else { continue }
                scriptScroll(target, left: to.x, top: to.y, relative: false, behavior: .smooth)
            }
        } else {
            for scroller in geometry.scrollIntoView(node, block: vertical, inline: horizontal) {
                if scroller == nil { syncWindowScroll(page) }
                let target = scroller ?? page.config.document
                page.smoothElementScrolls[target.id] = nil
                page.queueElementScrollEvents(at: target, moved: true, finished: true)
            }
        }
    }
}

// MARK: Main

/// Moves the native views for the page's script scrolls (main): `PageEngine.scheduleScriptScroll` and its deferred root
/// scroll, on the stream page's own render view.
@MainActor
final class HydraScriptScroller {
    /// The page's render view (`HydraPageHost.hydraViewDidAttach`).
    weak var view: HydraRenderView?
    /// The page has to hear where the page really is (a deferred scroll gave up / was overtaken).
    var reportVisibleTop: ((CGPoint) -> Void)?
    /// The page (fragment targets for `location.hash` changes).
    weak var page: HydraStreamPage?
    /// Whether a root (window) scroll may move the hosting scroll view: only a page that owns it (a browser tab),
    /// not an answer inside someone else's scroller (a chat).
    var ownsRootScroll: () -> Bool = { true }

    private var pendingElements: [UUID: CGPoint] = [:]
    /// The last root position a script asked for; its native callback carries this exact value.
    private(set) var pendingRoot: CGPoint?
    private var applyScheduled = false
    private var deferred: (target: CGPoint, deadline: CFAbsoluteTime)?
    private var deferTimer: Timer?

    private var shell: UIView? { view?.superview }
    private var scrollView: UIScrollView? { shell.flatMap { RenderScrollGeometry.hostingScrollView(of: $0) } }

    /// A script changed a scroll position: the views move once after the current main turn (several writes in one
    /// page task coalesce to the last).
    func request(node: HNode?, offset: CGPoint) {
        if let node {
            pendingElements[node.id] = offset
        } else {
            pendingRoot = offset
            cancelDeferral()
        }
        guard !applyScheduled else { return }
        applyScheduled = true
        DispatchQueue.main.async { [weak self] in self?.apply() }
    }

    private func apply() {
        applyScheduled = false
        let view = self.view
        for (id, offset) in pendingElements { view?.scrollElement(nodeID: id, to: offset) }
        pendingElements.removeAll()
        guard let root = pendingRoot, ownsRootScroll(), let shell, let sv = scrollView else { pendingRoot = nil; return }
        let applied = Self.scroll(shell, in: sv, toDocumentY: root.y)
        let reached = RenderScrollGeometry.visibleDocumentTop(of: shell, in: sv)
        if HydraStreamScroll.debug { print("[HydraScriptScroll] root → \(Int(root.y)) reached \(Int(reached)) (offset \(Int(applied)))") }
        let scale = RenderScrollGeometry.pointsPerCSSPixel(of: shell, in: sv)
        let tolerance = scale < 0.999 ? max(0.5, 1 / scale) : 0.5
        if abs(reached - root.y) >= tolerance {
            pendingRoot = nil
            deferRoot(root)
        }
    }

    /// The page's native scroll callback: nil = not the page's scroll (a deferred script scroll is catching up),
    /// else the offset to report (a script scroll's own callback reports the script's exact value).
    func filterNativeScroll(_ visualTop: CGPoint) -> CGPoint? {
        if deferred != nil {
            if let sv = scrollView, sv.isTracking || sv.isDragging || sv.isDecelerating {
                cancelDeferral()
            } else {
                return nil
            }
        }
        if let pending = pendingRoot {
            var tolerance: CGFloat = 0.5
            if let shell, let sv = scrollView {
                let scale = RenderScrollGeometry.pointsPerCSSPixel(of: shell, in: sv)
                if scale < 0.999 { tolerance = max(0.5, 1 / scale) }
            }
            if abs(pending.x - visualTop.x) < tolerance, abs(pending.y - visualTop.y) < tolerance {
                pendingRoot = nil
                return pending
            }
            if let sv = scrollView, sv.isTracking || sv.isDragging { pendingRoot = nil }
        }
        return visualTop
    }

    /// `PageEngine.deferScriptRootScroll`: a script scroll past the end of what is painted yet is applied again as the
    /// painted document grows, for at most 1.5 s, until a finger or another script scroll replaces it.
    private func deferRoot(_ target: CGPoint) {
        guard HydraStreamScroll.deferEnabled else { return }
        if HydraStreamScroll.debug { print("[HydraScriptScroll] defer root scroll \(Int(target.y)) (painted document shorter)") }
        deferred = (target, CFAbsoluteTimeGetCurrent() + 1.5)
        deferTimer?.invalidate()
        deferTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, let pending = self.deferred, let shell = self.shell, let sv = self.scrollView else {
                    t.invalidate(); return
                }
                if sv.isTracking || sv.isDragging || sv.isDecelerating || CFAbsoluteTimeGetCurrent() > pending.deadline {
                    self.cancelDeferral()
                    let top = RenderScrollGeometry.visibleDocumentTop(of: shell, in: sv)
                    if HydraStreamScroll.debug { print("[HydraScriptScroll] deferred scroll \(Int(pending.target.y)) ended at \(Int(top))") }
                    self.reportVisibleTop?(CGPoint(x: 0, y: top))   // the page keeps what it can see now
                    return
                }
                _ = Self.scroll(shell, in: sv, toDocumentY: pending.target.y)
                if abs(RenderScrollGeometry.visibleDocumentTop(of: shell, in: sv) - pending.target.y) < 0.5 {
                    if HydraStreamScroll.debug { print("[HydraScriptScroll] deferred scroll \(Int(pending.target.y)) reached") }
                    self.cancelDeferral()
                }
            }
        }
    }

    private func cancelDeferral() {
        deferred = nil
        deferTimer?.invalidate()
        deferTimer = nil
    }

    /// Scrolls the page to document y (CSS px) at the top of the visible area: `PageEngine.scrollRenderView` on the
    /// page's own render view (main).
    func scrollPage(toDocumentY y: CGFloat) {
        guard let shell, let sv = scrollView else { return }
        _ = Self.scroll(shell, in: sv, toDocumentY: y)
    }

    static let snapMainWalkLegacy = ProcessInfo.processInfo.environment["HYDRADOM_SNAP_MAIN_WALK_LEGACY"] == "1"
    private var snapToken = -1
    private var snapInfo: ScrollSnapInfo?
    /// The viewport's snap positions for the page's current frame (nil = the root does not snap).
    func rootSnapInfo(_ page: HydraStreamPage) -> ScrollSnapInfo? {
        guard let f = page.frame else { return nil }
        if f.token == snapToken { return snapInfo }
        // The pipeline's own answer for this frame (page thread, with the geometry): a fling's target never waits for
        // the tree's lock on main (a product site: 163 ms in `document.children` here while the page thread styled).
        // `HYDRADOM_SNAP_MAIN_WALK_LEGACY=1`: walk the tree on main (old).
        if !Self.snapMainWalkLegacy, let known = page.rootSnapOfFrame, known.token == f.token {
            snapToken = f.token
            snapInfo = known.info
            return snapInfo
        }
        snapToken = f.token
        snapInfo = nil
        guard let html = f.document.children.first(where: { $0.nodeType == .element && $0.tagName == "html" }),
              let st = f.styles[html.id] else { return nil }
        if case .none = st.scrollSnapType { return nil }
        snapInfo = CSSScrollSnap.rootInfo(document: f.document, styles: f.styles, rects: f.rects, visualRects: [:],
                                          fixedNodeIDs: f.hints.fixedNodeIDs,
                                          viewport: CGSize(width: f.viewport.width, height: f.viewport.height))
        return snapInfo
    }

    /// `PageEngine.scrollToFragment` (main): the element a fragment names, else the top for an empty one or `#top`;
    /// retried for up to 1 s while the target is not laid out yet.
    func scrollToFragment(_ fragment: String?, attempt: Int = 0) {
        guard ownsRootScroll(), let page else { return }
        let f = fragment.map { $0.removingPercentEncoding ?? $0 } ?? ""
        if let y = f.isEmpty ? nil : HydraStreamBrowser.fragmentTop(f, in: page) {
            if HydraStreamScroll.debug { print("[HydraScriptScroll] fragment #\(f) at \(Int(y))") }
            scrollPage(toDocumentY: y)
            reportVisibleTop?(CGPoint(x: 0, y: visibleDocumentTop))
        } else if f.isEmpty || f.lowercased() == "top" {
            scrollPage(toDocumentY: 0)
            reportVisibleTop?(CGPoint(x: 0, y: visibleDocumentTop))
        } else if attempt < 20 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.scrollToFragment(fragment, attempt: attempt + 1) }
        }
    }

    var hasScrollView: Bool { scrollView != nil }
    var userIsScrolling: Bool { scrollView.map { $0.isTracking || $0.isDragging || $0.isDecelerating } ?? false }

    /// The visible top in document CSS px (0 without a view).
    var visibleDocumentTop: CGFloat {
        guard let shell, let sv = scrollView else { return 0 }
        return RenderScrollGeometry.visibleDocumentTop(of: shell, in: sv)
    }

    /// `PageEngine.scrollRenderView`.
    @discardableResult
    static func scroll(_ shell: UIView, in scrollView: UIScrollView, toDocumentY y: CGFloat) -> CGFloat {
        let currentTop = RenderScrollGeometry.visibleDocumentTop(of: shell, in: scrollView)
        var offset = scrollView.contentOffset
        offset.y += (y - currentTop) * RenderScrollGeometry.pointsPerCSSPixel(of: shell, in: scrollView)
        let minY = -scrollView.adjustedContentInset.top
        let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        offset.y = min(max(offset.y, minY), maxY)
        scrollView.setContentOffset(offset, animated: false)
        scrollView.layoutIfNeeded()
        return offset.y
    }
}
#endif

// MARK: Scroll restoration and fragments (HydraStreamBrowser)
//
// The browser puts a page it returns to back where it was (`PageEngine.restoreScroll` after a back / forward cache
// restore: retried each frame until the content is tall enough) and scrolls to a URL's fragment
// (`PageEngine.scrollToFragment`: the element with that id, else `<a name>`; an empty fragment is the top), for a
// same-document `#frag` link and after a load of a URL with a fragment. A reload keeps the position, as Safari.
//   HYDRADOM_SCROLL_RESTORE_LEGACY=1   back / forward / reload start at the top, fragments are not scrolled to (old)

#if canImport(UIKit) && !os(watchOS)
enum HydraScrollRestore {
    case y(CGFloat)
    case fragment(String)
}

extension HydraStreamScroll {
    nonisolated static let restoreLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SCROLL_RESTORE_LEGACY"] == "1"
        if on { print("[HydraScriptScroll] no scroll restoration / fragment scrolls (HYDRADOM_SCROLL_RESTORE_LEGACY=1)") }
        return on
    }()
}

extension HydraStreamBrowser {
    /// The page being left: its scroll position goes with its history entry (kept in step with `back` / `forward`).
    func noteLeaving(into list: inout [CGFloat]) {
        list.append(page?.scriptScroller.visibleDocumentTop ?? 0)
    }

    func prepareTraversal(from list: inout [CGFloat]) {
        let y = list.popLast() ?? 0
        pendingRestore = HydraStreamScroll.restoreLegacy || y < 1 ? nil : .y(y)
    }

    func prepareReload() {
        let y = page?.scriptScroller.visibleDocumentTop ?? 0
        pendingRestore = HydraStreamScroll.restoreLegacy || y < 1 ? nil : .y(y)
    }

    func prepareFragment(_ url: URL) {
        guard !HydraStreamScroll.restoreLegacy, let f = url.fragment, !f.isEmpty else { pendingRestore = nil; return }
        pendingRestore = .fragment(f.removingPercentEncoding ?? f)
    }

    /// A new page for the current entry: put it where `pendingRestore` says once it is tall enough (each 50 ms for
    /// up to 8 s, until it gets there, the user touches the page, or another page replaces it).
    func attachRestore(to page: HydraStreamPage) {
        guard let restore = pendingRestore else { return }
        pendingRestore = nil
        Task { @MainActor [weak self, weak page] in
            for attempt in 0..<160 {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, let page, page === self.page else { return }
                let scroller = page.scriptScroller
                if scroller.userIsScrolling { return }
                let target: CGFloat
                switch restore {
                case .y(let y): target = y
                case .fragment(let f):
                    guard let y = Self.fragmentTop(f, in: page) else { continue }
                    target = y
                }
                guard scroller.hasScrollView else { continue }
                scroller.scrollPage(toDocumentY: target)
                if abs(scroller.visibleDocumentTop - target) < 1 {
                    if HydraStreamScroll.debug { print("[HydraScriptScroll] restored \(restore) at try \(attempt)") }
                    return
                }
            }
            if HydraStreamScroll.debug { print("[HydraScriptScroll] restore \(restore) not reached") }
        }
    }

    /// `PageEngine.scrollToFragment`: a same-document `#frag` navigation the host performed.
    func scrollToFragment(_ fragment: String?) {
        guard !HydraStreamScroll.restoreLegacy else { return }
        page?.scriptScroller.scrollToFragment(fragment)
    }

    /// The top of the element a fragment names (id, else `<a name>`), document CSS px; nil until it is laid out.
    static func fragmentTop(_ fragment: String, in page: HydraStreamPage) -> CGFloat? {
        guard let rects = page.frame?.rects else { return nil }
        var named: HNode?
        var stack: [HNode] = [page.document]
        var visited = 0
        while let n = stack.popLast(), visited < 400_000 {
            visited += 1
            if n.nodeType == .element {
                if n.attributeValue("id") == fragment { named = n; break }
                if named == nil, n.tagName == "a", n.attributeValue("name") == fragment { named = n }
            }
            stack.append(contentsOf: n.children.reversed())
        }
        guard let node = named, let r = rects[node.id] else { return nil }
        return max(0, r.minY)
    }

    /// Pull to refresh: reloads and keeps the spinner until the new document is up (or 15 s).
    func pullToRefresh() async {
        let old = page
        reload()
        for _ in 0..<150 {
            try? await Task.sleep(for: .milliseconds(100))
            if page !== old || failure != nil || !isLoading { return }
        }
    }
}
#endif
