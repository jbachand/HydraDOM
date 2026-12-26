import Foundation
import CoreGraphics
import Just

// MARK: - CSSOM View geometry
//
// One implementation of the layout-dependent element and window APIs of CSSOM View for **both** engines: `offsetParent`
// / `offset*` (§7), `client*` (§7), `scroll*` get/set with clamping, `scrollTo` / `scrollBy` / `scrollIntoView` (§7,
// §4), `getBoundingClientRect` / `getClientRects` (§6.1), `elementFromPoint` / `elementsFromPoint` (§5) and the window
// scroll position. JeffJS's DOM bridge (engine package) and JSC's `JSElementBridge` each had their own approximations
// (JeffJS: `offsetParent` always `body`, offsets from the border edge, `client*` = border box, unclamped scrolling;
// JSC: no `offsetParent`, no element `scrollTo`); `ScriptEngine. installForcedLayoutFlush` now points the accessors of
// both at this class through one native, `__rnGeo`.
//
// Every read first runs the forced layout flush (`ScriptEngine. geometryFlush`), so the snapshot here is the layout of
// the current DOM.
//
// Layering: JS/ is compiled into the boot harness with DOM/CSS/Style only, so
// this file knows layout as plain data (`Snapshot`) pushed by the renderer
// model after every layout pass, and reaches the renderer (hit testing,
// scrolling the real views, used-value serialisation) through closures.

@JeffJSHostActor
final class CSSOMViewGeometry {

    /// Layout facts for the current document, in document coordinates at
    /// scroll offset 0 (what `CSSLayoutEngine.LayoutResult` produces).
    struct Snapshot {
        /// Border boxes, **untransformed** (offset*, client*, used values).
        var rects: [UUID: CGRect] = [:]
        /// Bounding boxes after `transform` (getBoundingClientRect).
        var visualRects: [UUID: CGRect] = [:]
        /// One border box per line box of an inline element (getClientRects).
        var inlinePaintBoxes: [UUID: [CGRect]] = [:]
        /// `position: fixed` boxes — laid out against the viewport.
        var fixedNodeIDs: Set<UUID> = []
        /// Computed styles of the laid-out tree.
        var styles: [UUID: ResolvedStyle] = [:]
        /// The layout viewport (initial containing block) size.
        var viewport: CGSize = .zero
        /// The viewport's scroll snap positions (CSS Scroll Snap 1; nil = the root has no `scroll-snap-type`).
        var rootSnap: ScrollSnapInfo?
    }

    private(set) var snapshot = Snapshot()

    nonisolated init() {}
    nonisolated(unsafe) var abortToken: AbortToken?
    /// Bumped by every `update`; caches keyed on it (used-value serialisation).
    private(set) var generation = 0
    /// Root scroll position (window.scrollX/Y, documentElement.scrollTop/Left).
    var rootScroll: CGPoint = .zero
    /// The visual viewport (CSSOM View §7.1, `window.visualViewport`, keyboard and the visual viewport fix). Safari
    /// keeps the *layout* viewport (innerHeight, `clientHeight`, `vh`, `@media`) when the software keyboard shows; only
    /// the visual viewport shrinks to the part above the keyboard. `keyboardInset` is how much of the layout viewport's
    /// bottom the keyboard covers (CSS px, 0 = no keyboard); `visualOffset` is the visual viewport's position inside
    /// the layout viewport (`offsetLeft`/`offsetTop`): non-zero only while the keyboard lets the page scroll past the
    /// layout viewport's maximum scroll position. Set by the renderer model (`PageEngine.keyboardViewportDidChange`,
    /// `handleRendererScroll`).
    var keyboardInset: CGFloat = 0
    var visualOffset: CGPoint = .zero
    /// Desktop view mode (HydraDOM's page scale): screen points per CSS px (`visualViewport.scale`,
    /// 980 px fit to the phone ≈ 0.41) and how far the page is pinched in from the fitting scale
    /// (the visual viewport is the layout viewport divided by it). 1 / 1 on the phone.
    var pageScale: CGFloat = 1
    var visualZoom: CGFloat = 1
    /// `scrollTop`/`scrollLeft` of element scroll containers, as last set by
    /// script (native user scrolling of inner scrollers is not mirrored yet).
    private var elementScroll: [UUID: CGPoint] = [:]
    private var planningScroll = false
    private var scrollSizeCache: [UUID: CGSize] = [:]
    private var documentExtentCache: CGSize?

    // Hooks installed by the renderer model.
    /// Elements under a viewport point, topmost first (the tap path's hit test).
    nonisolated(unsafe) var hitTestProvider: (@MainActor (CGPoint) -> [HNode])?
    /// Height of a `<textarea>`'s text wrapped at `width` (its content box width), any thread; installed by the model
    /// (layout measures text). A textarea's scrollHeight is its text's height, whatever its box height: a social site's
    /// comment box autosizes by shrinking `style.height` until `offsetHeight < scrollHeight`, and with scrollHeight =
    /// clientHeight that loop never ended (the comments page froze).
    nonisolated(unsafe) static var textControlContentHeight: ((HNode, ResolvedStyle, CGFloat) -> CGFloat)?
    /// A scroll position changed from script: `nil` node = the viewport.
    nonisolated(unsafe) var scrollRequestHandler: (@MainActor (HNode?, CGPoint) -> Void)?
    /// `getComputedStyle(el, pseudo).<property>` — resolved values (CSSOM §9),
    /// used values where CSSOM says so. `pseudo` is "" for the element.
    nonisolated(unsafe) var computedStyleProvider: (@MainActor (HNode, String, String) -> String)?
    /// `computedStyleProvider` plus the element's serialised values when the answer came from them (see
    /// `PageEngine.computedStyleEntry`): kept per (element, pseudo) until the next `update`.
    nonisolated(unsafe) var computedStyleEntryProvider: (@MainActor (HNode, String, String) -> (String, [String: String]?))?
    /// Geometry reads fix: a retail site reads ~2 500 computed-style properties a second while scrolling, each a hop to
    /// main (~45 µs, more behind main's work). The values main serialises for an element are valid until the next
    /// published layout (its own cache is cleared there), so the page thread keeps them for the same span.
    /// `HYDRADOM_GEO_CS_CACHE_LEGACY=1` = every read hops (A/B); `HYDRADOM_GEO_CS_VERIFY=1` = hop anyway and compare.
    private struct ComputedKey: Hashable { let id: UUID; let pseudo: String }
    private var computedCache: [ComputedKey: [String: String]] = [:]
    private var computedCacheGeneration = -1
    static let computedCacheLegacy = ProcessInfo.processInfo.environment["HYDRADOM_GEO_CS_CACHE_LEGACY"] == "1"
    static let computedCacheVerify = ProcessInfo.processInfo.environment["HYDRADOM_GEO_CS_VERIFY"] == "1"
    private var computedVerifyChecked = 0, computedVerifyBad = 0
    /// The property names a computed declaration enumerates (`length`/`item`).
    nonisolated(unsafe) var computedStylePropertyNames: [String] = []

    func update(_ new: Snapshot) {
        snapshot = new
        stylesReleased = false
        generation &+= 1
        scrollSizeCache.removeAll(keepingCapacity: true)
        scrollerMemo.removeAll(keepingCapacity: true)
        ancestorScrollMemo.removeAll(keepingCapacity: true)
        documentExtentCache = nil
        noteLayoutPublished()
    }

    /// Called on the main queue after a layout was published (`update`), once the current script has returned; several
    /// layouts in a row make one call, and calls are at least `layoutPublishedMinInterval` apart (a CSS animation
    /// publishes a layout every frame). `ScriptEngine` runs the IntersectionObserver / ResizeObserver steps from it.
    nonisolated(unsafe) var onLayoutPublished: (() -> Void)?
    var layoutPublishedMinInterval: CFTimeInterval = 0.1
    private var layoutPublishedPending = false
    private var lastLayoutPublishedCall: CFAbsoluteTime = 0

    private func noteLayoutPublished() {
        guard onLayoutPublished != nil, !layoutPublishedPending else { return }
        layoutPublishedPending = true
        let wait = max(0, lastLayoutPublishedCall + layoutPublishedMinInterval - CFAbsoluteTimeGetCurrent())
        HostHop.hostAfter(.now() + wait, execute: DispatchWorkItem { [weak self] in
            JeffJSHostActor.assumeIsolated {
                guard let self else { return }
                self.layoutPublishedPending = false
                self.lastLayoutPublishedCall = CFAbsoluteTimeGetCurrent()
                self.onLayoutPublished?()
            }
        })
    }

    /// perf fix (flush cost): drops the snapshot's reference to the style map while a forced flush edits that map in
    /// place (a second reference would make the edit copy every entry). The flush publishes a new snapshot before JS
    /// reads geometry again. `releaseStyles` ran since the last `update` (a social site reels fix, element `scrollTop`
    /// and scrolled-ancestor rects read 0 on a clean read with the styles released).
    private var stylesReleased = false
    /// The element scrollers of the snapshot whose styles were released (kept for those reads).
    private var releasedScrollers = Set<UUID>()

    var needsStyleSnapshot: Bool { snapshot.styles.isEmpty && !snapshot.rects.isEmpty }

    /// A clean layout read can follow a stylesheet release without a new layout pass.
    func restoreStyleSnapshot(_ styles: [UUID: ResolvedStyle]) {
        guard needsStyleSnapshot, !styles.isEmpty else { return }
        snapshot.styles = styles
        stylesReleased = false
        scrollSizeCache.removeAll(keepingCapacity: true)
        scrollerMemo.removeAll(keepingCapacity: true)
        ancestorScrollMemo.removeAll(keepingCapacity: true)
    }

    func releaseStyles() {
        if !stylesReleased {
            releasedScrollers.removeAll(keepingCapacity: true)
            for (id, st) in snapshot.styles where st.isScrollContainer { releasedScrollers.insert(id) }
        }
        stylesReleased = true
        snapshot.styles = [:]
        scrollerMemo.removeAll(keepingCapacity: true)
        ancestorScrollMemo.removeAll(keepingCapacity: true)
    }

    /// New document: forget scroll state.
    func reset() {
        snapshot = Snapshot()
        stylesReleased = false
        generation &+= 1
        rootScroll = .zero
        visualOffset = .zero
        elementScroll.removeAll()
        scrollSizeCache.removeAll()
        scrollerMemo.removeAll()
        ancestorScrollMemo.removeAll()
        documentExtentCache = nil
    }

    /// Search results page perf fix: `isElementScroller` per element for this snapshot. `scrollDelta` asked it of every
    /// ancestor of every read (47 levels on search results page, 4 `ResolvedStyle` copies + 2 `lowercased()` each): 22
    /// 000 `getBoundingClientRect`s per load cost 1.7 s of main thread on JeffJS. `HYDRADOM_GEO_SCROLLER_MEMO_LEGACY=1` = no
    /// memo (A/B).
    private var scrollerMemo: [UUID: Bool] = [:]
    /// `scrollDelta`'s element-scroller part per parent (and whether a fixed box stops it).
    private var ancestorScrollMemo: [UUID: (dx: CGFloat, dy: CGFloat, fixed: Bool)] = [:]
    private static let fixedScrollerLegacy = ProcessInfo.processInfo.environment["HYDRADOM_GEO_FIXED_SCROLLER_LEGACY"] == "1"
    private static let scrollerMemoLegacy = ProcessInfo.processInfo.environment["HYDRADOM_GEO_SCROLLER_MEMO_LEGACY"] == "1"

    private func isElementScrollerMemo(_ n: HNode) -> Bool {
        // Styles released (a clean read served from the published snapshot): an element with a
        // scroll position is one (only scrollers get one).
        if stylesReleased { return releasedScrollers.contains(n.id) }
        if Self.scrollerMemoLegacy { return isElementScroller(n) }
        if let known = scrollerMemo[n.id] { return known }
        let v = isElementScroller(n)
        scrollerMemo[n.id] = v
        return v
    }

    // MARK: Box basics

    private func style(_ n: HNode) -> ResolvedStyle? { snapshot.styles[n.id] }

    private func tag(_ n: HNode) -> String { (n.tagName ?? "").lowercased() }

    static func isConnected(_ n: HNode) -> Bool {
        var cur: HNode? = n
        var top = n
        while let c = cur { top = c; cur = c.parent }
        return top.nodeType == .document
    }

    // (The parent tests come first: `tag` allocates a lowercased string.)
    private func isRootElement(_ n: HNode) -> Bool {
        n.nodeType == .element && n.parent?.nodeType == .document && tag(n) == "html"
    }

    private func isBodyElement(_ n: HNode) -> Bool {
        n.nodeType == .element && n.parent.map(isRootElement) == true && tag(n) == "body"
    }

    private static let replacedTags: Set<String> = [
        "img", "video", "canvas", "input", "select", "textarea", "button",
        "iframe", "embed", "object", "svg", "progress", "meter", "audio"
    ]

    /// A non-replaced `display: inline` box (its geometry is its fragments).
    private func isInlineBox(_ n: HNode) -> Bool {
        guard let s = style(n) else { return false }
        return (s.display == .inline) && !Self.replacedTags.contains(tag(n))
    }

    /// The element's border boxes, untransformed: one per line box for an
    /// inline element, else its one box. Empty = no associated box.
    private func layoutBoxes(_ n: HNode) -> [CGRect] {
        if isInlineBox(n), let frags = snapshot.inlinePaintBoxes[n.id], !frags.isEmpty { return frags }
        if let split = splitInlineRects(n) { return split.rects }
        if let r = snapshot.rects[n.id] { return [r] }
        return []
    }

    /// A split inline box: its parts' fragments and the anonymous block around each block, in order, and how many
    /// belong to its first part (`SplitInlineClientRects`).
    private func splitInlineRects(_ n: HNode) -> (rects: [CGRect], firstPartCount: Int)? {
        guard isInlineBox(n), let r = snapshot.rects[n.id] else { return nil }
        return SplitInlineClientRects.rects(of: n.id, box: r)
    }

    private func hasBox(_ n: HNode) -> Bool {
        guard n.nodeType == .element, style(n)?.display != CSSDisplay.none else { return false }
        return snapshot.rects[n.id] != nil || snapshot.inlinePaintBoxes[n.id] != nil
    }

    /// One box metric of a frame's element (the page's own go through `perform`, after its layout flush; the browser's
    /// 76226cb, for a browser app frames: HydraFrameGeometry).
    func justMetric(_ n: HNode, _ metric: JustElementMetric) -> Double {
        switch metric {
        case .offsetTop: return Double(offsetLeftTop(n).y)
        case .offsetLeft: return Double(offsetLeftTop(n).x)
        case .offsetWidth: return Double(offsetSize(n).width.rounded())
        case .offsetHeight: return Double(offsetSize(n).height.rounded())
        case .clientTop: return Double(clientTopLeft(n).y.rounded())
        case .clientLeft: return Double(clientTopLeft(n).x.rounded())
        case .clientWidth: return Double(clientSize(n).width.rounded())
        case .clientHeight: return Double(clientSize(n).height.rounded())
        case .scrollTop: return Double(scrollPosition(n).y)
        case .scrollLeft: return Double(scrollPosition(n).x)
        case .scrollWidth: return Double(scrollSize(n).width.rounded())
        case .scrollHeight: return Double(scrollSize(n).height.rounded())
        }
    }

    func justPotentiallyScrollableBodyAxes(_ body: HNode) -> JustScrollableAxes {
        guard hasBox(body), let bodyStyle = style(body), let parent = body.parent,
              let parentStyle = style(parent) else { return [] }
        let bodyOverflow = bodyStyle.computedOverflow
        let parentOverflow = parentStyle.computedOverflow
        var result: JustScrollableAxes = []
        if parentOverflow.x != .visible && bodyOverflow.x != .visible && bodyOverflow.x != .clip {
            result.insert(.horizontal)
        }
        if parentOverflow.y != .visible && bodyOverflow.y != .visible && bodyOverflow.y != .clip {
            result.insert(.vertical)
        }
        return result
    }

    private func union(_ rects: [CGRect]) -> CGRect {
        guard var u = rects.first else { return .zero }
        for r in rects.dropFirst() { u = u.union(r) }
        return u
    }

    private func borders(_ s: ResolvedStyle?) -> (top: CGFloat, right: CGFloat, bottom: CGFloat, left: CGFloat) {
        guard let s else { return (0, 0, 0, 0) }
        return (s.border.topWidth ?? s.border.width, s.border.rightWidth ?? s.border.width,
                s.border.bottomWidth ?? s.border.width, s.border.leftWidth ?? s.border.width)
    }

    private func paddingBox(_ n: HNode) -> CGRect? {
        guard let r = snapshot.rects[n.id] else { return nil }
        let b = borders(style(n))
        return CGRect(x: r.minX + b.left, y: r.minY + b.top,
                      width: max(0, r.width - b.left - b.right),
                      height: max(0, r.height - b.top - b.bottom))
    }

    /// An element scroll container whose position script can read and set
    /// (Overflow 3: `hidden`/`scroll`/`auto`). The root and body scroll the
    /// viewport instead (their overflow propagates, Overflow 3 §3.3).
    private func isElementScroller(_ n: HNode) -> Bool {
        guard hasBox(n), !isRootElement(n), !isBodyElement(n), !isInlineBox(n),
              let s = style(n) else { return false }
        return s.isScrollContainer
    }

    // MARK: offset* (§7)

    /// CSSOM View §7 `offsetParent`.
    func offsetParent(_ n: HNode) -> HNode? {
        guard n.nodeType == .element, !isRootElement(n), !isBodyElement(n),
              Self.isConnected(n), hasBox(n) else { return nil }
        let ownPosition = style(n)?.position ?? .static
        if ownPosition == .fixed { return nil }
        var cur = n.parent
        while let a = cur, a.nodeType == .element {
            if isBodyElement(a) { return a }
            if let s = style(a), s.display != .contents {
                if s.position != .static { return a }
                if ownPosition == .static, ["td", "th", "table"].contains(tag(a)) { return a }
            }
            cur = a.parent
        }
        return nil
    }

    /// A `<br>` (WebKit `RenderLineBreak`, not a `RenderBox`): `offsetLeft/Top` start from (0, 0) and add only the box
    /// ancestors' locations, i.e. they are its nearest box ancestor's border-box origin (`aa<br>` in a div at (8, 16):
    /// 8/16, not the br's 25.8; in a `th`: 0/0)
    private func lineBreakAnchor(_ n: HNode) -> CGRect? {
        guard tag(n) == "br" else { return nil }
        var cur = n.parent
        while let a = cur, a.nodeType == .element {
            if let s = style(a), s.display != .contents, !isInlineBox(a), let r = snapshot.rects[a.id] { return r }
            cur = a.parent
        }
        return nil
    }

    func offsetLeftTop(_ n: HNode) -> CGPoint {
        guard hasBox(n), let first = lineBreakAnchor(n) ?? layoutBoxes(n).first else { return .zero }
        guard let p = offsetParent(n) else { return first.origin }
        if isBodyElement(p), (style(p)?.position ?? .static) == .static { return first.origin }
        guard let pr = layoutBoxes(p).first else { return first.origin }
        let b = borders(style(p))
        return CGPoint(x: first.minX - (pr.minX + b.left), y: first.minY - (pr.minY + b.top))
    }

    func offsetSize(_ n: HNode) -> CGSize {
        guard hasBox(n) else { return .zero }
        // A split inline box: its first part's box only (WebKit measures the
        // first box of the continuation chain — `<span>aa<div/>cc</span>` is
        // the 16x18 "aa" fragment, an empty first part 0x0).
        if let split = splitInlineRects(n), split.firstPartCount > 0 {
            return union(Array(split.rects.prefix(split.firstPartCount))).size
        }
        // A `<br>`: the enclosing integer rect of its box (WebKit
        // `RenderLineBreak::linesBoundingBox`: 0 wide at x 25.8 → 1, at x 8 → 0).
        if tag(n) == "br" {
            let r = union(layoutBoxes(n))
            func lu(_ v: CGFloat) -> CGFloat { (v * 64).rounded() / 64 }   // LayoutUnit
            return CGSize(width: ceil(lu(r.maxX)) - floor(lu(r.minX)), height: ceil(lu(r.maxY)) - floor(lu(r.minY)))
        }
        return union(layoutBoxes(n)).size
    }

    // MARK: client* (§7)

    func clientTopLeft(_ n: HNode) -> CGPoint {
        guard hasBox(n), !isInlineBox(n) else { return .zero }
        let b = borders(style(n))
        return CGPoint(x: b.left, y: b.top)
    }

    func clientSize(_ n: HNode) -> CGSize {
        if isRootElement(n) { return snapshot.viewport }
        guard hasBox(n), !isInlineBox(n), let p = paddingBox(n) else { return .zero }
        // iOS scrollbars overlay the content: no scrollbar gutter to subtract.
        return p.size
    }

    // MARK: scroll* (§7)

    /// Height/width of the document's scrollable overflow (the root scroller).
    private func documentExtent() -> CGSize {
        if let documentExtentCache { return documentExtentCache }
        var maxX = snapshot.viewport.width, maxY = snapshot.viewport.height
        for (id, r) in snapshot.rects where !snapshot.fixedNodeIDs.contains(id) {
            let v = snapshot.visualRects[id] ?? r
            maxX = max(maxX, v.maxX); maxY = max(maxY, v.maxY)
        }
        let size = CGSize(width: maxX, height: maxY)
        documentExtentCache = size
        return size
    }

    func scrollSize(_ n: HNode) -> CGSize {
        if isRootElement(n) { return documentExtent() }
        guard hasBox(n), !isInlineBox(n), let pad = paddingBox(n) else { return .zero }
        if let cached = scrollSizeCache[n.id] { return cached }
        // Scrollable overflow (Overflow 3 §2.2): the padding box, every descendant's border box (its transformed
        // bounds), not looking inside descendants that clip, plus the end padding after the content. An explicit stack
        // (main-thread stack fix, script reads run on the main thread, 1 MB on the iPhone, the recursion was 8.5 KB per
        // level).
        var content: CGRect?
        var visited = 0
        var pending: [HNode] = [n]
        walk: while let node = pending.popLast() {
            for child in node.children where child.nodeType == .element {
                visited += 1
                if visited > 50_000 { break walk }
                guard let s = style(child), s.display != .none else { continue }
                // A box that is itself `position: fixed` escapes the scroller; `fixedNodeIDs` also flags every
                // descendant of a fixed box, so inside a fixed scroller (a social site's Reels pager) it skipped all
                // the content: scrollHeight = clientHeight, scrollTop stuck at 0. `HYDRADOM_GEO_FIXED_SCROLLER_LEGACY=1` =
                // old.
                if Self.fixedScrollerLegacy ? snapshot.fixedNodeIDs.contains(child.id) : s.position == .fixed { continue }
                for r in layoutBoxes(child) {
                    let v = isInlineBox(child) ? r : (snapshot.visualRects[child.id] ?? r)
                    if v.width > 0 || v.height > 0 { content = content.map { $0.union(v) } ?? v }
                }
                if !(s.clipsOverflowX || s.clipsOverflowY) { pending.append(child) }
            }
        }
        var maxX = pad.maxX, maxY = pad.maxY
        if let c = content, let s = style(n) {
            maxX = max(maxX, c.maxX + s.padding.right)
            maxY = max(maxY, c.maxY + s.padding.bottom)
        }
        var size = CGSize(width: max(pad.width, maxX - pad.minX), height: max(pad.height, maxY - pad.minY))
        if (n.tagName ?? "").lowercased() == "textarea", let s = style(n), let measure = Self.textControlContentHeight {
            let text = measure(n, s, max(0, pad.width - s.padding.left - s.padding.right))
            size.height = max(size.height, s.padding.top + text + s.padding.bottom)
        }
        scrollSizeCache[n.id] = size
        return size
    }

    private func maxScroll(_ n: HNode) -> CGPoint {
        let s = scrollSize(n), c = clientSize(n)
        return CGPoint(x: max(0, (s.width - c.width).rounded(.down)), y: max(0, (s.height - c.height).rounded(.down)))
    }

    private func maxRootScroll() -> CGPoint {
        let e = documentExtent(), v = snapshot.viewport
        return CGPoint(x: max(0, e.width - v.width), y: max(0, e.height - v.height))
    }

    /// The layout viewport's maximum scroll position (the renderer model clamps
    /// `window.scrollY` to it while the keyboard lets the visual viewport go further).
    func layoutViewportMaxScroll() -> CGPoint { maxRootScroll() }

    func scrollPosition(_ n: HNode) -> CGPoint {
        if isRootElement(n) { return rootScroll }
        if stylesReleased {   // see `isElementScrollerMemo`; the native view keeps it in range
            guard releasedScrollers.contains(n.id) else { return .zero }
            let p = elementScroll[n.id] ?? .zero
            return CGPoint(x: max(0, p.x), y: max(0, p.y))
        }
        guard isElementScroller(n) else { return .zero }
        let p = elementScroll[n.id] ?? .zero
        let m = maxScroll(n)
        return CGPoint(x: min(max(0, p.x), m.x), y: min(max(0, p.y), m.y))
    }

    /// The clamped destination for an animated scroll. The caller has flushed layout.
    func scrollDestination(_ n: HNode, from current: CGPoint, left: Double?, top: Double?, relative: Bool) -> CGPoint? {
        let maxPosition: CGPoint
        if isRootElement(n) {
            maxPosition = maxRootScroll()
        } else {
            guard stylesReleased ? releasedScrollers.contains(n.id) : isElementScroller(n) else { return nil }
            maxPosition = maxScroll(n)
        }
        func axis(_ value: Double?, _ current: CGFloat, _ limit: CGFloat) -> CGFloat {
            guard let value else { return current }
            let destination = relative ? current + CGFloat(value) : CGFloat(value)
            return min(max(0, destination), limit)
        }
        return CGPoint(x: axis(left, current.x, maxPosition.x), y: axis(top, current.y, maxPosition.y))
    }

    /// Sets an element's scroll position (NaN = keep that axis). Returns the
    /// scroller that moved: `.root`, `.element`, or `.none`.
    enum ScrollChange: Int { case none = 0, element = 1, root = 2 }

    @discardableResult
    func setScrollPosition(_ n: HNode, x: Double, y: Double) -> ScrollChange {
        if isRootElement(n) { return setRootScroll(x: x, y: y) ? .root : .none }
        TouchScrollLog.note("script-scroll \(Self.describe(n)) x=\(x.isNaN ? "-" : "\(Int(x))") y=\(y.isNaN ? "-" : "\(Int(y))") released=\(stylesReleased) scroller=\(stylesReleased ? releasedScrollers.contains(n.id) : isElementScroller(n))")
        if stylesReleased {
            // Styles released (clean read path): no scroller check or clamp here; the native scroll view
            // clamps and reports the position it took back (`noteUserScroll`).
            guard releasedScrollers.contains(n.id) else { return .none }
            let cur = elementScroll[n.id] ?? .zero
            let next = CGPoint(x: x.isNaN ? cur.x : max(0, CGFloat(x)), y: y.isNaN ? cur.y : max(0, CGFloat(y)))
            guard next != cur else { return .none }
            elementScroll[n.id] = next
            ancestorScrollMemo.removeAll(keepingCapacity: true)
            requestScroll(n, next)
            return .element
        }
        guard isElementScroller(n) else { return .none }
        let cur = scrollPosition(n)
        let m = maxScroll(n)
        let nx = x.isNaN ? cur.x : min(max(0, CGFloat(x)), m.x)
        let ny = y.isNaN ? cur.y : min(max(0, CGFloat(y)), m.y)
        let next = CGPoint(x: nx, y: ny)
        guard next != cur else { return .none }
        elementScroll[n.id] = next
        ancestorScrollMemo.removeAll(keepingCapacity: true)
        requestScroll(n, next)
        return .element
    }

    /// Page report: what happened to element scroll positions and drag touches lately.
    nonisolated static func describe(_ n: HNode) -> String {
        var s = (n.tagName ?? "?").lowercased()
        if let id = n.attributes["id"], !id.isEmpty { s += "#" + id }
        if let c = n.attributes["class"], !c.isEmpty { s += "." + c.split(separator: " ").prefix(3).joined(separator: ".") }
        return s
    }

    /// The user scrolled the element's native scroll view to `p`: its scroll position, without asking the
    /// view to move (it is already there). True when it changed.
    func noteUserScroll(_ n: HNode, to p: CGPoint) -> Bool {
        // No scroller / clamp check here: between flushes the snapshot's styles are released
        // (`releaseStyles`), and the native view only scrolls within its own extent; reads clamp.
        guard !isRootElement(n) else { return false }
        let next = CGPoint(x: max(0, p.x), y: max(0, p.y))
        TouchScrollLog.note("user-scroll \(Self.describe(n)) → \(Int(next.x)),\(Int(next.y)) (was \((elementScroll[n.id]).map { "\(Int($0.x)),\(Int($0.y))" } ?? "-"))")
        guard next != (elementScroll[n.id] ?? .zero) else { return false }
        elementScroll[n.id] = next
        ancestorScrollMemo.removeAll(keepingCapacity: true)
        return true
    }

    /// A scroll from script: the native view moves on main (fire and forget).
    private func requestScroll(_ node: HNode?, _ offset: CGPoint) {
        guard !planningScroll, let handler = scrollRequestHandler else { return }
        nonisolated(unsafe) let n = node
        HostHop.toMain { handler(n, offset) }
    }

    @discardableResult
    func setRootScroll(x: Double, y: Double) -> Bool {
        let m = maxRootScroll()
        let nx = x.isNaN ? rootScroll.x : min(max(0, CGFloat(x)), m.x)
        var ny = y.isNaN ? rootScroll.y : min(max(0, CGFloat(y)), m.y)
        // CSS Scroll Snap 1 §6.3 (WebKit: `ScrollSnapPointSelectionMethod::Closest`): a script scroll of a
        // snapping viewport ends on the snap position closest to where it asked to go.
        if let info = snapshot.rootSnap, info.vertical, !y.isNaN {
            let snapped = CSSScrollSnap.closestY(info, destination: ny, origin: nil, velocity: 0, maxOffset: m.y)
            RootScrollSnap.current.noteScriptScroll(snapped.nodeID)
            if snapped.nodeID != nil {
                if CSSScrollSnap.debug { print("[ScrollSnap] script scroll \(Int(ny)) → \(Int(snapped.offset))") }
                ny = snapped.offset
            }
        }
        let next = CGPoint(x: nx, y: ny)
        guard next != rootScroll else { return false }
        rootScroll = next
        visualOffset = .zero   // the visual viewport follows the layout viewport's top
        requestScroll(nil, next)
        return true
    }

    /// Moves the visual viewport's top to document point `visualTop` while the keyboard
    /// is up: the layout viewport scrolls as far as it can, the rest is `visualOffset`
    /// (WebKit on iOS: the layout viewport contains the visual viewport). The native view
    /// is asked for the visual position (it scrolls the visible area).
    @discardableResult
    func setVisualTop(x: CGFloat, y: CGFloat) -> Bool {
        let m = maxRootScroll()
        let vy = min(max(0, y), m.y + keyboardInset)
        let lx = min(max(0, x), m.x)
        let ly = min(vy, m.y)
        let nextRoot = CGPoint(x: lx, y: ly), nextOffset = CGPoint(x: 0, y: vy - ly)
        guard nextRoot != rootScroll || nextOffset != visualOffset else { return false }
        rootScroll = nextRoot
        visualOffset = nextOffset
        requestScroll(nil, CGPoint(x: lx, y: vy))
        return true
    }

    // MARK: getBoundingClientRect / getClientRects (§6.1)

    /// Document → viewport: minus the scroll of every element scroller the box
    /// sits in, and minus the root scroll unless it is viewport-anchored.
    private func scrollDelta(_ n: HNode) -> CGPoint {
        // A fixed box is laid out against the viewport: nothing above it scrolls it.
        if snapshot.fixedNodeIDs.contains(n.id) { return .zero }
        // Search results page perf fix: the ancestors' part is the same for every child of one parent until the
        // snapshot or an element scroll moves.
        if !Self.scrollerMemoLegacy, let p = n.parent {
            if let m = ancestorScrollMemo[p.id] {
                return m.fixed ? CGPoint(x: m.dx, y: m.dy) : CGPoint(x: m.dx + rootScroll.x, y: m.dy + rootScroll.y)
            }
            var dx: CGFloat = 0, dy: CGFloat = 0
            var fixed = false
            var cur: HNode? = p
            while let a = cur, a.nodeType == .element {
                if elementScroll[a.id] != nil, isElementScrollerMemo(a) {
                    let q = scrollPosition(a)
                    dx += q.x; dy += q.y
                }
                if snapshot.fixedNodeIDs.contains(a.id) { fixed = true; break }
                cur = a.parent
            }
            ancestorScrollMemo[p.id] = (dx, dy, fixed)
            return fixed ? CGPoint(x: dx, y: dy) : CGPoint(x: dx + rootScroll.x, y: dy + rootScroll.y)
        }
        var dx: CGFloat = 0, dy: CGFloat = 0
        var cur = n.parent
        while let a = cur, a.nodeType == .element {
            // (A scroller script never scrolled is at 0,0 whatever its extent:
            // skip `scrollPosition`'s clamp, which measures `maxScroll`.)
            if (Self.scrollerMemoLegacy || elementScroll[a.id] != nil), isElementScrollerMemo(a) {
                let p = scrollPosition(a)
                dx += p.x; dy += p.y
            }
            if snapshot.fixedNodeIDs.contains(a.id) { return CGPoint(x: dx, y: dy) }
            cur = a.parent
        }
        return CGPoint(x: dx + rootScroll.x, y: dy + rootScroll.y)
    }

    /// Border boxes in viewport coordinates (transformed bounds for a box).
    func clientRects(_ n: HNode) -> [CGRect] {
        guard hasBox(n) else { return [] }
        let d = scrollDelta(n)
        let boxes: [CGRect]
        if isInlineBox(n), let frags = snapshot.inlinePaintBoxes[n.id], !frags.isEmpty {
            boxes = frags
        } else if let split = splitInlineRects(n) {
            boxes = split.rects
        } else if let r = snapshot.visualRects[n.id] ?? snapshot.rects[n.id] {
            boxes = [r]
        } else {
            boxes = []
        }
        return boxes.map { $0.offsetBy(dx: -d.x, dy: -d.y) }
    }

    func boundingClientRect(_ n: HNode) -> CGRect {
        boundingClientRectIfPresent(n) ?? .zero
    }

    func boundingClientRectIfPresent(_ n: HNode) -> CGRect? {
        let rs = clientRects(n)
        guard !rs.isEmpty else { return nil }
        // CSSOM View §6.1: the union of the non-empty rects (all empty → the first).
        let nonEmpty = rs.filter { $0.width != 0 || $0.height != 0 }
        return nonEmpty.isEmpty ? rs[0] : union(nonEmpty)
    }

    private func observationRect(_ rect: CGRect) -> JustLayoutRect {
        JustLayoutRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }

    private func observedClientBox(_ node: HNode) -> CGRect? {
        guard let box = paddingBox(node) else { return nil }
        let delta = scrollDelta(node)
        return box.offsetBy(dx: -delta.x, dy: -delta.y)
    }

    func justObservationBox(_ node: HNode) -> JustLayoutBox? {
        guard let visual = boundingClientRectIfPresent(node), let s = style(node) else { return nil }
        let client = observedClientBox(node)
        let inline = isInlineBox(node)
        let untransformed = snapshot.rects[node.id] ?? .zero
        let contentWidth = max(0, (client?.width ?? 0) - s.padding.left - s.padding.right)
        let contentHeight = max(0, (client?.height ?? 0) - s.padding.top - s.padding.bottom)
        return JustLayoutBox(borderBox: observationRect(visual), contentWidth: inline ? 0 : contentWidth,
                             contentHeight: inline ? 0 : contentHeight, paddingLeft: inline ? 0 : s.padding.left,
                             paddingTop: inline ? 0 : s.padding.top, clientBox: client.map(observationRect),
                             borderWidth: inline ? 0 : untransformed.width, borderHeight: inline ? 0 : untransformed.height)
    }

    func justClippedBounds(_ node: HNode, root: HNode?) -> JustLayoutRect? {
        guard let box = boundingClientRectIfPresent(node) else { return nil }
        var left = box.minX, right = box.maxX, top = box.minY, bottom = box.maxY
        var ancestor = node.parent ?? node.shadowHost
        while let current = ancestor, current != root {
            if !isRootElement(current), !isBodyElement(current), let s = style(current),
               (s.clipsOverflowX || s.clipsOverflowY), let clip = observedClientBox(current) {
                if s.clipsOverflowX { left = max(left, clip.minX); right = min(right, clip.maxX) }
                if s.clipsOverflowY { top = max(top, clip.minY); bottom = min(bottom, clip.maxY) }
                if left > right || top > bottom { return nil }
            }
            ancestor = current.parent ?? current.shadowHost
        }
        return JustLayoutRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    // MARK: scrollIntoView (§7 "scroll a target into view")

    enum Alignment { case start, center, end, nearest, centerIfNeeded
        init(_ s: String?, default d: Alignment) {
            switch s?.lowercased() {
            case "start": self = .start
            case "center": self = .center
            case "end": self = .end
            case "nearest": self = .nearest
            // Internal (not a ScrollLogicalPosition): WebKit's `alignCenterIfNeeded`, what
            // `focus()` reveals the element with (fully visible: no scroll; partly: the
            // closest edge; hidden: centred). Keyboard and the visual viewport fix.
            case "center-if-needed": self = .centerIfNeeded
            default: self = d
            }
        }
    }

    /// One axis of "determine the scroll-into-view position".
    private static func target(elementStart es: CGFloat, elementSize esz: CGFloat,
                               portStart ps: CGFloat, portSize psz: CGFloat,
                               current: CGFloat, align: Alignment) -> CGFloat {
        let ee = es + esz, pe = ps + psz
        switch align {
        case .start: return current + (es - ps)
        case .end: return current + (ee - pe)
        case .center: return current + (es + esz / 2 - (ps + psz / 2))
        case .centerIfNeeded:
            if es >= ps && ee <= pe { return current }
            if ee <= ps || es >= pe { return current + (es + esz / 2 - (ps + psz / 2)) }
            return target(elementStart: es, elementSize: esz, portStart: ps, portSize: psz, current: current, align: .nearest)
        case .nearest:
            if es <= ps && ee >= pe { return current }
            if (es < ps && esz <= psz) || (ee > pe && esz > psz) { return current + (es - ps) }
            if (es < ps && esz > psz) || (ee > pe && esz <= psz) { return current + (ee - pe) }
            return current
        }
    }

    /// Resolve nested smooth scroll destinations without sending the temporary positions to UIKit.
    func scrollIntoViewDestinations(_ node: HNode, block: Alignment, inline: Alignment) -> [(HNode?, CGPoint)] {
        let originalScrolls = elementScroll, originalRoot = rootScroll, originalVisual = visualOffset
        planningScroll = true
        defer {
            elementScroll = originalScrolls
            rootScroll = originalRoot
            visualOffset = originalVisual
            ancestorScrollMemo.removeAll(keepingCapacity: true)
            planningScroll = false
        }
        return scrollIntoView(node, block: block, inline: inline).map { scroller in
            (scroller, scroller.map(scrollPosition) ?? rootScroll)
        }
    }

    /// Scrolls every scroller that contains `n`, innermost first, then the
    /// viewport. Returns the scrollers that moved (`nil` = the viewport).
    func scrollIntoView(_ n: HNode, block: Alignment, inline: Alignment) -> [HNode?] {
        guard hasBox(n) else { return [] }
        var moved: [HNode?] = []
        var cur = n.parent
        while let a = cur, a.nodeType == .element {
            if isElementScroller(a), let port = paddingBox(a) {
                // Both boxes in viewport coordinates: the element's after the
                // scrolls already applied, the scrollport where `a` sits now.
                let e = boundingClientRect(n)
                let d = scrollDelta(a)
                let p = port.offsetBy(dx: -d.x, dy: -d.y)
                let pos = scrollPosition(a)
                let tx = Self.target(elementStart: e.minX, elementSize: e.width, portStart: p.minX,
                                     portSize: p.width, current: pos.x, align: inline)
                let ty = Self.target(elementStart: e.minY, elementSize: e.height, portStart: p.minY,
                                     portSize: p.height, current: pos.y, align: block)
                if setScrollPosition(a, x: Double(tx), y: Double(ty)) != .none { moved.append(a) }
            }
            if snapshot.fixedNodeIDs.contains(a.id) { return moved }   // the viewport does not move it
            cur = a.parent
        }
        if snapshot.fixedNodeIDs.contains(n.id) { return moved }
        let e = boundingClientRect(n)
        let v = snapshot.viewport
        if keyboardInset > 0 {
            // Keyboard up: the element is revealed in the *visual* viewport (WebKit on iOS
            // scrolls to the unobscured rect), which may sit below the layout viewport's top.
            let vh = max(1, v.height - keyboardInset)
            let tx = Self.target(elementStart: e.minX, elementSize: e.width, portStart: visualOffset.x, portSize: v.width,
                                 current: rootScroll.x + visualOffset.x, align: inline)
            let ty = Self.target(elementStart: e.minY, elementSize: e.height, portStart: visualOffset.y, portSize: vh,
                                 current: rootScroll.y + visualOffset.y, align: block)
            if setVisualTop(x: tx, y: ty) { moved.append(nil) }
            return moved
        }
        let tx = Self.target(elementStart: e.minX, elementSize: e.width, portStart: 0, portSize: v.width,
                             current: rootScroll.x, align: inline)
        let ty = Self.target(elementStart: e.minY, elementSize: e.height, portStart: 0, portSize: v.height,
                             current: rootScroll.y, align: block)
        if setRootScroll(x: Double(tx), y: Double(ty)) { moved.append(nil) }
        return moved
    }

    // MARK: elementFromPoint (§5)

    func elementsFromPoint(x: Double, y: Double) -> [HNode] {
        hitTestElements(x: x, y: y) ?? []
    }

    func hitTestElements(x: Double, y: Double) -> [HNode]? {
        let v = snapshot.viewport
        guard x.isFinite, y.isFinite, x >= 0, y >= 0, v.width > 0, v.height > 0,
              CGFloat(x) <= v.width, CGFloat(y) <= v.height,
              let provider = hitTestProvider else { return nil }
        if GeoProfile.enabled {
            let t0 = TaskClock.now()
            let r = HostHop.mainSync(abortToken, fallback: []) { provider(CGPoint(x: x, y: y)) }
            GeoProfile.shared.add("efp:mainSync", TaskClock.now() &- t0)
            return r
        }
        return HostHop.mainSync(abortToken, fallback: []) { provider(CGPoint(x: x, y: y)) }
    }

    // MARK: The one native entry point (`__rnGeo(op, el, a, b, c, d)`)

    /// What a geometry op hands back to JS; each engine adapter converts it.
    enum Result {
        case undefined
        case number(Double)
        case node(HNode?)
        /// `nil` entries mean the document (a scrolled viewport).
        case nodes([HNode?])
        case numbers([Double])
        case string(String)
        case strings([String])
    }

    /// Op codes shared with `ScriptEngine.cssomViewGlue`.
    enum Op: Int {
        case flush = 0, offsetParent, offsetLeft, offsetTop, offsetWidth, offsetHeight
        case clientLeft, clientTop, clientWidth, clientHeight
        case scrollWidth, scrollHeight, scrollLeft, scrollTop
        case setScrollLeft, setScrollTop
        case boundingClientRect, clientRects
        case scrollTo, scrollBy, scrollIntoView
        case elementsFromPoint
        case windowScrollX, windowScrollY, windowScrollTo, windowScrollBy
        case computedStyle, computedStyleNames
        /// `[keyboardInset, offsetLeft, offsetTop]` of the visual viewport (`visualViewportGlue`).
        case visualViewport
    }

    /// perf fix (scroll flushes, 2026-09-29): whether a read needs the forced
    /// style + layout flush first. The viewport's scroll position
    /// (`window.scrollX/Y`, `pageX/YOffset`, the root element's
    /// `scrollTop`/`scrollLeft`) is `rootScroll`, which only the native scroll
    /// view and script scrolls move — layout never clamps it here — so those
    /// reads never flush (a `scroll` handler that reads `scrollY` after another
    /// task dirtied the tree no longer pays for that task's layout).
    /// `HYDRADOM_GEO_SCROLL_READ_FLUSH=1` = every op flushes (A/B).
    static let scrollReadsFlush = ProcessInfo.processInfo.environment["HYDRADOM_GEO_SCROLL_READ_FLUSH"] == "1"
    static func opNeedsLayout(_ rawOp: Int, node: HNode?) -> Bool {
        guard !scrollReadsFlush, let op = Op(rawValue: rawOp) else { return true }
        switch op {
        case .windowScrollX, .windowScrollY, .visualViewport: return false
        case .scrollLeft, .scrollTop:
            guard let n = node, n.nodeType == .element, n.parent?.nodeType == .document else { return true }
            return (n.tagName ?? "").lowercased() != "html"
        default: return true
        }
    }

    /// `long` attributes are reported rounded, as WebKit does (`offset*`,
    /// `client*`, `scrollWidth/Height`).
    private static func long(_ v: CGFloat) -> Result { .number(Double(v.rounded())) }

    func perform(_ rawOp: Int, node: HNode?, a: Double, b: Double, s1: String?, s2: String?) -> Result {
        guard let op = Op(rawValue: rawOp) else { return .undefined }
        switch op {
        case .flush: return .undefined
        case .windowScrollX: return .number(Double(rootScroll.x))
        case .windowScrollY: return .number(Double(rootScroll.y))
        case .windowScrollTo:
            return .number(setRootScroll(x: a.isFinite || a.isNaN ? a : 0, y: b.isFinite || b.isNaN ? b : 0) ? 2 : 0)
        case .windowScrollBy:
            let dx = a.isFinite ? a : 0, dy = b.isFinite ? b : 0
            return .number(setRootScroll(x: Double(rootScroll.x) + dx, y: Double(rootScroll.y) + dy) ? 2 : 0)
        case .elementsFromPoint: return .nodes(elementsFromPoint(x: a, y: b))
        case .computedStyleNames: return .strings(computedStylePropertyNames)
        case .visualViewport:
            return .numbers([Double(keyboardInset), Double(visualOffset.x), Double(visualOffset.y),
                             Double(pageScale), Double(visualZoom)])
        default: break
        }
        guard let n = node, n.nodeType == .element else {
            switch op {
            case .offsetParent: return .node(nil)
            case .boundingClientRect: return .numbers([0, 0, 0, 0])
            case .clientRects, .scrollIntoView: return .numbers([])
            case .computedStyle: return .string("")
            default: return .number(0)
            }
        }
        switch op {
        case .offsetParent: return .node(offsetParent(n))
        case .offsetLeft: return Self.long(offsetLeftTop(n).x)
        case .offsetTop: return Self.long(offsetLeftTop(n).y)
        case .offsetWidth: return Self.long(offsetSize(n).width)
        case .offsetHeight: return Self.long(offsetSize(n).height)
        case .clientLeft: return Self.long(clientTopLeft(n).x)
        case .clientTop: return Self.long(clientTopLeft(n).y)
        case .clientWidth: return Self.long(clientSize(n).width)
        case .clientHeight: return Self.long(clientSize(n).height)
        case .scrollWidth: return Self.long(scrollSize(n).width)
        case .scrollHeight: return Self.long(scrollSize(n).height)
        case .scrollLeft: return .number(Double(scrollPosition(n).x))
        case .scrollTop: return .number(Double(scrollPosition(n).y))
        case .setScrollLeft:
            return .number(Double(setScrollPosition(n, x: a.isFinite ? a : 0, y: .nan).rawValue))
        case .setScrollTop:
            return .number(Double(setScrollPosition(n, x: .nan, y: a.isFinite ? a : 0).rawValue))
        case .scrollTo:
            return .number(Double(setScrollPosition(n, x: a.isFinite || a.isNaN ? a : 0,
                                                    y: b.isFinite || b.isNaN ? b : 0).rawValue))
        case .scrollBy:
            let cur = scrollPosition(n)
            return .number(Double(setScrollPosition(n, x: Double(cur.x) + (a.isFinite ? a : 0),
                                                    y: Double(cur.y) + (b.isFinite ? b : 0)).rawValue))
        case .boundingClientRect:
            let r = boundingClientRect(n)
            return .numbers([Double(r.minX), Double(r.minY), Double(r.width), Double(r.height)])
        case .clientRects:
            return .numbers(clientRects(n).flatMap { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] })
        case .scrollIntoView:
            return .nodes(scrollIntoView(n, block: Alignment(s1, default: .start), inline: Alignment(s2, default: .nearest)))
        case .computedStyle:
            if !Self.computedCacheLegacy, let entry = computedStyleEntryProvider {
                return .string(cachedComputedStyle(n, pseudo: s1 ?? "", property: s2 ?? "", entry))
            }
            guard let provider = computedStyleProvider else { return .string("") }
            let pseudo = s1 ?? "", property = s2 ?? ""
            if GeoProfile.enabled {
                let t0 = TaskClock.now()
                let box = GeoProfile.NsBox()
                let r = HostHop.mainSync(abortToken, fallback: "") { () -> String in
                    let a = TaskClock.now(); let v = provider(n, pseudo, property); box.ns = TaskClock.now() &- a; return v }
                let t1 = TaskClock.now()
                GeoProfile.shared.add("csm:body", box.ns)
                GeoProfile.shared.add("csq:queue+wake", (t1 &- t0) &- box.ns)
                return .string(r)
            }
            return .string(HostHop.mainSync(abortToken, fallback: "") { provider(n, pseudo, property) })
        default:
            return .undefined
        }
    }
}

extension CSSOMViewGeometry {
    /// getComputedStyle through the page-thread cache of main's serialised values (see `computedCache`).
    fileprivate func cachedComputedStyle(_ n: HNode, pseudo: String, property: String,
                                         _ entry: @escaping @MainActor (HNode, String, String) -> (String, [String: String]?)) -> String {
        if computedCacheGeneration != generation {
            computedCache.removeAll(keepingCapacity: true)
            computedCacheGeneration = generation
        }
        let key = ComputedKey(id: n.id, pseudo: pseudo.lowercased())
        // Main answers custom properties and `content` from the live style, before its own cache: so do we (hop).
        if !property.hasPrefix("--"), property != "content", let values = computedCache[key] {
            var hit = values[property]
            if hit == nil, property == "float" || property == "css-float" { hit = values["float"] ?? "none" }
            if let hit {
                if GeoProfile.enabled { GeoProfile.shared.add("csc:hit", 0) }
                if Self.computedCacheVerify {
                    let (truth, _) = HostHop.mainSync(abortToken, fallback: (hit, nil)) { entry(n, pseudo, property) }
                    computedVerifyChecked += 1
                    if truth != hit {
                        computedVerifyBad += 1
                        print("[GeoCSVerify] mismatch <\(n.tagName ?? "?")> \(pseudo)\(property): cached=\(hit) main=\(truth)")
                    }
                    if computedVerifyChecked % 2000 == 0 { print("[GeoCSVerify] checked=\(computedVerifyChecked) mismatches=\(computedVerifyBad)") }
                }
                return hit
            }
        }
        let t0: UInt64 = GeoProfile.enabled ? TaskClock.now() : 0
        let (value, values) = HostHop.mainSync(abortToken, fallback: ("", nil)) { entry(n, pseudo, property) }
        if GeoProfile.enabled { GeoProfile.shared.add("csq:mainSync(miss)", TaskClock.now() &- t0) }
        // A publish that landed while we waited belongs to the next read (the generation check above clears it then).
        if let values { computedCache[key] = values }
        return value
    }
}

// MARK: - The visual viewport (keyboard and the visual viewport fix)
//
// CSSOM View §7.1 `VisualViewport` on both engines, installed by `ScriptEngine. installForcedLayoutFlush` right after
// `cssomViewGlue` (before the Safari surface passes, so `SafariSurfaceOrder` finds the real members on
// `VisualViewport.prototype` and only orders, attributes and marks them native — a stub interface from the chrome stubs
// is upgraded in place). `window.visualViewport` is an instance (prototype chain VisualViewport → EventTarget, as in
// WebKit; it used to be a plain object with copies of innerWidth/innerHeight and no events). Values: width = innerWidth
// (no pinch zoom: scale 1), height = innerHeight minus the part of the layout viewport the software keyboard covers,
// offsetLeft/offsetTop = the visual viewport inside the layout viewport, pageLeft/pageTop = scrollX/Y + offset (op 28
// of `__rnGeo`: `keyboardInset`, `visualOffset`; frame realms: no keyboard). Events (WebKit's rendering-update order):
// `resize` when width/height change, then `scroll` when offset*/page* change (WebKit fires the latter on an ordinary
// page scroll too), fired by `window.__rnVisualViewportChanged()` — called by the host on every scroll
// (`ScriptEngine.visualViewportDidChange`) and keyboard change, and by `__notifyViewport` after a layout-viewport
// resize. `focus()` also reveals the element (HTML focusing steps + WebKit's `revealFocusedElement`:
// `scrollIntoViewIfNeeded` with alignCenterIfNeeded) unless `{preventScroll: true}`.
@JeffJSHostActor
extension CSSOMViewGeometry {
    nonisolated static let visualViewportGlue = #"""
(function () {
  var W = window, G = W.__rnGeo;
  if (typeof G !== 'function' || typeof W.__rnVisualViewportChanged === 'function') return;
  var D = Object.defineProperty, gpo = Object.getPrototypeOf, hop = Object.prototype.hasOwnProperty;
  var ET = typeof W.EventTarget === 'function' ? W.EventTarget : null;
  var etp = ET && ET.prototype;
  var hasET = !!(etp && typeof etp.addEventListener === 'function' && typeof etp.dispatchEvent === 'function');
  var VV = W.VisualViewport;
  if (typeof VV !== 'function') {
    VV = function VisualViewport() { throw new TypeError('Illegal constructor'); };
    try { D(W, 'VisualViewport', { value: VV, writable: true, enumerable: false, configurable: true }); } catch (e) {}
  }
  var P = VV.prototype;
  if (!P || typeof P !== 'object') {
    P = {};
    try { D(VV, 'prototype', { value: P, writable: false, enumerable: false, configurable: false }); } catch (e) {}
  }
  if (!hop.call(P, 'constructor')) { try { D(P, 'constructor', { value: VV, writable: true, enumerable: false, configurable: true }); } catch (e) {} }
  if (etp && gpo(P) !== etp) { try { Object.setPrototypeOf(P, etp); } catch (e) {} }
  if (ET && gpo(VV) !== ET) { try { Object.setPrototypeOf(VV, ET); } catch (e) {} }
  if (typeof Symbol === 'function' && Symbol.toStringTag && !hop.call(P, Symbol.toStringTag)) {
    try { D(P, Symbol.toStringTag, { value: 'VisualViewport', writable: false, enumerable: false, configurable: true }); } catch (e) {}
  }
  var inst = Object.create(P);
  function num(v) { return (typeof v === 'number' && v === v && v !== Infinity && v !== -Infinity) ? v : 0; }
  function state() {
    var r = null;
    try { if (W.top === W || W.top == null) r = G(28, null); } catch (e) { r = null; }
    var inset = r ? num(r[0]) : 0, oL = r ? num(r[1]) : 0, oT = r ? num(r[2]) : 0;
    var sc = r && r.length > 3 && num(r[3]) > 0 ? num(r[3]) : 1, z = r && r.length > 4 && num(r[4]) > 0 ? num(r[4]) : 1;
    return { w: num(W.innerWidth) / z, h: Math.max(0, num(W.innerHeight) - inset) / z, oL: oL, oT: oT,
             pL: num(W.scrollX) + oL, pT: num(W.scrollY) + oT, s: sc };
  }
  function own(self, name) {
    if (self !== inst) throw new TypeError('The VisualViewport.' + name + ' getter can only be used on instances of VisualViewport');
  }
  // Accessors and methods are made from accessor / method definitions: named like WebKit's
  // ("get width"), no own `prototype`, nothing extra to enumerate.
  function attr(name, pick) {
    var g = Object.getOwnPropertyDescriptor({ get [name]() { own(this, name); return pick(state()); } }, name).get;
    try { D(P, name, { get: g, set: undefined, enumerable: true, configurable: true }); } catch (e) {}
  }
  attr('offsetLeft', function (s) { return s.oL; });
  attr('offsetTop', function (s) { return s.oT; });
  attr('pageLeft', function (s) { return s.pL; });
  attr('pageTop', function (s) { return s.pT; });
  attr('width', function (s) { return s.w; });
  attr('height', function (s) { return s.h; });
  attr('scale', function (s) { return s.s; });
  // Listeners: EventTarget's (JeffJS: the engine's, on any object); JSC has no working
  // EventTarget, so the instance gets a minimal one of its own.
  var add, dispatch;
  if (hasET) {
    add = etp.addEventListener; dispatch = etp.dispatchEvent;
  } else {
    var L = {};
    var m = {
      addEventListener(t, f) {
        if (!f) return; t = String(t); var a = L[t] || (L[t] = []); if (a.indexOf(f) < 0) a.push(f);
      },
      removeEventListener(t, f) {
        var a = L[String(t)]; if (!a) return; var i = a.indexOf(f); if (i >= 0) a.splice(i, 1);
      },
      dispatchEvent(ev) {
        var a = (L[ev && ev.type] || []).slice();
        try { D(ev, 'target', { value: inst, configurable: true }); D(ev, 'currentTarget', { value: inst, configurable: true }); } catch (e) {}
        for (var i = 0; i < a.length; i++) {
          try { if (typeof a[i] === 'function') a[i].call(inst, ev); else if (a[i] && typeof a[i].handleEvent === 'function') a[i].handleEvent(ev); }
          catch (e) { if (typeof console !== 'undefined' && console.error) console.error(e); }
        }
        return !(ev && ev.defaultPrevented);
      }
    };
    add = m.addEventListener; dispatch = m.dispatchEvent;
    for (var k in m) { try { D(P, k, { value: m[k], writable: true, enumerable: true, configurable: true }); } catch (e) {} }
  }
  // Event handler IDL attributes (HTML §8.1.8.1): the handler's listener is registered at the
  // first non-null assignment, in listener order.
  var handlers = { resize: null, scroll: null };
  function handlerAttr(type) {
    var name = 'on' + type, registered = false;
    var d = Object.getOwnPropertyDescriptor({
      get [name]() { own(this, name); return handlers[type]; },
      set [name](v) {
        own(this, name);
        handlers[type] = (typeof v === 'function') ? v : null;
        if (handlers[type] && !registered) {
          registered = true;
          try {
            add.call(inst, type, function (ev) {
              var h = handlers[type];
              if (typeof h === 'function' && h.call(inst, ev) === false && ev && ev.cancelable && typeof ev.preventDefault === 'function') ev.preventDefault();
            });
          } catch (e) {}
        }
      }
    }, name);
    var g = d.get, s = d.set;
    try { D(P, name, { get: g, set: s, enumerable: true, configurable: true }); } catch (e) {}
  }
  handlerAttr('resize');
  handlerAttr('scroll');
  function fire(type) {
    var ev = null;
    try {
      ev = typeof W.__nativeMakeEvent === 'function'
        ? W.__nativeMakeEvent('Event', type, { bubbles: false, cancelable: false, isTrusted: true })
        : new Event(type, { bubbles: false, cancelable: false });
    } catch (e) { ev = null; }
    if (ev) { try { dispatch.call(inst, ev); } catch (e) {} }
  }
  var last = state();
  try { D(W, 'visualViewport', { value: inst, writable: true, enumerable: true, configurable: true }); } catch (e) { try { W.visualViewport = inst; } catch (e2) {} }
  D(W, '__rnVisualViewportChanged', { value: function () {
    var s = state();
    var resized = s.w !== last.w || s.h !== last.h;
    var scrolled = s.oL !== last.oL || s.oT !== last.oT || s.pL !== last.pL || s.pT !== last.pT;
    last = s;
    if (resized) fire('resize');
    if (scrolled) fire('scroll');
    return (resized ? 1 : 0) | (scrolled ? 2 : 0);
  }, writable: true, enumerable: false, configurable: true });
  // focus(): reveal the newly focused element (alignCenterIfNeeded) unless preventScroll.
  try {
    var EP = typeof W.Element === 'function' ? W.Element.prototype : null;
    var SIV = EP && typeof EP.scrollIntoView === 'function' ? EP.scrollIntoView : null;
    var probe = document.createElement('input'), q = probe, owner = null;
    while (q && !owner) { q = gpo(q); if (q && hop.call(q, 'focus')) owner = q; }
    var fd = owner ? Object.getOwnPropertyDescriptor(owner, 'focus') : null;
    if (SIV && fd && typeof fd.value === 'function') {
      var orig = fd.value;
      var focus = ({ focus(options) {
        var was = document.activeElement;
        var r = orig.apply(this, arguments);
        var keep = options !== null && typeof options === 'object' && !!options.preventScroll;
        if (!keep && this !== was && document.activeElement === this) {
          try { SIV.call(this, { block: 'center-if-needed', inline: 'center-if-needed' }); } catch (e) {}
        }
        return r;
      } }).focus;
      try { D(focus, 'length', { value: orig.length, writable: false, enumerable: false, configurable: true }); } catch (e) {}
      D(owner, 'focus', { value: focus, writable: fd.writable, enumerable: fd.enumerable, configurable: fd.configurable });
    }
  } catch (e) {}
})();
"""#
}

/// Ring of recent element-scroll and drag-touch events for Save Page Report (a social site Reels / carousel debugging,
/// 2026-10-18). Locked: written from the page thread and main.
nonisolated enum TouchScrollLog {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lines: [String] = []
    nonisolated(unsafe) private static let t0 = CFAbsoluteTimeGetCurrent()
    static func note(_ s: @autoclosure () -> String) {
        let line = String(format: "%7.0f ", (CFAbsoluteTimeGetCurrent() - t0) * 1000) + s()
        lock.lock(); lines.append(line); if lines.count > 120 { lines.removeFirst(lines.count - 120) }; lock.unlock()
    }
    static func reportLines() -> [String] { lock.lock(); defer { lock.unlock() }; return lines.isEmpty ? ["(none)"] : lines }
}

// MARK: - HYDRADOM_GEO_PROFILE (geometry read profile, 2026-10-24)
//
// `HYDRADOM_GEO_PROFILE=1`: every `__rnGeo` call is timed on the page thread and split by path —
// `noflush` (scroll position reads), `clean` (answered from the published snapshot), `flush`
// (a forced flush: queue wait until main starts it + the flush until it published), plus the main
// hops inside ops (`cs.main` getComputedStyle, `efp.main` elementsFromPoint). Flushes are also
// bucketed by why the read was dirty (script write in this task / an earlier task / the model's
// own reason: `jsLayoutDirty` cause, pass in flight, sheets) and by the flush's outcome (mode).
// The JS call site of every flush (first non-glue frame) is counted. `HYDRADOM_GEO_PROFILE_DUMP_AT_MS=a,b,…`
// (process uptime) prints `[GeoProfile]` blocks and resets the counters at each mark;
// `HYDRADOM_GEO_PROFILE_SITES=0` skips the call-site capture.
nonisolated final class GeoProfile: @unchecked Sendable {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_GEO_PROFILE"] != nil
    static let shared = GeoProfile()
    static let sites = ProcessInfo.processInfo.environment["HYDRADOM_GEO_PROFILE_SITES"] != "0"
    final class NsBox: @unchecked Sendable { var ns: UInt64 = 0 }

    struct Bucket { var calls = 0; var ns: UInt64 = 0; var maxNs: UInt64 = 0
        mutating func add(_ d: UInt64) { calls += 1; ns &+= d; if d > maxNs { maxNs = d } } }

    private let lock = NSLock()
    private var buckets: [String: Bucket] = [:]
    private var dumpMarks: [Double]
    private var nextMark = 0
    private var windowStartNs: UInt64 = TaskClock.now()
    private var busyNs: UInt64 = 0
    private var taskStartNs: UInt64 = 0
    private var cpuAtWindowStart: UInt64 = 0
    /// CPU time of the calling thread (dumps run on the page thread).
    static func threadCPUNs() -> UInt64 {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let port = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, port) }
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let u = UInt64(info.user_time.seconds) * 1_000_000_000 + UInt64(info.user_time.microseconds) * 1000
        let st = UInt64(info.system_time.seconds) * 1_000_000_000 + UInt64(info.system_time.microseconds) * 1000
        return u + st
    }

    // Main side: the reason the model's layout is not clean (set where the flag flips) and the last read flush's outcome.
    private var mainUnclean = ""
    private var mainStartNs: UInt64 = 0
    private var mainOutcome = ""

    static let processStartNs: UInt64 = {
        var info = kinfo_proc(); var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return TaskClock.now() }
        let tv = info.kp_proc.p_un.__p_starttime
        let startWall = Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
        let ageNs = (Date().timeIntervalSince1970 - startWall) * 1e9
        return TaskClock.now() &- UInt64(max(0, ageNs))
    }()

    init() {
        dumpMarks = (ProcessInfo.processInfo.environment["HYDRADOM_GEO_PROFILE_DUMP_AT_MS"] ?? "")
            .split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.sorted()
        _ = Self.processStartNs
    }

    func add(_ key: String, _ ns: UInt64) { lock.lock(); buckets[key, default: Bucket()].add(ns); lock.unlock() }

    // Page thread task accounting (TaskClock.enter/leave).
    func taskEnter(_ now: UInt64) { taskStartNs = now }
    func taskLeave(_ now: UInt64) {
        lock.lock()
        if taskStartNs != 0, now > taskStartNs { busyNs &+= now - taskStartNs }
        taskStartNs = 0
        lock.unlock()
        maybeDump(now)
    }

    func setMainUnclean(_ why: String) { lock.lock(); mainUnclean = why; lock.unlock() }
    var mainUncleanReason: String { lock.lock(); defer { lock.unlock() }; return mainUnclean }
    func noteMainStart() { lock.lock(); mainStartNs = TaskClock.now(); mainOutcome = ""; lock.unlock() }
    func noteMainOutcome(_ s: String) { lock.lock(); mainOutcome = mainOutcome.isEmpty ? s : mainOutcome + "+" + s; lock.unlock() }
    func takeMain() -> (UInt64, String) { lock.lock(); defer { lock.unlock() }; let r = (mainStartNs, mainOutcome); mainStartNs = 0; return r }

    private var requestedLabel: String?
    /// `HYDRADOM_DEVICE_SCRIPT` `geodump <label>`: the next page-thread task end dumps.
    func requestDump(_ label: String) { lock.lock(); requestedLabel = label; lock.unlock() }

    func maybeDump(_ now: UInt64 = TaskClock.now()) {
        lock.lock(); let req = requestedLabel; requestedLabel = nil; lock.unlock()
        if let req { dump(label: req, now: now); return }
        guard nextMark < dumpMarks.count else { return }
        let uptimeMs = Double(now &- Self.processStartNs) / 1e6
        guard uptimeMs >= dumpMarks[nextMark] else { return }
        while nextMark < dumpMarks.count, uptimeMs >= dumpMarks[nextMark] { nextMark += 1 }
        dump(label: "@\(Int(uptimeMs))ms", now: now)
    }

    func dump(label: String, now: UInt64) {
        lock.lock()
        let b = buckets, busy = busyNs, wall = now &- windowStartNs
        buckets.removeAll(); busyNs = 0; windowStartNs = now
        let cpuNow = Self.threadCPUNs(), cpu = cpuNow &- cpuAtWindowStart
        cpuAtWindowStart = cpuNow
        lock.unlock()
        func ms(_ ns: UInt64) -> String { String(format: "%.1f", Double(ns) / 1e6) }
        let total = b["total"] ?? Bucket()
        var lines = ["[GeoProfile] \(label) window=\(ms(wall))ms busy=\(ms(busy))ms pageCPU=\(ms(cpu))ms geo=\(ms(total.ns))ms (\(busy > 0 ? String(format: "%.1f", 100 * Double(total.ns) / Double(busy)) : "-")% of busy) calls=\(total.calls)"]
        for prefix in ["path:", "op:", "flushq:", "flushm:", "mainph:", "inc:", "cause:", "outcome:", "site:", "csq:", "csm:", "csc:", "efp:"] {
            let rows = b.filter { $0.key.hasPrefix(prefix) }.sorted { $0.value.ns > $1.value.ns }
            if rows.isEmpty { continue }
            let limit = prefix == "site:" ? 25 : (prefix == "outcome:" || prefix == "cause:" ? 20 : 30)
            for (k, v) in rows.prefix(limit) {
                lines.append("[GeoProfile]   \(k) calls=\(v.calls) ms=\(ms(v.ns)) avgUs=\(v.calls > 0 ? Int(Double(v.ns) / Double(v.calls) / 1000) : 0) maxMs=\(ms(v.maxNs))")
            }
        }
        print(lines.joined(separator: "\n"))
        fflush(stdout)
    }

}
