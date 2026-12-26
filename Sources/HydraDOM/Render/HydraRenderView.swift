#if canImport(UIKit)
import Just
import UIKit
import SwiftUI
import simd

// MARK: - HydraDOM v2 page view (phase 1, 2026-09-30)
//
// With the "HydraDOM v2 (GPU render)" toggle on, `RenderPageView.rendererContent`
// shows `HydraRendererView` **instead of** `UIKitNodeRendererView`; nothing else in
// the page pipeline changes (the UIKit renderer is not created at all).
//
// Per render it builds a `HydraDisplayList` from the published layout
// (`HydraDisplayListBuilder`; since phase 3 on the `HydraBuildWorker` thread,
// incrementally — `HydraBuildSession.swift`) and rasterises it with
// `HydraCGPainter` into 512 pt tiles of a document-sized view, on a background
// queue for the tiles near the visible area (synchronously for visible tiles that
// are stale at a layout pass — the comparison capture lays the view out first).
// `position: fixed` layers are a viewport-sized overlay kept at the scroll offset.
// Taps resolve against the list's hit regions (topmost = last) and go through the
// engine's tap path (click events, then the link's default action).
//
// The SwiftUI view is a **shell** view hosting the `HydraRenderView` as its first subview. The shell comes from
// `makeShell`: a plain `HydraShellView` by default (the package); the browser passes an empty `UIKitRenderView`, which
// it never updates, so every browser tool that finds "the render view" in the window works unchanged on the Hydra
// paint.

/// The default shell around a `HydraRenderView` (an app that is not the browser).
final class HydraShellView: UIView {}

struct HydraRendererView: UIViewRepresentable {
    /// The app the page view reports to (HydraPageHost.swift; the browser's `PageEngine`).
    let host: any HydraPageHost
    let document: HNode
    let styleMap: [UUID: ResolvedStyle]
    let rects: [UUID: CGRect]?
    let hints: RendererLayoutHints
    let baseURL: URL
    let viewport: CSSViewport
    let renderToken: Int
    /// Per-node VDOM render tokens (incremental builds: DOM-level changes).
    var renderTokens: [UUID: Int] = [:]
    /// Desktop view mode: screen points per CSS px at which the layout viewport fits the screen width
    /// (Safari's "Request Desktop Website" initial scale); 1 = no page zoom (the phone layout).
    var fitScale: CGFloat = 1
    let onNavigate: (URL) -> Void
    /// The shell view (see the header); the browser passes `{ UIKitRenderView() }`.
    var makeShell: () -> UIView = { HydraShellView() }
    /// The host's network policy for what the renderer fetches (images, `@font-face` sources); nil = every URL.
    var allowsNetworkURL: ((URL) -> Bool)? = nil

    func makeUIView(context: Context) -> UIView {
        let shell = makeShell()
        let hydra = HydraRenderView(frame: CGRect(x: 0, y: 0, width: CGFloat(viewport.width), height: CGFloat(viewport.height)))
        shell.addSubview(hydra)
        let tap = UITapGestureRecognizer(target: hydra, action: #selector(HydraRenderView.handleTap(_:)))
        tap.cancelsTouchesInView = false
        shell.addGestureRecognizer(tap)
        if HydraTouchForwarder.enabled { shell.addGestureRecognizer(HydraTouchForwarder(hydra: hydra)) }
        hydra.textSelection.install(on: shell, tap: tap)   // long press selects page text (HydraTextSelection.swift)
        // Desktop view mode's pinch zoom (inactive while the page is not zoomable).
        let pinch = UIPinchGestureRecognizer(target: hydra, action: #selector(HydraRenderView.handlePinch(_:)))
        pinch.delegate = hydra
        pinch.isEnabled = false
        shell.addGestureRecognizer(pinch)
        hydra.pinchRecognizer = pinch
        return shell
    }

    func updateUIView(_ shell: UIView, context: Context) {
        guard let hydra = shell.subviews.first as? HydraRenderView else { return }
        let host = self.host
        hydra.extendsUnderBottomChrome = host.extendsUnderBottomChrome
        hydra.allowsStationaryBackend = host.allowsStationaryBackend
        hydra.onTap = { node, point, completion in host.handleRendererTap(node: node, at: point, completion: completion) }
        hydra.textEditor.onTextInput = { node, key, code, data, inputType, value, selectionAfterEdit in
            host.handleRendererTextInput(node: node, key: key, code: code, data: data, inputType: inputType, value: value, selectionAfterEdit: selectionAfterEdit)
        }
        hydra.textEditor.onTextSelection = host.reportsTextSelection ? { node, range, value, initial in
            host.handleRendererTextSelection(node: node, range: range, value: value, initial: initial)
        } : nil
        hydra.textEditor.onFocusChange = { node, focused in host.handleRendererFocusChange(node: node, focused: focused) }
        hydra.onScroll = { offset in host.handleRendererScroll(offset: offset) }
        hydra.onScrollerScroll = { node, offset in host.handleRendererElementScroll(node: node, offset: offset) }
        hydra.onTouchPhase = { node, phase, point in host.handleRendererTouchPhase(node: node, phase: phase, at: point) }
        hydra.imageDidDecode = { node, eventKey in host.handleImageDidDecode(node: node, eventKey: eventKey) }
        hydra.treeWriter = host.treeWriter
        hydra.treeWrote = host.treeWrote
        hydra.onNavigate = onNavigate
        hydra.onPageScale = { scale, fit in host.handlePageScale(scale, fit: fit) }
        hydra.onNewDocument = { host.hydraWillShowNewDocument() }
        host.hydraViewDidAttach(hydra)
        hydra.setFitScale(fitScale)
        hydra.allowsNetworkURL = allowsNetworkURL
        hydra.onPainted = { [weak shell] document, rects, size in
            let scrollY = shell.flatMap { s in RenderScrollGeometry.hostingScrollView(of: s).map { RenderScrollGeometry.visibleDocumentTop(of: s, in: $0) } } ?? 0
            host.hydraDidPaint(document: document, rects: rects, viewportSize: size, scroll: CGPoint(x: 0, y: scrollY))
        }
        hydra.update(document: document, styleMap: styleMap, rects: rects, hints: hints, baseURL: baseURL,
                     viewport: viewport, renderToken: renderToken, renderTokens: renderTokens)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        let w = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? CGFloat(viewport.width)
        let hydra = uiView.subviews.first as? HydraRenderView
        if let hydra, hydra.isPageZoomed {
            // Desktop view mode: the document at the page scale (the scroll view's content size).
            return hydra.scaledContentSize(viewport: viewport)
        }
        let h = max(CGFloat(viewport.height), hydra?.documentHeight ?? 0, 1)
        return CGSize(width: w, height: min(h, 2_000_000))
    }
}

/// One rasterised band of the document.
private final class HydraTileView: UIView {
    var generation = -1
    var pending = false
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = false
        layer.contentsGravity = .resize
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

@MainActor
final class HydraRenderView: UIView, CanvasBitmapObserver {
    /// The page runs on under the host's collapsible bottom bar (`HydraPageHost.extendsUnderBottomChrome`):
    /// the view also covers the safe-area strip below the layout viewport.
    var extendsUnderBottomChrome = false
    /// The package's hosts (`HydraStaticHost`, `HydraStreamHost`) let the page run on under the home indicator, as
    /// the CG tiles always did (they cover the whole scroll view): the stationary Metal view used to stop at the
    /// bottom safe area and leave that strip blank (2026-12-24, Metal vs CG picture check).
    /// `HYDRADOM_PACKAGE_SAFE_AREA_LEGACY=1` = the Metal view stops at the layout viewport (old).
    /// `HydraPageHost.allowsStationaryBackend`: false = the backend's view lives inside this view, clipped to it.
    var allowsStationaryBackend = true
    private var backendIsStationary: Bool { allowsStationaryBackend && backend?.wantsStationaryView == true }
    static let streamStationaryLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_STATIONARY_LEGACY"] == "1"
        if on { print("[Hydra] stream pages: stationary Metal view over the hosting scroll view (HYDRADOM_STREAM_STATIONARY_LEGACY=1)") }
        return on
    }()
    static let urlStationaryLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_URL_STATIONARY_LEGACY"] == "1"
        if on { print("[Hydra] URL stream pages: Metal view inside the scrolling page (HYDRADOM_URL_STATIONARY_LEGACY=1)") }
        return on
    }()
    static let packageHostsCoverBottomSafeArea: Bool = {
        let legacy = ProcessInfo.processInfo.environment["HYDRADOM_PACKAGE_SAFE_AREA_LEGACY"] == "1"
        if legacy { print("[Hydra] package hosts: Metal view stops above the bottom safe area (HYDRADOM_PACKAGE_SAFE_AREA_LEGACY=1)") }
        return !legacy
    }()
    /// Page-text selection (HydraTextSelection.swift) and the text nodes of the shown list's glyph runs.
    lazy var textSelection = HydraTextSelection(view: self)
    /// VoiceOver's view of the page (HydraAccessibility.swift).
    lazy var accessibility = HydraAccessibilityController(view: self)
    private(set) var textNodes: [String: HNode] = [:]
    // Hooks (the engine's tap / scroll / image paths).
    var onTap: ((HNode, CGPoint, @escaping (Bool) -> Void) -> Void)?
    var onScroll: ((CGPoint) -> Void)?
    /// The user scrolled a hosted inner scroller (its element, `scrollLeft/Top`).
    var onScrollerScroll: ((HNode, CGPoint) -> Void)?
    /// A drag's touch phase at its start target (`HydraTouchForwarding.swift`): 0 start, 1 move, 2 end,
    /// 3 cancel; viewport point.
    var onTouchPhase: ((HNode, Int, CGPoint) -> Void)?

    /// Viewport point of a point in this view.
    func viewportPoint(_ p: CGPoint) -> CGPoint {
        let o = currentDocumentOffset()
        return CGPoint(x: p.x - o.x, y: p.y - o.y)
    }

    /// Effective `touch-action` of a touch starting on `node` (Pointer Events 3 §9.1: the intersection
    /// of the element's and its ancestors' values).
    func effectiveTouchAction(of node: HNode) -> CSSTouchAction {
        var t = CSSTouchAction.auto
        var cur: HNode? = node
        var hops = 0
        while let c = cur, hops < 512 {
            if let st = input?.styles[c.id] { t.formIntersection(st.touchAction.union(.doubleTapZoom)) }
            if let e = tapEntry(c) { cur = e.flatParent ?? e.parent } else { cur = c.flatTreeParent ?? c.parent }
            hops += 1
        }
        return t
    }

    // MARK: Tap snapshot (2026-12-24, `HydraTapSnapshot`)

    /// The shown list's tap snapshot (nil = legacy, or no list yet): taps, touches and links resolve nodes from it.
    private var tapSnapshot: HydraTapSnapshot?
    /// The tap haptic for hosts with no haptic of their own (stream pages set it; the browser app's model fires
    /// `TapHaptics`).
    var tapHaptics = false
    /// Lookups the snapshot did not have (they read the tree); `HYDRADOM_TAP_SNAPSHOT_DEBUG=1` prints each.
    private var tapSnapshotMisses = 0
    private func tapEntry(_ n: HNode) -> HydraTapSnapshot.Entry? {
        guard let snap = tapSnapshot else { return nil }
        if let e = snap.entry(n) { return e }
        tapSnapshotMisses += 1
        if HydraTapSnapshot.debug { print("[HydraTap] miss #\(tapSnapshotMisses): a node outside the snapshot reads the tree") }
        return nil
    }
    private func tapParent(_ n: HNode) -> HNode? { tapEntry(n).map { $0.parent } ?? n.parent }
    private func tapIsPseudo(_ n: HNode) -> Bool { tapEntry(n)?.isPseudo ?? (n.tagName == PseudoElementStore.tagName) }
    private func tapCanEdit(_ n: HNode) -> Bool {
        if let snap = tapSnapshot, snap.entry(n) != nil { return snap.editable.contains(n.id) }
        return HydraTextEditor.canEdit(n)
    }

    /// Switches the page scroll view's and the hosted scrollers' pans (a touch whose `touch-action`
    /// forbids native panning).
    func setNativePansEnabled(_ on: Bool) {
        (hostingScrollView ?? RenderScrollGeometry.hostingScrollView(of: self))?.panGestureRecognizer.isEnabled = on
        for v in scrollerViews.values { v.panGestureRecognizer.isEnabled = on }
    }
    var imageDidDecode: ((HNode, String?) -> Void)?
    /// Where this view's tree writes run (`HydraPageHost.treeWriter`; nil = inline on main).
    var treeWriter: ((@escaping @Sendable () -> Void) -> Void)?
    /// `HydraPageHost.treeWrote`: told (where the write ran) of each node a renderer write changed.
    var treeWrote: (@Sendable (HNode) -> Void)?

    /// The view's writes to the document (build attribute writes, image stamps): inline on main by default; on the
    /// page thread when the page's render pass lives there (HydraDOM stage 2). Each write re-checks the current
    /// value where it runs.
    private func writeTree(_ node: HNode, _ ops: [(name: String, value: String?)]) {
        guard !ops.isEmpty else { return }
        let wrote = treeWrote
        let apply: @Sendable (HNode) -> Void = { [ops] n in
            var changed = false
            for op in ops {
                if let v = op.value {
                    if n.attributes[op.name] != v { n.setAttribute(name: op.name, value: v); changed = true }
                } else if n.attributes[op.name] != nil {
                    n.removeAttribute(name: op.name); changed = true
                }
            }
            if changed { wrote?(n) }
        }
        guard let treeWriter else { apply(node); return }
        let boxed = UncheckedSend(node)
        treeWriter { apply(boxed.value) }
    }
    var onNavigate: ((URL) -> Void)?
    /// A built list was applied (the header's Web Vitals: this is the paint with HydraDOM on).
    var onPainted: ((HNode, [UUID: CGRect]?, CGSize) -> Void)?
    /// The host's network policy (`HydraRendererView.allowsNetworkURL`): a refused http(s) image or font is not
    /// fetched. nil = every URL.
    var allowsNetworkURL: ((URL) -> Bool)?
    /// The native field over a focused text control (`HydraTextEditing.swift`).
    let textEditor = HydraTextEditor()
    // Script may focus a replacement before the display list contains its box.
    private var editorCoverage: HydraEditorCoverage?
    @HWeakRef private var pendingEditorFocus: HNode?
    static let pendingFocusLockedLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_PENDING_FOCUS_LOCKED_LEGACY"] == "1"
        if on { print("[Hydra] pending editor focus read under the tree lock each frame (HYDRADOM_PENDING_FOCUS_LOCKED_LEGACY=1)") }
        return on
    }()
    private var pendingEditorSequence = 0
    /// `<video>` players over the painted page (`HydraVideoOverlay.swift`).
    let videoOverlays = HydraVideoOverlays()
    /// The shown list's `.video` draws: element id + content box (document coordinates).
    private var videoDraws: [(id: String, content: CGRect)] = []

    // MARK: Page scale (Desktop view mode)
    //
    // Safari's "Request Desktop Website": the page is laid out at a desktop layout viewport (980 CSS px,
    // `RenderPageView.desktopLayoutWidth`) and shown zoomed out to fit the screen width; pinch zoom changes
    // the scale between that fit and 5x. This view stays in CSS px (bounds = the document) and carries
    // the scale as its transform (anchor top-left) inside the inert shell, which SwiftUI sizes to the
    // scaled document (`scaledContentSize`). So every conversion through this view — taps
    // (`location(in:)`), the scroll offset (`currentDocumentOffset`), hosted scrollers, drags — is in
    // CSS px with no change; the stationary Metal view gets the same scale as its own transform and
    // renders at screen scale × page scale (`HydraBackend.setPageScale`). Phone mode: fit = 1, nothing
    // here runs.

    /// Screen points per CSS px now.
    private(set) var pageScale: CGFloat = 1
    /// The fitting scale (the smallest); 1 = the page is not zoomable.
    private(set) var minimumPageScale: CGFloat = 1
    static let maximumPageScale: CGFloat = 5
    var isPageZoomed: Bool { minimumPageScale < 0.999 }
    /// A pinch in progress: the page scale it started at and the document point under the fingers.
    private var pinchStart: (scale: CGFloat, doc: CGPoint)?
    private var lastViewport: CSSViewport?
    weak var pinchRecognizer: UIPinchGestureRecognizer?
    /// The page scale changed (`visualViewport.scale` / size): scale, fitting scale.
    var onPageScale: ((CGFloat, CGFloat) -> Void)?
    /// A new document (base URL changed) is about to be shown (`HydraPageHost.hydraWillShowNewDocument`).
    var onNewDocument: (() -> Void)?

    /// Screen points per CSS px at which the layout viewport fits the page area (from SwiftUI).
    private var layoutFitScale: CGFloat = 1

    func setFitScale(_ fit: CGFloat) {
        let fit = min(1, max(0.05, fit))
        guard abs(fit - layoutFitScale) > 0.0005 else { return }
        layoutFitScale = fit
        updateMinimumPageScale(force: true)
    }

    /// WebKit's initial scale: the layout viewport fits the page area, shrunk further so content wider
    /// than it fits too (a 1400 px page in a 980 px viewport shows whole at 402 / 1400, as the WKWebView
    /// reference does), never below WebKit's 0.25. Followed while the user has not pinched.
    private func updateMinimumPageScale(force: Bool = false) {
        var fit = layoutFitScale
        if fit < 0.999, let list {
            let layoutW = max(1, CGFloat(list.viewport.w))
            // Only the iPhone variant (`HYDRADOM_DESKTOP_PROFILE_IPHONE=1`) shrinks to fit wider content: the Mac profile
            // shows the 1280 px viewport, as a Mac window would (a retail site's carousels measured 3 648 px and shrank
            // the page to a strip).
            if DeviceProfile.desktopProfileIPhone {
                contentWidth = shrinkToFitWidth(layoutWidth: layoutW)
                fit = max(0.25, min(fit, fit * layoutW / max(layoutW, contentWidth)))
            } else {
                contentWidth = layoutW
            }
        }
        let unzoomed = abs(pageScale - minimumPageScale) < 0.0005
        guard force || abs(fit - minimumPageScale) > 0.0005 else { return }
        minimumPageScale = fit
        if force || unzoomed || pageScale < fit { pageScale = fit }
        if fit < 0.999 {
            print("[Hydra] page scale \(String(format: "%.3f", pageScale)) fit \(String(format: "%.3f", fit)) layout fit \(String(format: "%.3f", layoutFitScale)) content width \(Int(contentWidth))")
        }
        pinchRecognizer?.isEnabled = isPageZoomed
        applyPageGeometry()
        backend?.setPageScale(isPageZoomed ? pageScale : 1)
        onPageScale?(pageScale, layoutFitScale)
        invalidateHostSize()
        setNeedsLayout()
    }

    /// A new document: back to the fitting scale (Safari resets the zoom per navigation).
    private func resetPageScale() {
        guard isPageZoomed, abs(pageScale - minimumPageScale) > 0.0005 else { return }
        pageScale = minimumPageScale
        applyPageGeometry()
        backend?.setPageScale(pageScale)
        onPageScale?(pageScale, layoutFitScale)
        invalidateHostSize()
    }

    /// The document's horizontal scrollable overflow (CSS px) when it is wider than the layout viewport.
    private var contentWidth: CGFloat = 0

    /// The layout width of the document (CSS px): the layout viewport, or wider content.
    private var documentWidth: CGFloat {
        guard let list else { return bounds.width }
        return max(CGFloat(list.viewport.w), contentWidth)
    }

    /// The right edge of the root's scrollable overflow: boxes not inside a box that clips horizontally,
    /// not `position: fixed`; none past the layout viewport when the root / body clips (`overflow-x:
    /// hidden` on either propagates to the viewport).
    private func shrinkToFitWidth(layoutWidth: CGFloat) -> CGFloat {
        guard let input, let rects = lastRects else { return layoutWidth }
        var maxX = layoutWidth
        var stack: [HNode] = [input.document]
        var visited = 0
        while let node = stack.popLast(), visited < 60_000 {
            for child in node.flatTreeChildren where child.nodeType == .element {
                visited += 1
                guard let st = input.styles[child.id], st.display != .none, st.position != .fixed else { continue }
                let tag = (child.tagName ?? "").lowercased()
                let root = tag == "html" || tag == "body"
                if root, st.computedOverflowX == .hidden || st.computedOverflowX == .clip { return layoutWidth }
                if let r = rects[child.id], r.maxX.isFinite, r.width > 0 || r.height > 0 { maxX = max(maxX, r.maxX) }
                if root || !st.clipsOverflowX { stack.append(child) }
            }
        }
        return min(maxX, layoutWidth * 4)
    }

    func scaledContentSize(viewport: CSSViewport) -> CGSize {
        let w = max(CGFloat(viewport.width), contentWidth)
        let h = max(CGFloat(viewport.height), documentHeight, 1)
        return CGSize(width: (w * pageScale).rounded(.up), height: min((h * pageScale).rounded(.up), 2_000_000))
    }

    /// Bounds = the document in CSS px, transform = the page scale, origin at the shell's top-left.
    private func applyPageGeometry() {
        guard isPageZoomed else {
            if !transform.isIdentity {
                transform = .identity
                layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
                frame = CGRect(origin: .zero, size: bounds.size)
            }
            return
        }
        let size = CGSize(width: max(1, documentWidth.rounded(.up)), height: max(1, documentHeight, CGFloat(list?.viewport.h ?? 1)))
        if layer.anchorPoint != .zero { layer.anchorPoint = .zero }
        // Compared with a tolerance: a transform read back from the layer is not bit-equal, and
        // re-setting it each pass re-dirtied the layout forever.
        if !Self.near(transform, pageScale) { transform = CGAffineTransform(scaleX: pageScale, y: pageScale) }
        if abs(bounds.width - size.width) > 0.01 || abs(bounds.height - size.height) > 0.01 || bounds.origin != .zero {
            bounds = CGRect(origin: .zero, size: size)
        }
        if abs(layer.position.x) > 0.001 || abs(layer.position.y) > 0.001 { layer.position = .zero }
    }

    /// Pinch zoom (Desktop view mode only): the document point under the fingers stays under them. While
    /// the fingers move only this view's transform, the scroll view's content size / offset and the
    /// stationary view's transform change (no recompile, no relayout: the page keeps its layout viewport,
    /// as in Safari); at the end the backend re-renders at the new scale.
    @objc func handlePinch(_ g: UIPinchGestureRecognizer) {
        guard isPageZoomed, let sv = hostingScrollView ?? RenderScrollGeometry.hostingScrollView(of: self) else { return }
        switch g.state {
        case .began:
            pinchStart = (pageScale, g.location(in: self))
            sv.panGestureRecognizer.isEnabled = false   // the fingers drive the offset themselves
            sv.panGestureRecognizer.isEnabled = true
        case .changed:
            guard let start = pinchStart else { return }
            let target = min(Self.maximumPageScale, max(minimumPageScale, start.scale * g.scale))
            setLivePageScale(target, keeping: start.doc, at: g.location(in: sv), in: sv)
        default:
            handlePinchEnded()
        }
    }

    private func handlePinchEnded() {
        guard pinchStart != nil else { return }
        pinchStart = nil
        commitPageScale()
    }

    /// Safari's zoom on focus (Desktop view mode): a text control whose text would show below 16 pt on screen zooms the
    /// page so it reads at 16 pt (never past the maximum), the control near the top of the visible area, horizontally
    /// centred (left-aligned when wider than the screen). At 1280 px fit to a phone the fields were ~6 pt tall and
    /// their text unreadable while typing (a page's login, 2026-10-20). `HYDRADOM_FOCUS_ZOOM=0` = off. True when it
    /// zoomed.
    static let focusZoom = ProcessInfo.processInfo.environment["HYDRADOM_FOCUS_ZOOM"] != "0"
    private func zoomToFocusedControl(_ node: HNode, rect: CGRect, fixed: Bool) -> Bool {
        guard Self.focusZoom, isPageZoomed, !fixed, pinchStart == nil,
              let sv = hostingScrollView ?? RenderScrollGeometry.hostingScrollView(of: self) else { return false }
        let font = max(1, input?.styles[node.id]?.fontSize ?? 16)
        let target = min(Self.maximumPageScale, 16 / font)
        guard target > pageScale + 0.01 else { return false }
        let inset = sv.adjustedContentInset
        let screenW = sv.bounds.width - inset.left - inset.right
        let x = max(8, (screenW - rect.width * target) / 2)
        let anchor = CGPoint(x: sv.bounds.minX + inset.left + x, y: sv.bounds.minY + inset.top + 80)
        setLivePageScale(target, keeping: CGPoint(x: rect.minX, y: rect.minY), at: anchor, in: sv)
        commitPageScale()
        return true
    }

    /// The live page scale becomes the rendered one (pinch end, focus zoom).
    private func commitPageScale() {
        backend?.setPageScale(pageScale)
        onPageScale?(pageScale, layoutFitScale)
        for t in tiles.values { t.generation = -1 }   // the CG tiles re-raster at the new scale
        invalidateHostSize()
        setNeedsLayout()
        scheduleVisibleTiles()
        print("[Hydra] page scale \(String(format: "%.3f", pageScale)) (fit \(String(format: "%.3f", minimumPageScale)))")
    }

    /// `HYDRADOM_TEST_PINCH=<factor>[,<delay s>]`: a scripted pinch (simulator check) through the pinch path,
    /// about the page area's centre, that long (default 4 s) after the first zoomable list.
    private static let testPinch: (factor: CGFloat, delay: Double)? = {
        guard let raw = ProcessInfo.processInfo.environment["HYDRADOM_TEST_PINCH"] else { return nil }
        let p = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard let f = p.first, f > 0 else { return nil }
        return (CGFloat(f), p.count > 1 ? p[1] : 4)
    }()
    private var testPinchScheduled = false

    private func scheduleTestPinch() {
        guard let t = Self.testPinch, !testPinchScheduled, isPageZoomed else { return }
        testPinchScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + t.delay) { [weak self] in
            guard let self, let sv = self.hostingScrollView ?? RenderScrollGeometry.hostingScrollView(of: self) else { return }
            // The fingers' centroid, fixed on screen (scroll-view visible coordinates).
            let visible = CGPoint(x: sv.bounds.width / 2, y: sv.bounds.height / 3)
            func center() -> CGPoint { CGPoint(x: sv.bounds.minX + visible.x, y: sv.bounds.minY + visible.y) }
            let start = self.pageScale
            let doc = self.convert(center(), from: sv)
            print("[Hydra] test pinch x\(t.factor) from \(String(format: "%.3f", start)) at doc (\(Int(doc.x)),\(Int(doc.y)))")
            for i in 1...10 {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.03) { [weak self] in
                    guard let self else { return }
                    let target = min(Self.maximumPageScale, max(self.minimumPageScale, start * (1 + (t.factor - 1) * CGFloat(i) / 10)))
                    self.setLivePageScale(target, keeping: doc, at: center(), in: sv)
                    if i == 10 {
                        self.pinchStart = (start, doc)
                        self.handlePinchEnded()
                        let now = self.convert(center(), from: sv)
                        print("[Hydra] test pinch done scale \(String(format: "%.3f", self.pageScale)) doc under centre now (\(Int(now.x)),\(Int(now.y))) offset \(sv.contentOffset) content \(sv.contentSize)")
                    }
                }
            }
        }
    }

    /// Sets the page scale now with `doc` (document CSS px) kept at `point` (scroll-view coordinates).
    private func setLivePageScale(_ scale: CGFloat, keeping doc: CGPoint, at point: CGPoint, in sv: UIScrollView) {
        let visible = CGPoint(x: point.x - sv.bounds.minX, y: point.y - sv.bounds.minY)
        pageScale = scale
        applyPageGeometry()
        if let vp = lastViewport {
            // SwiftUI catches up with the content size a layout pass later (`sizeThatFits`); the scroll view
            // needs it now so the offset below is not clamped to the old one.
            let size = scaledContentSize(viewport: vp)
            if sv.contentSize != size { sv.contentSize = size }
        }
        invalidateHostSize()
        let origin = sv.convert(CGPoint.zero, from: superview)   // the shell's origin in content coordinates
        let inset = sv.adjustedContentInset
        var offset = CGPoint(x: origin.x + doc.x * scale - visible.x, y: origin.y + doc.y * scale - visible.y)
        offset.x = min(max(-inset.left, offset.x), max(-inset.left, sv.contentSize.width - sv.bounds.width + inset.right))
        offset.y = min(max(-inset.top, offset.y), max(-inset.top, sv.contentSize.height - sv.bounds.height + inset.bottom))
        if sv.contentOffset != offset { sv.contentOffset = offset }   // KVO → handleScroll → backend
        positionBackend()
    }

    static func near(_ t: CGAffineTransform, _ scale: CGFloat) -> Bool {
        abs(t.a - scale) < 1e-6 && abs(t.d - scale) < 1e-6 && abs(t.b) < 1e-9 && abs(t.c) < 1e-9 && abs(t.tx) < 1e-6 && abs(t.ty) < 1e-6
    }

    /// Device pixels per CSS px for rasterising (tiles, the builder's image sizes).
    private var rasterScale: CGFloat { (window?.screen.scale ?? UIScreen.main.scale) * (isPageZoomed ? pageScale : 1) }

    static let tileHeight: CGFloat = 512
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_DEBUG"] == "1"
    static let dump = ProcessInfo.processInfo.environment["HYDRADOM_DUMP"] == "1"

    private(set) var documentHeight: CGFloat = 0

    // Inputs of the last build.
    @HWeakRef private var lastDocument: HNode?
    /// `lastDocument` for comparisons and hand-offs on main without its liveness check (`HWeakRef.unverifiedNode`): the
    /// getter takes Just's tree lock, and each update / apply / image stamp waited for the page thread's hold of it.
    /// `HYDRADOM_MAIN_DOC_READ_LEGACY=1`: the checked getter (old).
    private var shownDocument: HNode? { Self.mainDocReadLegacy ? lastDocument : _lastDocument.unverifiedNode }
    static let mainDocReadLegacy = ProcessInfo.processInfo.environment["HYDRADOM_MAIN_DOC_READ_LEGACY"] == "1"
    private var lastToken = -1
    private var lastRects: [UUID: CGRect]?
    private var lastStyleCount = -1
    private var lastBaseURL: URL?
    private var lastHintsFingerprint = 0
    /// `WebFontRegistry.layoutGeneration` of the last input: a web font that arrived without moving any box (every text
    /// under a fixed `line-height`: a social site's login, `body{line-height:1.34}`) publishes the same document, token
    /// and rects, and the early return below kept the fallback face painted for good. The build compares the generation
    /// itself (`HydraBuildSession.changeSet`). `HYDRADOM_FONT_GEN_LEGACY=1` = old.
    private var lastFontGeneration = -1
    /// `@font-face` rules handed to `WebFontRegistry.load` at the last update.
    private var lastFontFaceCount = -1
    static let fontLoadLegacy = ProcessInfo.processInfo.environment["HYDRADOM_FONT_LOAD_LEGACY"] == "1"
    static let fontGenerationLegacy = ProcessInfo.processInfo.environment["HYDRADOM_FONT_GEN_LEGACY"] == "1"
    private var input: HydraDisplayListBuilder.Input?

    // Current paint.
    private var list: HydraDisplayList?
    private var resources: HydraResources?
    private var nodes: [String: HNode] = [:]
    /// Hit regions in list order (topmost = last), with the inner scrollers they sit
    /// in (their live offsets apply) and the sticky layers that move them (phase 3).
    private struct HitEntry {
        var rect: CGRect
        var fixed: Bool
        var nodeID: String
        var href: String?
        var scrollers: [String]
        var sticky: [HydraSticky]
    }
    private var hitRegions: [HitEntry] = []
    /// `HYDRADOM_HIT_FIXED_FIRST=1`: regions in fixed layers win over every other region (before 2026-10-18).
    static let hitFixedFirst = ProcessInfo.processInfo.environment["HYDRADOM_HIT_FIXED_FIRST"] == "1"
    /// Inner scrollers (phase 3): one transparent `UIScrollView` per `beginScroller`
    /// (document space, not inside a fixed / transformed / sticky layer) gives the
    /// native pan, inertia and bounce; its offset goes to the backend and hit testing.
    private var scrollerViews: [String: UIScrollView] = [:]
    /// Scrollers inside `position: fixed` layers (a social site Reels pager) live here: a view kept at the viewport
    /// (moved with the page scroll) whose coordinates are the fixed layers' viewport coordinates.
    private let fixedScrollerHost: UIView = {
        let v = UIView()
        v.backgroundColor = .clear
        v.clipsToBounds = false
        return v
    }()
    /// `HYDRADOM_FIXED_SCROLLERS=0`: scrollers in fixed layers get no scroll view (before 2026-10-18).
    static let fixedScrollers = ProcessInfo.processInfo.environment["HYDRADOM_FIXED_SCROLLERS"] != "0"
    /// `HYDRADOM_TEST_FLING=<ms>`: that long after the first hosted scroller appears, a scripted downward
    /// fling through the snap logic (simulator check; `[Hydra] test fling …`).
    static let testFlingMs = ProcessInfo.processInfo.environment["HYDRADOM_TEST_FLING"].flatMap(Double.init)
    private var testFlingScheduled = false
    /// `HYDRADOM_TEST_SCROLL=<delayS>,<ptPerS>,<seconds>[,<rounds>]`: that long after the page's scroll view attaches, the
    /// hosting scroll view's offset is driven down then back up by a display link (every frame the screen gives), and
    /// each second prints `[HydraTestScroll]` with display-link interval p50/p90/max and frames over 1.5x (main-thread
    /// pacing during a page scroll; simulator / device check, no behaviour change).
    static let testScroll: [Double]? = ProcessInfo.processInfo.environment["HYDRADOM_TEST_SCROLL"].map {
        $0.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }
    private var testScrollStarted = false
    /// `HYDRADOM_SCROLL_STEPS=1`: a scroll step over 4 ms on main prints `[HydraScrollSteps]` (lazy images, image queue, far images).
    /// `HYDRADOM_SCROLL_TREE_READS_LEGACY=1`: a scroll frame reads image nodes (liveness, document membership) on main,
    /// waiting for the page tree's lock (old; drops frames while the page thread styles).
    static let scrollTreeReadsLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SCROLL_TREE_READS_LEGACY"] == "1"
        if on { print("[Hydra] scroll frames read image nodes on main (HYDRADOM_SCROLL_TREE_READS_LEGACY=1)") }
        return on
    }()
    static let scrollSteps = ProcessInfo.processInfo.environment["HYDRADOM_SCROLL_STEPS"] == "1"
    private var testScrollDriver: HydraTestScrollDriver?
    /// Scrollport per hosted scroller (list coordinates) and its snap delegate.
    private var scrollerFrames: [String: CGRect] = [:]
    private lazy var snapDelegate = HydraScrollSnapDelegate(owner: self)
    private var scrollerObservations: [String: NSKeyValueObservation] = [:]
    private var scrollerOffsets: [String: CGPoint] = [:]
    private struct PendingScrollerOffset {
        let target: CGPoint
        var retryID: UUID? = nil
    }
    /// Script scrolls waiting for a host view or for its freshly laid out extent to reach the display list.
    private var pendingScrollerOffsets: [String: PendingScrollerOffset] = [:]
    private static let scrollerOffsetRetryInterval: TimeInterval = 1.5
    /// Every scroller of the shown list (hosted or not): scrollport + content size, for script scrolls of scrollers
    /// that get no scroll view (inside a transformed / sticky layer — a social site's feed posts, whose carousels its
    /// own JS scrolls with `scrollLeft`). Their offset still goes to the backend and hit testing; before, they painted
    /// at offset 0 (a virtualized carousel showed the black slot of an unmounted image).
    private var listScrollers: [String: (frame: CGRect, content: CGSize)] = [:]
    static let unhostedScrollLegacy = ProcessInfo.processInfo.environment["HYDRADOM_UNHOSTED_SCROLL_LEGACY"] == "1"
    /// The scroll position the page last gave or heard for each scroller, kept while its scroll view is gone (a
    /// re-hosted scroller starts there; HydraScrollerRehost.swift). Cleared when the element leaves the document.
    private var scrollerKnownOffsets: [String: CGPoint] = [:]
    /// The scroller whose new scroll view is being set up: its offset changes are not the user's.
    private var seedingScrollerID: String?
    private var generation = 0
    private var tiles: [Int: HydraTileView] = [:]
    private let fixedOverlay = HydraTileView(frame: .zero)
    private var fixedGeneration = -1
    private let rasterQueue = DispatchQueue(label: "hydra.raster", qos: .userInitiated)
    private var inFlightImages: Set<String> = []
    /// Image loads in flight (a back/forward restore keeps its snapshot up until they land).
    var inFlightImageCount: Int { inFlightImages.count + imageQueue.count }
    /// Builds run off the main thread (phase 3): one worker, one session per page.
    private let worker = HydraBuildWorker()
    /// `<iframe>` documents laid out for their content boxes (HydraFrameLayouts.swift).
    private lazy var frameLayouts: HydraFrameLayouts = {
        let f = HydraFrameLayouts()
        f.onChange = { [weak self] in self?.framesChanged() }
        return f
    }()

    /// Animated GIF / APNG / WebP playback (HydraAnimatedImages.swift).
    private lazy var animatedImages: HydraAnimatedImages = {
        let a = HydraAnimatedImages()
        a.onFrames = { [weak self] frames in self?.applyAnimatedFrames(frames) }
        return a
    }()

    /// Each animated frame replaces only entries with the same fetch identity.
    private func applyAnimatedFrames(_ frames: [String: CGImage]) {
        guard var shown = list, let res = resources else { return }
        let copy = HydraResources()
        copy.images = res.images
        copy.fonts = res.fonts
        var changed = false
        for i in shown.images.indices where shown.images[i].decoded {
            guard let source = imageSources[i], let frame = frames[source.cacheID], copy.images[i] !== frame else { continue }
            copy.images[i] = frame
            changed = true
        }
        if HydraAnimatedImages.debug {
            print("[AnimImage] frame for \(frames.count) sources: changed=\(changed) urls=\(shown.images.compactMap(\.url).prefix(3))")
        }
        guard changed else { return }
        listGeneration += 1
        shown.generation = listGeneration
        list = shown
        resources = copy
        if let backend {
            backend.present(shown, resources: copy)
            return
        }
        setNeedsLayout()
        scheduleVisibleTiles()
    }

    /// An image was decoded (landed, or found decoded by a build): probe it for animation frames.
    private func noteImageDecodedForAnimation(source: RenderImagePipeline.Source, image: CGImage?) {
        guard let image else { return }
        animatedImages.noteDecoded(source: source, pixelSize: CGSize(width: image.width, height: image.height))
    }

    /// Puts the frames into `input` and the frames' tokens into their containers' render tokens.
    private func attachFrames(_ input: inout HydraDisplayListBuilder.Input) {
        let frames = frameLayouts.frames(document: input.document, styles: input.styles, rects: input.rects,
                                         viewport: input.viewport)
        input.frames = frames
        for (id, f) in frames { input.renderTokens[id] = (input.renderTokens[id] ?? 0) &+ f.token }
    }

    /// A frame's document changed: same page input, fresh frames, rebuild.
    private func framesChanged() {
        guard var input else { return }
        attachFrames(&input)
        self.input = input
        rebuild()
    }
    private var session = HydraBuildSession()
    /// Placeholder draws of images that were not decoded when the shown list was built.
    private var imagePatches: [String: [HydraImagePatch]] = [:]
    /// Images whose landing re-runs the build (`border-image` sources).
    private var rebuildImageKeys: Set<String> = []
    /// The input generation of the last build shown, and the generation stamped on each
    /// list handed to the backend (builds and in-place image patches; monotonic).
    private var lastAppliedBuild = 0
    private var listGeneration = 0
    /// Builds submitted / applied (logs), and the wall time of the last submit.
    private var buildsSubmitted = 0
    private var buildsApplied = 0
    private var submitTime: CFTimeInterval = 0
    /// Capture waits (`ImagePaintTracker`) for a build in flight.
    private var buildWaiters: [CheckedContinuation<Void, Never>] = []
    /// Decoded images of this page, kept while it is shown (the pipeline's memory
    /// cache is byte-budgeted; a rebuild must not lose a picture it once had).
    private var retainedImages: [String: RenderImagePipeline.LoadedImage] = [:]
    private var canvasColor: UIColor = .white
    private var dumpWork: DispatchWorkItem?

    /// A non-CoreGraphics backend (`HydraBackend`, e.g. Metal); nil = the CG tiles.
    private var backend: HydraBackend?

    // Scrolling.
    private weak var hostingScrollView: UIScrollView?
    private var scrollObservation: NSKeyValueObservation?
    private var lastScrollOffset = CGPoint(x: -1, y: -1)

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        backgroundColor = .white
        fixedOverlay.layer.zPosition = 1_000_000
        addSubview(fixedOverlay)
        worker.onOutput = { [weak self] in self?.applyBuildOutput() }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didReceiveMemoryWarning() }
        }
        if let b = HydraBackends.makeBackend() {
            backend = b
            b.view.layer.zPosition = 1_000_001
            addSubview(b.view)
            fixedOverlay.isHidden = true
            HydraConsole.banner(false, "[Hydra] backend \(type(of: b))")
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Update / build

    func update(document: HNode, styleMap: [UUID: ResolvedStyle], rects: [UUID: CGRect]?, hints: RendererLayoutHints,
                baseURL: URL, viewport: CSSViewport, renderToken: Int, renderTokens: [UUID: Int] = [:]) {
        HydraMainStall.main(.update) {
            updateNow(document: document, styleMap: styleMap, rects: rects, hints: hints, baseURL: baseURL,
                      viewport: viewport, renderToken: renderToken, renderTokens: renderTokens)
        }
    }

    private func updateNow(document: HNode, styleMap: [UUID: ResolvedStyle], rects: [UUID: CGRect]?, hints: RendererLayoutHints,
                           baseURL: URL, viewport: CSSViewport, renderToken: Int, renderTokens: [UUID: Int]) {
        guard let rects else { return }   // no layout yet: keep the last paint
        var hasher = Hasher()
        hasher.combine(hints.fixedNodeIDs.count)
        hasher.combine(hints.fragmentRects.count)
        hasher.combine(hints.inlinePaintBoxes.count)
        hasher.combine(hints.runFrames.count)
        let fingerprint = hasher.finalize()
        let unchanged = document == shownDocument && renderToken == lastToken && baseURL == lastBaseURL
            && styleMap.count == lastStyleCount && fingerprint == lastHintsFingerprint && rects == (lastRects ?? [:])
            && (Self.fontGenerationLegacy || WebFontRegistry.shared.layoutGeneration == lastFontGeneration)
        if unchanged, list != nil || worker.isBusy { return }
        if baseURL != lastBaseURL {
            // A new document: the registries the UIKit renderer resets at a new page.
            onNewDocument?()
            WebFontRegistry.shared.reset()
            inFlightImages.removeAll()
            ImageEarlyFetch.reset()
            imageQueue.removeAll()
            imageQueuedAt.removeAll()
            retainedImages.removeAll()
            deferredLazyImages.removeAll()
            resetFarImages()
        }
        // Every update, like the UIKit renderer: `@font-face` rules of a sheet that arrives after the first paint (a
        // social site's only sheet is a body `<link>`) were never loaded — the page kept Times. `load` starts each face
        // once. `HYDRADOM_FONT_LOAD_LEGACY=1` = only at a new document (old).
        let newDocument = document != shownDocument || baseURL != lastBaseURL
        let faces = CSSAtRuleRegistry.shared.fontFaces
        if newDocument || (!Self.fontLoadLegacy && faces.count != lastFontFaceCount) {
            lastFontFaceCount = faces.count
            WebFontRegistry.shared.load(fontFaces: faces, pageURL: baseURL,
                                        documentBaseURL: DocumentBaseURL.of(document, fallback: baseURL),
                                        allowing: allowsNetworkURL)
        }
        if newDocument {
            editorCoverage = nil
            settledImageSources.removeAll()
            resetPageScale()
            // New page: fresh tables, nothing to splice from.
            session = HydraBuildSession()
            frameLayouts.reset()
            animatedImages.reset()
            imagePatches.removeAll()
            resetFarImages()
            pendingFirstCull = Self.firstPaintCull
            videoOverlays.removeAll()
            videoDraws = []
        }
        lastDocument = document
        lastToken = renderToken
        lastRects = rects
        lastStyleCount = styleMap.count
        lastBaseURL = baseURL
        lastHintsFingerprint = fingerprint
        lastFontGeneration = WebFontRegistry.shared.layoutGeneration
        lastViewport = viewport
        ImageEarlyFetch.install(viewport: viewport)
        var next = HydraDisplayListBuilder.Input(document: document, styles: styleMap, rects: rects, hints: hints,
                                                 viewport: viewport, baseURL: baseURL, generation: generation,
                                                 renderTokens: renderTokens)
        attachFrames(&next)
        input = next
        rebuild()
    }

    private var lastBuildMs: Double = 0

    // First paint of a document (TTFB / first-paint work, 2026-10-16): the first build shapes text only around the
    // viewport (`Input.cull`, the watch's first-paint rule) — on a product site 396 of the 412 ms of the full build
    // were text — and the full build follows as soon as it is shown. A culled build is never the base of an incremental
    // one (its layers lack text): every build is a full walk until an unculled one has been applied. Never in
    // auto-compare runs. `HYDRADOM_FIRST_CULL=0` = off (A/B).
    static let firstPaintCull = ProcessInfo.processInfo.environment["HYDRADOM_FIRST_CULL"] != "0"
        && !UserDefaults.standard.bool(forKey: "hydradom.autoCompare")   // captures take the whole page
    private var pendingFirstCull = false
    private var cullDebt = false
    private var culledBuilds = Set<Int>()
    private var lastScrollTime: CFTimeInterval = 0

    /// Submits a build of the last input (off the main thread; the worker keeps only
    /// the newest queued input). Phase 1's throttle and scroll deferral are gone: the
    /// main thread only applies finished lists (`applyBuildOutput`).
    private func rebuild() {
        guard var input else { return }
        generation += 1
        input.generation = generation
        input.retainedImages = retainedImages
        input.farImageIDs = Set(farImages.keys)
        input.scale = max(1, rasterScale)
        input.session = session
        input.cull = nil
        if pendingFirstCull {
            pendingFirstCull = false
            let y = currentDocumentOffset().y, h = max(1, CGFloat(input.viewport.height))
            input.cull = CGRect(x: -1e7, y: y - h * 0.5, width: 2e7, height: h * 2.5)
            input.forceFull = true
            cullDebt = true
            culledBuilds.insert(generation)
        } else if cullDebt {
            input.forceFull = true
        }
        self.input = input
        self.input?.cull = nil          // the stored input stays a plain one (later rebuilds reuse it)
        self.input?.forceFull = false
        buildsSubmitted += 1
        submitTime = CACurrentMediaTime()
        LoadTimingLog.mark("hydra first build submitted", input.cull == nil ? "" : "culled", once: true)
        if HydraBuildWorker.synchronous {
            if let out = HydraBuildWorker.build(input, superseded: { false }) { apply(out) }
            return
        }
        worker.submit(input)
        // The capture waits for image loads (`ImagePaintTracker`); a build in flight counts.
        ImagePaintTracker.task { [weak self] in
            guard let self, self.worker.isBusy else { return }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in self.buildWaiters.append(c) }
        }
    }

    /// The worker finished a build: show it.
    private func applyBuildOutput() {
        guard let out = worker.takeOutput() else { return }
        apply(out)
    }

    private func apply(_ out0: HydraDisplayListBuilder.Output) {
        HydraMainStall.main(.apply) { applyNow(out0) }
    }

    private func applyNow(_ out0: HydraDisplayListBuilder.Output) {
        var out = out0
        // An older build finishing late (builds finish in submission order; image patches
        // bump only the list generation, never this).
        guard out.list.generation > lastAppliedBuild else { return }
        lastAppliedBuild = out.list.generation
        let wasCulled = culledBuilds.remove(out.list.generation) != nil
        if !wasCulled, cullDebt { cullDebt = false; culledBuilds.removeAll() }
        listGeneration += 1
        out.list.generation = listGeneration
        let applyStart = CACurrentMediaTime()
        // DOM writes the build owes the page (it never writes from its thread).
        if treeWriter == nil {
            for w in out.attributeWrites where w.node.attributes[w.name] != w.value {
                w.node.setAttribute(name: w.name, value: w.value)
            }
        } else {
            for w in out.attributeWrites { writeTree(w.node, [(w.name, w.value)]) }
        }
        // Canvas bitmaps (main-actor store) and images that landed meanwhile.
        fillCanvases(&out)
        imagePatches = out.imagePatches
        rebuildImageKeys.formUnion(out.rebuildImageKeys)
        for key in Array(imagePatches.keys) {
            guard let loaded = retainedImages[key], let id = out.imageIDs[key], let source = out.imageSources[id] else { continue }
            patchImage(key: key, source: source, loaded: loaded, in: &out.list, resources: out.resources,
                       sources: out.imageSources)
        }
        fillPreparedImages(&out)
        lastBuildMs = out.buildMs
        list = out.list
        resources = out.resources
        nodes = out.nodes
        canvasColor = out.canvasColor
        backgroundColor = out.canvasColor
        indexHitRegions(out.list)
        tapSnapshot = out.tap
        textNodes = out.textNodes
        textSelection.listDidChange()
        accessibility.snapshotDidArrive(out.accessibility)
        imageIDByKey = out.imageIDs
        imageSources = out.imageSources
        keyByImageID = Dictionary(out.imageIDs.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })
        indexImageExtents(out.list)
        deferredLazyImages.removeAll(keepingCapacity: true)
        syncScrollers(out.list)
        // The weak ref's key answers "nothing pending" without the tree lock (each frame used to wait 2-5 ms on the
        // page thread for it); `HYDRADOM_PENDING_FOCUS_LOCKED_LEGACY=1` = always the verified read (old).
        if Self.pendingFocusLockedLegacy || _pendingEditorFocus.unverifiedKey != nil {
            if pendingEditorSequence != KeyboardViewport.shared.scriptFocusSequence {
                pendingEditorFocus = nil
            } else if let node = pendingEditorFocus, nodes[node.id.uuidString] == node {
                pendingEditorFocus = nil
                if input?.styles[node.id]?.visibility == .visible { beginTextEditing(node, fromScript: true) }
            }
        }
        refreshTextEditor()
        refreshVideoOverlays(newList: true)
        let height = max(CGFloat(out.list.documentSize.h), CGFloat(out.list.viewport.h))
        if abs(height - documentHeight) > 0.5 {
            documentHeight = height
            invalidateHostSize()
        }
        if layoutFitScale < 0.999 { updateMinimumPageScale(); scheduleTestPinch() }
        if isPageZoomed {
            applyPageGeometry()
            invalidateHostSize()   // the document's width may have changed too
        } else {
            var f = frame
            f.size.height = height
            if f.size.width <= 0 { f.size.width = CGFloat(out.list.viewport.w) }
            frame = f
        }
        // Natural sizes for layout (what `UIKitRenderView.noteImageDecoded` stamps on a cache hit).
        for entry in out.decodedImageNodes {
            stampDecoded(entry.node, loaded: entry.loaded, density: entry.density, source: entry.source)
            noteImageDecodedForAnimation(source: entry.source, image: entry.loaded.image.cgImage)
        }
        // A new list carries first frames: playing animations keep their current frame.
        if !animatedImages.isEmpty { applyAnimatedFrames(animatedImages.currentFrames()) }
        startImageLoads(out.pendingImages)
        buildsApplied += 1
        if let doc = shownDocument {
            onPainted?(doc, lastRects, CGSize(width: CGFloat(out.list.viewport.w), height: CGFloat(out.list.viewport.h)))
        }
        let st = out.stats
        let hist = out.list.opHistogram.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        let mode = st.full ? "full" : "incremental changed=\(st.changedNodes) layers=\(st.layersBuilt)+\(st.layersReused)reused cmdsReused=\(st.commandsReused) diff=\(String(format: "%.1f", st.diffMs))ms"
        if HydraConsole.verbose || Self.debug { print("[Hydra] build gen=\(out.list.generation) \(mode) cmds=\(out.list.commands.count) fonts=\(out.list.fonts.count) images=\(out.list.images.count) pendingImages=\(out.pendingImages.count) docH=\(Int(height)) ms=\(String(format: "%.1f", out.buildMs)) text=\(String(format: "%.1f", st.textMs))ms/\(st.textRuns) latency=\(String(format: "%.0f", (applyStart - submitTime) * 1000))ms discarded=\(st.discarded) offMain=\(HydraBuildWorker.synchronous ? 0 : 1) \(hist)") }
        PerfTrace.count(st.full ? "hydra.build(full)" : "hydra.build(incremental)", ms: out.buildMs)
        if !st.profile.isEmpty {
            print("[Hydra] profile " + st.profile.sorted { $0.value > $1.value }.map { "\($0.key)=\(String(format: "%.1f", $0.value))" }.joined(separator: " "))
        }
        if Self.dump {
            // Debounced: the list as it stands 0.5 s after the last build.
            dumpWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, let list = self.list else { return }
                self.dumpList(list)
            }
            dumpWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
        if !worker.isBusy {
            let waiters = buildWaiters
            buildWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
        LoadTimingLog.mark("hydra first list presented", String(format: "build %.0fms latency %.0fms cmds=%d", out.buildMs, (applyStart - submitTime) * 1000, out.list.commands.count), once: true)
        if wasCulled {   // shown: now the whole list (text everywhere), off the main thread as usual
            DispatchQueue.main.async { [weak self] in
                guard let self, self.cullDebt, !self.worker.isBusy else { return }
                self.rebuild()
            }
        }
        if !Self.farRestoreLegacy { restoreStaleFarEntries() }
        updateFarImages(present: false)
        if let backend, let shown = list, let res = resources {
            backend.present(shown, resources: res)
            positionBackend()
            if !videoDraws.isEmpty { refreshVideoOverlays(newList: false) }
            setNeedsLayout()
            scheduleTapTest()
            PerfTrace.count("hydra.apply(main)", ms: (CACurrentMediaTime() - applyStart) * 1000)
            return
        }
        layoutTiles()
        setNeedsLayout()
        scheduleVisibleTiles()
        scheduleTapTest()
        PerfTrace.count("hydra.apply(main)", ms: (CACurrentMediaTime() - applyStart) * 1000)
    }

    /// Paints an image already prepared by decode() in its first attached list.
    /// Its usual size-specific renderer load still owns the final bitmap and metadata.
    static let preparedImageReadsLegacy = ProcessInfo.processInfo.environment["HYDRADOM_PREPARED_IMAGE_READS_LEGACY"] == "1"
    private func fillPreparedImages(_ out: inout HydraDisplayListBuilder.Output) {
        let scale = max(1, rasterScale)
        for request in out.pendingImages {
            // The canvas store's legacy prepared bitmaps have no fetch-policy identity. Most images were never drawn
            // into a canvas: ask the store by key before reading the node (each node read on main waited for the page
            // thread's hold of the tree: 74 ms in one a product site apply). `HYDRADOM_PREPARED_IMAGE_READS_LEGACY=1`:
            // read every request's node (old).
            if !Self.preparedImageReadsLegacy {
                guard let key = request.nodeKeyUnverified, CanvasBitmapStore.shared.holdsElementImage(key: key) else { continue }
            }
            guard request.source.cacheID == request.url.absoluteString,
                  let node = request.node, let target = request.targetSize,
                  let prepared = CanvasBitmapStore.shared.preparedImage(for: node, url: request.url),
                  CGFloat(prepared.image.width) <= target.width * scale,
                  CGFloat(prepared.image.height) <= target.height * scale else { continue }
            let key = HydraDisplayListBuilder.imageKey(request.source, target)
            guard let patches = imagePatches[key] else { continue }
            for patch in patches where out.list.commands.indices.contains(patch.commandIndex) {
                guard case .image(let placeholder) = out.list.commands[patch.commandIndex],
                      let draw = patch.make(prepared.size) else { continue }
                out.resources.images[placeholder.imageID] = prepared.image
                out.list.commands[patch.commandIndex] = draw
            }
        }
    }

    /// `<canvas>` draws: the bitmap the canvas store holds now (main actor).
    private func fillCanvases(_ out: inout HydraDisplayListBuilder.Output) {
        // Per-frame repaint fix: the shown list's canvas draws, so a canvas frame updates them in place
        // (`canvasBitmapsChanged`) without a build.
        shownCanvases.removeAll(keepingCapacity: true)
        if !out.canvasPatches.isEmpty, !Self.canvasPatchLegacy { CanvasBitmapStore.shared.addObserver(self) }
        for p in out.canvasPatches {
            if let node = p.node, !Self.canvasPatchLegacy { shownCanvases[node.id] = p }
            guard let node = p.node, p.commandIndex < out.list.commands.count,
                  let img = CanvasBitmapStore.shared.image(for: node) else { continue }
            let id = out.list.images.count
            out.list.images.append(HydraImageEntry(id: id, kind: .canvas, url: nil, pixelWidth: img.width, pixelHeight: img.height,
                                                   naturalSize: HydraSize(w: Float(img.width), h: Float(img.height)),
                                                   decoded: true, nodeID: node.id.uuidString))
            out.resources.images[id] = img
            let dest = HydraDisplayListBuilder.objectFit(natural: CGSize(width: img.width, height: img.height), box: p.content,
                                                         fit: p.fit, position: p.position)
            out.list.commands[p.commandIndex] = .canvas(HydraReplacedDraw(
                nodeID: node.id.uuidString, imageID: id, rect: HydraRect(dest),
                clip: HydraRoundedRect(rect: HydraRect(p.content), radii: nil)))
        }
    }

    /// Per-frame repaint fix: the `<canvas>` draws of the shown list, by element.
    private var shownCanvases: [UUID: HydraCanvasPatch] = [:]
    /// `HYDRADOM_CANVAS_PATCH_LEGACY=1`: canvases change only with a page build (A/B).
    static let canvasPatchLegacy = ProcessInfo.processInfo.environment["HYDRADOM_CANVAS_PATCH_LEGACY"] == "1"

    /// Fills the placeholders of image `key` in `list` (and its table entry) with
    /// the decoded bitmap. True when anything changed.
    @discardableResult
    private func patchImage(key: String, source: RenderImagePipeline.Source, loaded: RenderImagePipeline.LoadedImage,
                            in list: inout HydraDisplayList, resources: HydraResources,
                            sources: [Int: RenderImagePipeline.Source]) -> Bool {
        guard let cg = loaded.image.cgImage else { return false }
        var changed = false
        let natural = loaded.image.size
        for p in imagePatches[key] ?? [] where p.commandIndex < list.commands.count {
            guard case .image(let placeholder) = list.commands[p.commandIndex] else { continue }
            let id = placeholder.imageID
            guard list.images.indices.contains(id), sources[id] == source else { continue }
            if !list.images[id].decoded {
                list.images[id].pixelWidth = cg.width
                list.images[id].pixelHeight = cg.height
                list.images[id].naturalSize = HydraSize(natural)
                list.images[id].decoded = true
            }
            resources.images[id] = cg
            if let c = p.make(natural) { list.commands[p.commandIndex] = c; changed = true }
        }
        // Entries drawn without a placeholder (mask-image, `content` images) only need the bitmap.
        for i in list.images.indices where !list.images[i].decoded && sources[i] == source {
            list.images[i].pixelWidth = cg.width
            list.images[i].pixelHeight = cg.height
            list.images[i].naturalSize = HydraSize(natural)
            list.images[i].decoded = true
            resources.images[i] = cg
            changed = true
        }
        imagePatches[key] = nil
        return changed
    }

    /// An image load landed: update the shown list in place (no rebuild). The
    /// natural-size stamp may still relayout the page (a real commit).
    private func imageLanded(key: String, source: RenderImagePipeline.Source, loaded: RenderImagePipeline.LoadedImage) {
        imagesLanded([LandedImage(key: key, source: source, loaded: loaded)])
    }

    struct LandedImage {
        let key: String
        let source: RenderImagePipeline.Source
        let loaded: RenderImagePipeline.LoadedImage
    }
    /// Images that landed since the last batch (`queueLandedImage`).
    private var landedBatch: [LandedImage] = []
    private var landedBatchScheduled = false
    /// `HYDRADOM_IMAGE_LAND_BATCH_LEGACY=1`: each landed image copies the shown list and its resources, re-indexes
    /// every image extent and presents on its own (old). New: the loads that land in one main turn are patched together
    /// — one list copy, one extent walk, one present — as the UIKit renderer's image views took each bitmap without
    /// touching the rest of the page (a product site dropped 25-100 ms frames while its images arrived mid-scroll).
    static let landBatchLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_LAND_BATCH_LEGACY"] == "1"
        if on { print("[Hydra] landed images patched one by one (HYDRADOM_IMAGE_LAND_BATCH_LEGACY=1)") }
        return on
    }()
    /// `HYDRADOM_IMAGE_LAND_DEBUG=1`: one `[HydraImageLand]` line per batch (images, main ms).
    static let landDebug = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_LAND_DEBUG"] == "1"

    private func queueLandedImage(key: String, source: RenderImagePipeline.Source, loaded: RenderImagePipeline.LoadedImage) {
        if Self.landBatchLegacy {
            HydraMainStall.main(.land) { imageLanded(key: key, source: source, loaded: loaded) }
            return
        }
        landedBatch.append(LandedImage(key: key, source: source, loaded: loaded))
        guard !landedBatchScheduled else { return }
        landedBatchScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.landedBatchScheduled = false
            let batch = self.landedBatch
            self.landedBatch.removeAll(keepingCapacity: true)
            let t0 = Self.landDebug ? CACurrentMediaTime() : 0
            HydraMainStall.main(.land) { self.imagesLanded(batch) }
            if Self.landDebug {
                print(String(format: "[HydraImageLand] %d images in one patch, %.2f ms on main", batch.count, (CACurrentMediaTime() - t0) * 1000))
            }
        }
    }

    private func imagesLanded(_ batch: [LandedImage]) {
        var patchable: [LandedImage] = []
        var rebuildNeeded = false
        for item in batch {
            noteImageDecodedForAnimation(source: item.source, image: item.loaded.image.cgImage)
            if Self.debug {
                print("[Hydra] image landed \(item.key.prefix(60)) patches=\(imagePatches[item.key]?.count ?? -1) cg=\(item.loaded.image.cgImage != nil) list=\(list != nil)")
            }
            if rebuildImageKeys.remove(item.key) != nil { rebuildNeeded = true } else { patchable.append(item) }
        }
        // A layer that asked for a rebuild is walked again off main (old: at once, per image).
        defer { if rebuildNeeded { rebuild() } }
        guard !patchable.isEmpty, var shown = list, let res = resources else { return }
        // A fresh resources object: the CG tiles rasterise off main from the old one.
        let copy = HydraResources()
        copy.images = res.images
        copy.fonts = res.fonts
        var any = false
        for item in patchable {
            if patchImage(key: item.key, source: item.source, loaded: item.loaded, in: &shown, resources: copy, sources: imageSources) {
                ImageTrace.mark(item.source.url.absoluteString, "patched")
                any = true
            } else {
                ImageTrace.mark(item.source.url.absoluteString, "notPatched")
            }
        }
        guard any else { return }
        indexImageExtents(shown)   // the patched placeholders now have their destinations
        listGeneration += 1
        shown.generation = listGeneration
        list = shown
        resources = copy
        PerfTrace.count("hydra.imagePatch", ms: 0)
        if let backend {
            backend.present(shown, resources: copy)
            setNeedsLayout()
            return
        }
        setNeedsLayout()
        scheduleVisibleTiles()
    }

    /// Per-frame repaint fix: canvases presented new frames (`CanvasBitmapStore`, once per run-loop push). The shown
    /// list's canvas draws get the new bitmaps in place — no page build — like an image landing. Before, a canvas
    /// changed only when a build happened to sample it, so a page that draws without DOM mutations never animated, and
    /// one that mutates every frame showed whatever state the canvas was in at that instant (blank after a reset).
    func canvasBitmapsChanged(_ nodes: [HNode]) {
        guard !Self.canvasPatchLegacy, !shownCanvases.isEmpty, var shown = list, let res = resources else { return }
        var copy: HydraResources?
        for node in nodes {
            guard let p = shownCanvases[node.id], p.commandIndex < shown.commands.count,
                  case .canvas(let draw) = shown.commands[p.commandIndex] else { continue }
            let img = CanvasBitmapStore.shared.image(for: node)
            let current = draw.imageID.flatMap { res.images[$0] }
            if img === current { continue }
            if copy == nil {
                // A fresh resources object: the CG tiles rasterise off main from the old one.
                let c = HydraResources()
                c.images = res.images
                c.fonts = res.fonts
                copy = c
            }
            guard let copy else { continue }
            // Canvas slots belong to the displayed layout. Clearing a frame only
            // releases its bitmap. The next frame can reuse the same command.
            let slot = draw.imageID.flatMap { id in
                shown.images.indices.contains(id) && shown.images[id].kind == .canvas ? id : nil
            }
            if let id = slot {
                guard let img else {
                    copy.images[id] = nil
                    shown.images[id] = HydraImageEntry(id: id, kind: .canvas, nodeID: draw.nodeID)
                    continue
                }
                let previous = shown.images[id]
                if previous.decoded && previous.pixelWidth == img.width && previous.pixelHeight == img.height {
                    copy.images[id] = img
                    continue
                }
            }
            guard let img else { continue }
            let id = slot ?? shown.images.count
            let entry = HydraImageEntry(id: id, kind: .canvas, pixelWidth: img.width, pixelHeight: img.height,
                                        naturalSize: HydraSize(w: Float(img.width), h: Float(img.height)),
                                        decoded: true, nodeID: draw.nodeID)
            if id == shown.images.count { shown.images.append(entry) }
            else { shown.images[id] = entry }
            copy.images[id] = img
            let dest = HydraDisplayListBuilder.objectFit(natural: CGSize(width: img.width, height: img.height), box: p.content,
                                                         fit: p.fit, position: p.position)
            let updated = HydraReplacedDraw(nodeID: draw.nodeID, imageID: id, rect: HydraRect(dest),
                                            clip: HydraRoundedRect(rect: HydraRect(p.content), radii: nil))
            if updated != draw { shown.commands[p.commandIndex] = .canvas(updated) }
        }
        guard let copy else { return }
        listGeneration += 1
        shown.generation = listGeneration
        list = shown
        resources = copy
        PerfTrace.count("hydra.canvasPatch", ms: 0)
        if let backend {
            backend.present(shown, resources: copy)
            return
        }
        setNeedsLayout()
        scheduleVisibleTiles()
    }

    private func positionBackend() {
        guard let backend, let list else { return }
        let size = CGSize(width: max(bounds.width, CGFloat(list.viewport.w)), height: CGFloat(list.viewport.h))
        if backendIsStationary, window != nil,
           let sv = hostingScrollView ?? RenderScrollGeometry.hostingScrollView(of: self), let host = sv.superview {
            // Phase 3: the view stays still over the scroll view's visible area (its content
            // follows the scroll a frame later, drawn off main); the document offset of its
            // origin is not clamped (rubber-banding shows the canvas, like a scrolled page).
            let v = backend.view
            if v.superview !== host || host.subviews.firstIndex(of: v).map({ $0 < (host.subviews.firstIndex(of: sv) ?? 0) }) == true {
                v.layer.zPosition = 0
                host.insertSubview(v, aboveSubview: sv)
            }
            if isPageZoomed {
                positionZoomedStationaryView(v, in: sv, viewportHeight: size.height)
                return
            }
            let inset = sv.adjustedContentInset
            // The page runs on under the host's bottom chrome (the browser's collapsible bottom bar): the view covers that strip too, below the layout viewport.
            let under = extendsUnderBottomChrome ? max(0, min(sv.safeAreaInsets.bottom, sv.bounds.height - inset.top - size.height)) : 0
            var frame = CGRect(x: sv.frame.minX + inset.left, y: sv.frame.minY + inset.top,
                               width: min(size.width, sv.bounds.width - inset.left - inset.right), height: size.height + under)
            var origin = convert(CGPoint(x: sv.bounds.minX + inset.left, y: sv.bounds.minY + inset.top), from: sv)
            if !origin.x.isFinite { origin.x = 0 }
            if !origin.y.isFinite { origin.y = 0 }
            // Pulled past the top (elastic bounce, pull to refresh): the view moves down with the
            // content in the same Core Animation commit — like the page inside a UIScrollView — so the
            // refresh control above it shows and the bounce never lags a frame; its part below the
            // scroll view is masked off. `HYDRADOM_TOP_BOUNCE_LEGACY=1` = draw the overscroll in place.
            var over: CGFloat = 0
            if !Self.topBounceLegacy, origin.y < 0 {
                over = min(-origin.y, frame.height)
                frame.origin.y += over
                origin.y = 0
            }
            if !v.transform.isIdentity {   // back from the Desktop view mode's scale
                v.transform = .identity
                v.layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            }
            if v.frame != frame { v.frame = frame }
            updateTopBounceMask(v, visibleHeight: frame.height - over, active: over > 0)
            backend.scroll(to: origin)
            return
        }
        if backend.view.superview !== self {
            backend.view.layer.zPosition = 1_000_001
            addSubview(backend.view)
        }
        if !backend.view.transform.isIdentity {
            backend.view.transform = .identity
            backend.view.layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        }
        let offset = currentDocumentOffset()
        var frame = CGRect(origin: offset, size: size)
        // Inside someone else's scroller (a stream page in a chat): the part of the page's own box that is on screen
        // (the hosting scroll view's whole bounds, so the strip under the home indicator is covered as the CG tiles
        // cover it), never past the page.
        if !allowsStationaryBackend, backend.wantsStationaryView {
            var shown = bounds
            if let sv = hostingScrollView ?? RenderScrollGeometry.hostingScrollView(of: self) {
                shown = bounds.intersection(convert(sv.bounds, from: sv))
            }
            frame = shown.isNull || shown.isEmpty ? CGRect(origin: offset, size: CGSize(width: size.width, height: 1)) : shown
            if frame.size != backend.view.frame.size || frame.origin != backend.view.frame.origin { backend.view.frame = frame }
            backend.scroll(to: frame.origin)
            return
        }
        backend.view.frame = frame
        backend.scroll(to: offset)
    }

    /// The stationary Metal view in Desktop view mode: over the scroll view's visible area like the phone's,
    /// but in CSS px (bounds) scaled by the page scale (transform), so it draws the visible part of the
    /// document at screen resolution (`HydraMetalView.pageScale`).
    private func positionZoomedStationaryView(_ v: UIView, in sv: UIScrollView, viewportHeight: CGFloat) {
        guard let backend else { return }
        let s = max(0.01, transform.a)   // the live scale (a pinch in progress included)
        let inset = sv.adjustedContentInset
        let screenW = max(1, sv.bounds.width - inset.left - inset.right)
        // The page area's height: the layout viewport's height at the layout's fitting scale.
        var screenH = max(1, viewportHeight * layoutFitScale)
        if extendsUnderBottomChrome { screenH += max(0, min(sv.safeAreaInsets.bottom, sv.bounds.height - inset.top - screenH)) }
        var origin = convert(CGPoint(x: sv.bounds.minX + inset.left, y: sv.bounds.minY + inset.top), from: sv)
        if !origin.x.isFinite { origin.x = 0 }
        if !origin.y.isFinite { origin.y = 0 }
        var position = CGPoint(x: sv.frame.minX + inset.left, y: sv.frame.minY + inset.top)
        var over: CGFloat = 0   // screen points pulled past the top
        if !Self.topBounceLegacy, origin.y < 0 {
            over = min(-origin.y * s, screenH)
            position.y += over
            origin.y = 0
        }
        if origin.x < 0 { origin.x = 0 }
        let cssBounds = CGRect(x: 0, y: 0, width: screenW / s, height: screenH / s)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if v.layer.anchorPoint != .zero { v.layer.anchorPoint = .zero }
        if !Self.near(v.transform, s) { v.transform = CGAffineTransform(scaleX: s, y: s) }
        if abs(v.bounds.width - cssBounds.width) > 0.01 || abs(v.bounds.height - cssBounds.height) > 0.01 || v.bounds.origin != .zero {
            v.bounds = cssBounds
        }
        if abs(v.layer.position.x - position.x) > 0.001 || abs(v.layer.position.y - position.y) > 0.001 { v.layer.position = position }
        CATransaction.commit()
        updateTopBounceMask(v, visibleHeight: (screenH - over) / s, active: over > 0)
        backend.scroll(to: origin)
    }

    private static let topBounceLegacy = ProcessInfo.processInfo.environment["HYDRADOM_TOP_BOUNCE_LEGACY"] == "1"
    private var topBounceMask: CALayer?

    /// Clips the stationary view to the scroll view while it is moved down by a top overscroll.
    private func updateTopBounceMask(_ v: UIView, visibleHeight: CGFloat, active: Bool) {
        guard active else {
            if topBounceMask != nil { v.layer.mask = nil; topBounceMask = nil }
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let mask = topBounceMask ?? {
            let l = CALayer()
            l.backgroundColor = UIColor.black.cgColor
            topBounceMask = l
            return l
        }()
        if v.layer.mask !== mask { v.layer.mask = mask }
        mask.frame = CGRect(x: 0, y: 0, width: v.bounds.width, height: max(0, visibleHeight))
        CATransaction.commit()
    }

    private func invalidateHostSize() {
        // SwiftUI re-asks `sizeThatFits` on its next pass; the shell's frame is
        // what the hosting scroll view measures meanwhile.
        if let shell = superview {
            shell.invalidateIntrinsicContentSize()
            shell.setNeedsLayout()
        }
    }

    // MARK: Tiles

    private func layoutTiles() {
        let w = max(bounds.width, CGFloat(list?.viewport.w ?? 0))
        let count = max(1, Int((documentHeight / Self.tileHeight).rounded(.up)))
        for (k, t) in tiles where k >= count { t.removeFromSuperview(); tiles[k] = nil }
        for k in 0..<count {
            let rect = CGRect(x: 0, y: CGFloat(k) * Self.tileHeight, width: w,
                              height: min(Self.tileHeight, documentHeight - CGFloat(k) * Self.tileHeight))
            let tile = tiles[k] ?? {
                let t = HydraTileView(frame: rect)
                insertSubview(t, belowSubview: fixedOverlay)
                tiles[k] = t
                return t
            }()
            if tile.frame != rect { tile.frame = rect }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A capture lays the view out first: in auto-compare runs a build in flight is
        // waited for here (bounded), so the snapshot shows the committed render.
        if HydraMetalView.captureMode, worker.isBusy, worker.waitIdle(timeout: 3) { applyBuildOutput() }
        if isPageZoomed {
            applyPageGeometry()
            if backend == nil { layoutTiles() }
        } else if let w = superview?.bounds.width, w > 0, w < 50_000, abs(bounds.width - w) > 0.5 {
            frame.size.width = w
            layoutTiles()
        }
        if let backend {
            positionBackend()
            backend.flush()
            return
        }
        if !Self.syncTilesLegacy, !HydraMetalView.captureMode {
            // Tiles off main: the stale visible tiles join the raster queue's batch (they used to be painted here, on
            // main, in the same transaction as the apply that queued that batch: ~3.5 s of a reference site's main
            // thread in 14 s, every 50 ms+ frame of its load). A capture still paints here.
            scheduleVisibleTiles()
            return
        }
        HydraMainStall.main(.tiles) { paintVisibleTilesNow() }
    }

    /// `layoutSubviews`' synchronous paint (a capture, or `HYDRADOM_SYNC_TILES_LEGACY=1`).
    private func paintVisibleTilesNow() {
        // Anything visible and stale is drawn now (the capture lays out first).
        let visible = visibleDocumentRect()
        guard let list, let resources else { return }
        let scale = rasterScale
        var painter: HydraCGPainter?
        for (k, t) in tiles where t.frame.intersects(visible) && t.generation != listGeneration {
            let p = painter ?? HydraCGPainter(list: list, resources: resources)
            painter = p
            t.layer.contents = p.image(rect: t.frame, scale: scale, pass: .document, fillCanvas: true)
            t.layer.contentsScale = scale
            t.generation = listGeneration
            _ = k
        }
        updateFixedOverlay(sync: true)
    }

    /// The visible document rect (a screen when there is no window).
    private func visibleDocumentRect() -> CGRect {
        let offset = currentDocumentOffset()
        let h = (window?.bounds.height).map { $0 / (isPageZoomed ? pageScale : 1) } ?? CGFloat(list?.viewport.h ?? 800)
        return CGRect(x: 0, y: offset.y, width: max(bounds.width, 1), height: h)
    }

    /// Rasterises tiles within a screen of the visible area off the main thread;
    /// drops tiles more than three screens away.
    private func scheduleVisibleTiles() {
        guard let list, let resources else { return }
        let visible = visibleDocumentRect()
        let near = visible.insetBy(dx: 0, dy: -visible.height)
        let far = visible.insetBy(dx: 0, dy: -3 * visible.height)
        let scale = rasterScale
        let gen = listGeneration
        if Self.tileBatchLegacy {
            scheduleVisibleTilesLegacy(list: list, resources: resources, near: near, far: far, visible: visible, scale: scale, gen: gen)
            updateFixedOverlay(sync: false)
            return
        }
        // Atomic tiles (2026-12-23): the near tiles that are behind are drawn as ONE batch from one list and shown
        // together in one transaction; while a batch is in flight a newer list only asks for the next batch. Each
        // tile used to land on its own and a tile whose list moved on meanwhile was dropped (and, pending, not
        // asked again), so an animated canvas across a 512 pt tile edge showed the frames of two lists, torn at
        // the edge. `HYDRADOM_TILE_BATCH_LEGACY=1` = per-tile landing (old).
        var jobs: [(Int, CGRect)] = []
        var staleVisible = false
        for (k, t) in tiles {
            if t.frame.intersects(near) {
                if t.generation != gen {
                    jobs.append((k, t.frame))
                    if t.frame.intersects(visible) { staleVisible = true }
                }
            } else if !t.frame.intersects(far), t.layer.contents != nil {
                t.layer.contents = nil
                t.generation = -1
            }
        }
        if !jobs.isEmpty {
            if tileBatchInFlight {
                tileBatchWanted = true
            } else {
                tileBatchInFlight = true
                tileBatchWanted = false
                // Off-main tiles: the visible tiles are not kept waiting for the whole near band (main used to paint
                // them itself while this queue drew the rest): this batch is the stale visible tiles, all landing
                // together, and the next one the rest of the band. A streamed page (the stream bench: 4 tiles, all
                // near) re-rasterised all four per list and showed more 2-frame hitches than the main-thread split.
                if staleVisible, !Self.syncTilesLegacy {
                    let all = jobs.count
                    jobs.removeAll { !$0.1.intersects(visible) }
                    if jobs.count < all { tileBatchWanted = true }
                    if Self.tileBatchDebug { print("[HydraTiles] visible tiles first: \(jobs.count) of \(all)") }
                }
                jobs.sort { abs($0.1.midY - visible.midY) < abs($1.1.midY - visible.midY) }
                rasterQueue.async { [weak self] in
                    let t0 = CACurrentMediaTime()
                    let painter = HydraCGPainter(list: list, resources: resources)
                    let images = jobs.map { ($0.0, painter.image(rect: $0.1, scale: scale, pass: .document, fillCanvas: true)) }
                    if Self.tileBatchDebug {
                        print(String(format: "[HydraTiles] raster %d tiles in %.1f ms (CPU, raster queue)", images.count,
                                     (CACurrentMediaTime() - t0) * 1000))
                    }
                    DispatchQueue.main.async { HydraMainStall.main(.tiles) {
                        guard let self else { return }
                        self.tileBatchInFlight = false
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        for (k, img) in images {
                            guard let t = self.tiles[k] else { continue }
                            t.layer.contents = img
                            t.layer.contentsScale = scale
                            t.generation = gen
                        }
                        CATransaction.commit()
                        if Self.tileBatchDebug, self.listGeneration != gen {
                            print("[HydraTiles] batch of \(images.count) shown at gen \(gen), list is at \(self.listGeneration)")
                        }
                        if self.tileBatchWanted || self.listGeneration != gen { self.scheduleVisibleTiles() }
                    } }
                }
            }
        }
        updateFixedOverlay(sync: false)
    }

    /// `HYDRADOM_SYNC_TILES_LEGACY=1`: `layoutSubviews` paints the stale visible tiles and the fixed overlay on main
    /// (before 2026-12-24); otherwise only a capture (`HydraMetalView.captureMode`) does.
    static let syncTilesLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SYNC_TILES_LEGACY"] == "1"
        print(on ? "[HydraTiles] visible tiles painted on main in layoutSubviews (HYDRADOM_SYNC_TILES_LEGACY=1)"
                 : "[HydraTiles] tiles painted off main only (raster queue batches)")
        return on
    }()
    /// The fixed overlay generation being rasterised (off-main tiles: one raster per generation).
    private var fixedInFlight = -1
    /// `HYDRADOM_TILE_BATCH_LEGACY=1`: every tile lands on its own (before 2026-12-23).
    static let tileBatchLegacy = ProcessInfo.processInfo.environment["HYDRADOM_TILE_BATCH_LEGACY"] == "1"
    /// `HYDRADOM_TILE_BATCH_DEBUG=1`: `[HydraTiles]` when a batch lands behind the list.
    static let tileBatchDebug = ProcessInfo.processInfo.environment["HYDRADOM_TILE_BATCH_DEBUG"] == "1"
    /// `HYDRADOM_TILE_BATCH_DEBUG=1`: CG scroll coverage, one line a second while scrolling — scroll offsets seen and
    /// how many of them had a visible tile with no pixels yet (blank) or from an older list (stale). The Metal
    /// counterpart is `HYDRADOM_SCROLL_TRACE=1`'s `[HydraScroll]` (frames presented).
    private var coverage = (start: 0.0, offsets: 0, blank: 0, stale: 0)
    private func noteTileCoverage() {
        let visible = visibleDocumentRect()
        var blank = false, stale = false
        for t in tiles.values where t.frame.intersects(visible) {
            if t.layer.contents == nil { blank = true } else if t.generation != listGeneration { stale = true }
        }
        let now = CACurrentMediaTime()
        if coverage.start == 0 { coverage.start = now }
        coverage.offsets += 1
        if blank { coverage.blank += 1 } else if stale { coverage.stale += 1 }
        if now - coverage.start >= 1 {
            print(String(format: "[HydraTiles] coverage %.1fs offsets=%d blank=%d stale=%d", now - coverage.start,
                         coverage.offsets, coverage.blank, coverage.stale))
            coverage = (now, 0, 0, 0)
        }
    }
    private var tileBatchInFlight = false
    private var tileBatchWanted = false

    private func scheduleVisibleTilesLegacy(list: HydraDisplayList, resources: HydraResources, near: CGRect, far: CGRect,
                                            visible: CGRect, scale: CGFloat, gen: Int) {
        var jobs: [(Int, CGRect)] = []
        for (k, t) in tiles {
            if t.frame.intersects(near) {
                if t.generation != gen && !t.pending { t.pending = true; jobs.append((k, t.frame)) }
            } else if !t.frame.intersects(far), t.layer.contents != nil {
                t.layer.contents = nil
                t.generation = -1
            }
        }
        if !jobs.isEmpty {
            jobs.sort { abs($0.1.midY - visible.midY) < abs($1.1.midY - visible.midY) }
            rasterQueue.async { [weak self] in
                let painter = HydraCGPainter(list: list, resources: resources)
                for (k, rect) in jobs {
                    let img = painter.image(rect: rect, scale: scale, pass: .document, fillCanvas: true)
                    DispatchQueue.main.async {
                        guard let self, let t = self.tiles[k] else { return }
                        t.pending = false
                        guard self.listGeneration == gen else { return }
                        t.layer.contents = img
                        t.layer.contentsScale = scale
                        t.generation = gen
                    }
                }
            }
        }
    }

    private func updateFixedOverlay(sync: Bool) {
        guard let list, let resources else { return }
        let offset = currentDocumentOffset()
        let vp = CGSize(width: CGFloat(list.viewport.w), height: CGFloat(list.viewport.h))
        fixedOverlay.frame = CGRect(origin: offset, size: vp)
        guard fixedGeneration != listGeneration else { return }
        guard list.commands.contains(where: { if case .beginLayer(let l) = $0 { return l.fixed == true }; return false }) else {
            fixedOverlay.layer.contents = nil
            fixedGeneration = listGeneration
            return
        }
        let scale = rasterScale
        let gen = listGeneration
        let rect = CGRect(origin: .zero, size: vp)
        if sync {
            fixedOverlay.layer.contents = HydraCGPainter(list: list, resources: resources)
                .image(rect: rect, scale: scale, pass: .fixedOverlay, fillCanvas: false)
            fixedOverlay.layer.contentsScale = scale
            fixedGeneration = gen
            return
        }
        let offMainTiles = !Self.syncTilesLegacy
        if offMainTiles {
            // `layoutSubviews` asks too now: one raster per generation, and a newer one than shown lands even when the
            // list moved on meanwhile (a later generation follows), so a page that rebuilds often still updates it.
            guard fixedInFlight != gen else { return }
            fixedInFlight = gen
        }
        rasterQueue.async { [weak self] in
            let img = HydraCGPainter(list: list, resources: resources).image(rect: rect, scale: scale, pass: .fixedOverlay, fillCanvas: false)
            DispatchQueue.main.async { HydraMainStall.main(.tiles) {
                guard let self else { return }
                if offMainTiles {
                    if self.fixedInFlight == gen { self.fixedInFlight = -1 }
                    guard gen > self.fixedGeneration, gen <= self.listGeneration else { return }
                } else {
                    guard self.listGeneration == gen else { return }
                }
                self.fixedOverlay.layer.contents = img
                self.fixedOverlay.layer.contentsScale = scale
                self.fixedGeneration = gen
            } }
        }
    }

    // MARK: Scrolling

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil, let v = backend?.view, v.superview !== self {
            v.removeFromSuperview()   // the stationary backend view lives outside this view
        }
        if window == nil { videoOverlays.removeAll() } else if !videoDraws.isEmpty { refreshVideoOverlays(newList: false) }
        attachScrollTracking()
        positionBackend()
    }

    private func attachScrollTracking() {
        guard let scrollView = RenderScrollGeometry.hostingScrollView(of: self) else { return }
        guard scrollView !== hostingScrollView || scrollObservation == nil else { return }
        hostingScrollView = scrollView
        if let v = Self.testScroll, v.count >= 3, !testScrollStarted {
            testScrollStarted = true
            let driver = HydraTestScrollDriver(scrollView: scrollView, speed: v[1], seconds: v[2], rounds: v.count >= 4 ? Int(v[3]) : 1)
            testScrollDriver = driver
            DispatchQueue.main.asyncAfter(deadline: .now() + v[0]) { driver.start() }
        }
        scrollObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.handleScroll() }
        }
        handleScroll()
    }

    private func handleScroll() {
        let offset = currentDocumentOffset()
        guard offset != lastScrollOffset else {
            // Rubber-banding past the top keeps the (clamped) document offset at 0, but the
            // stationary Metal view still has to follow the bounce (and uncover the refresh control).
            if backendIsStationary { positionBackend() }
            return
        }
        lastScrollOffset = offset
        lastScrollTime = CACurrentMediaTime()
        let st0 = CACurrentMediaTime()
        loadDeferredLazyImages()
        let st1 = CACurrentMediaTime()
        if Self.scrollTreeReadsLegacy { pumpImageQueue() }
        let st2 = CACurrentMediaTime()
        if abs(offset.y - farCheckY) > max(200, CGFloat(list?.viewport.h ?? 800) / 2) { updateFarImages() }
        let st3 = CACurrentMediaTime()
        if textEditor.node != nil { refreshTextEditor(syncValue: false) }
        textSelection.viewDidScroll()
        if Self.scrollSteps, st3 - st0 > 0.004 {
            print(String(format: "[HydraScrollSteps] lazy=%.1f queue=%.1f(%d) far=%.1f ms", (st1 - st0) * 1000, (st2 - st1) * 1000,
                         imageQueue.count, (st3 - st2) * 1000))
        }
        if !videoDraws.isEmpty { refreshVideoOverlays(newList: false) }
        positionFixedScrollerHost()
        if backend != nil {
            positionBackend()
            if !videoDraws.isEmpty { refreshVideoOverlays(newList: false) }
            onScroll?(offset)
            return
        }
        fixedOverlay.frame.origin = offset
        scheduleVisibleTiles()
        if Self.tileBatchDebug { noteTileCoverage() }
        setNeedsLayout()
        onScroll?(offset)
    }

    private func currentDocumentOffset() -> CGPoint {
        guard let scrollView = hostingScrollView ?? RenderScrollGeometry.hostingScrollView(of: self) else { return .zero }
        let visibleOrigin = CGPoint(x: scrollView.bounds.origin.x + scrollView.adjustedContentInset.left,
                                    y: scrollView.bounds.origin.y + scrollView.adjustedContentInset.top)
        let p = convert(visibleOrigin, from: scrollView)
        guard p.x.isFinite, p.y.isFinite else { return .zero }
        return CGPoint(x: max(0, p.x), y: max(0, p.y))
    }

    // MARK: Taps (hit regions)

    private func indexHitRegions(_ list: HydraDisplayList) {
        var out: [HitEntry] = []
        var layers: [(fixed: Bool, sticky: HydraSticky?)] = []
        var scrollers: [String] = []
        var fixedDepth = 0
        var stickies: [HydraSticky] = []
        // Open layers' transform chains: a region in a transformed layer is where it is painted
        // (an off-screen `translateX(100%)` side menu kept its regions over the page).
        var transforms: [CGAffineTransform] = []
        for c in list.commands {
            switch c {
            case .beginLayer(let l):
                let f = l.fixed == true
                layers.append((f, l.sticky))
                let outer = transforms.last ?? .identity
                if let t = l.transform, !t.isIdentity, t.isAffine { transforms.append(t.affine.concatenating(outer)) }
                else { transforms.append(outer) }
                if f { fixedDepth += 1 }
                if let st = l.sticky { stickies.append(st) }
            case .endLayer:
                _ = transforms.popLast()
                if let top = layers.popLast() {
                    if top.fixed { fixedDepth -= 1 }
                    if top.sticky != nil { _ = stickies.popLast() }
                }
            case .beginScroller(let s): scrollers.append(s.nodeID)
            case .endScroller: _ = scrollers.popLast()
            case .hitRegion(let h):
                var rect = h.rect.cg
                if let t = transforms.last, !t.isIdentity { rect = rect.applying(t) }
                out.append(HitEntry(rect: rect, fixed: fixedDepth > 0, nodeID: h.nodeID, href: h.href,
                                    scrollers: scrollers, sticky: stickies))
            default: break
            }
        }
        hitRegions = out
    }

    /// A hit region's rect now: moved by its scrollers' live offsets and sticky layers.
    private func liveRect(_ r: HitEntry, documentOffset: CGPoint) -> CGRect {
        var rect = r.rect
        for id in r.scrollers {
            if let o = scrollerOffsets[id] { rect = rect.offsetBy(dx: -o.x, dy: -o.y) }
        }
        for st in r.sticky {
            let scroll = st.scrollerID.map { scrollerOffsets[$0] ?? .zero } ?? documentOffset
            let t = st.translation(scroll: scroll)
            rect = rect.offsetBy(dx: t.width, dy: t.height)
        }
        return rect
    }

    // MARK: Inner scrollers (phase 3)

    /// Creates / moves / drops the overlay scroll views for the list's scrollers.
    private func syncScrollers(_ list: HydraDisplayList) {
        guard backend != nil else { return }   // the CG tiles paint scrollers at offset 0
        var seen = Set<String>()
        var present: [String: (frame: CGRect, content: CGSize)] = [:]
        var stack: [(id: String, origin: CGPoint, hosted: Bool)] = []
        var blocked: [UInt8] = []   // per open layer: 1 fixed, 2 transformed / sticky, 0 neither
        var blockDepth = 0, fixedDepth = 0
        for c in list.commands {
            switch c {
            case .beginLayer(let l):
                let other = l.sticky != nil || (l.transform.map { !$0.isIdentity } ?? false)
                let b: UInt8 = other ? 2 : (l.fixed == true ? 1 : 0)
                blocked.append(b)
                if b == 2 { blockDepth += 1 } else if b == 1 { fixedDepth += 1 }
            case .endLayer:
                switch blocked.popLast() {
                case 2: blockDepth -= 1
                case 1: fixedDepth -= 1
                default: break
                }
            case .beginScroller(let sc):
                let frame = sc.frame.rect.cg
                present[sc.nodeID] = (frame, sc.contentSize.cg)
                let parent = stack.last
                let inFixed = fixedDepth > 0
                let hostable = blockDepth == 0 && (!inFixed || Self.fixedScrollers) && (parent?.hosted ?? true)
                    && (sc.contentSize.cg.width > frame.width + 0.5 || sc.contentSize.cg.height > frame.height + 0.5)
                stack.append((sc.nodeID, frame.origin, hostable))
                guard hostable else { continue }
                seen.insert(sc.nodeID)
                scrollerFrames[sc.nodeID] = frame
                if inFixed, parent == nil, fixedScrollerHost.superview !== self {
                    addSubview(fixedScrollerHost)
                    positionFixedScrollerHost()
                }
                let host: UIView = parent.flatMap { scrollerViews[$0.id] } ?? (inFixed ? fixedScrollerHost : self)
                let origin = parent?.origin ?? .zero
                let rect = CGRect(x: frame.minX - origin.x, y: frame.minY - origin.y, width: frame.width, height: frame.height)
                let isNew = scrollerViews[sc.nodeID] == nil
                let view = scrollerViews[sc.nodeID] ?? makeScrollerView(sc.nodeID)
                if isNew && !HydraScrollerRehost.legacy { seedingScrollerID = sc.nodeID }
                if view.superview !== host { host.addSubview(view) }
                if view.frame != rect { view.frame = rect }
                if view.contentSize != sc.contentSize.cg { view.contentSize = sc.contentSize.cg }
                if isNew && !HydraScrollerRehost.legacy { seedNewScrollerView(sc.nodeID, view) }
                applyPendingScrollerOffset(sc.nodeID, to: view)
                if Self.debug { print("[Hydra] scroller \(sc.nodeID.prefix(8)) hosted inFixed=\(inFixed) frame=\(rect) content=\(sc.contentSize.cg)") }
                if let ms = Self.testFlingMs, !testFlingScheduled {
                    testFlingScheduled = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + ms / 1000) { [weak self, weak view] in
                        guard let self, let view else { return }
                        let target = CGPoint(x: view.contentOffset.x, y: view.contentOffset.y + 120)
                        let t = self.snapTarget(scrollerID: sc.nodeID, scrollView: view, velocity: CGPoint(x: 0, y: 1.5), target: target)
                        print("[Hydra] test fling \(sc.nodeID.prefix(8)) from \(view.contentOffset.y) target \(target.y) snapped \(t.map { "\($0.y)" } ?? "nil")")
                        view.setContentOffset(t ?? target, animated: true)
                    }
                }
            case .endScroller:
                _ = stack.popLast()
            default: break
            }
        }
        for (id, v) in scrollerViews where !seen.contains(id) {
            v.removeFromSuperview()
            scrollerViews[id] = nil
            scrollerObservations[id] = nil
            if Self.unhostedScrollLegacy || present[id] == nil { scrollerOffsets[id] = nil }
            scrollerFrames[id] = nil
        }
        listScrollers = present
        for id in Array(pendingScrollerOffsets.keys) where present[id] == nil {
            if !Self.unhostedScrollLegacy || pendingScrollerOffsets[id]?.retryID != nil {
                pendingScrollerOffsets[id] = nil
            }
        }
        if !HydraScrollerRehost.legacy {
            for id in Array(scrollerKnownOffsets.keys) where present[id] == nil {
                if let node = nodes[id], isScrollerAttached(node) { continue }
                scrollerKnownOffsets[id] = nil
            }
        }
        if !Self.unhostedScrollLegacy {
            for id in Array(scrollerOffsets.keys) where present[id] == nil { scrollerOffsets[id] = nil }
            // Unhosted scrollers keep the position the page gave them.
            for (id, p) in pendingScrollerOffsets where scrollerViews[id] == nil { applyUnhostedOffset(id, p.target) }
        }
    }

    /// A scroller without a scroll view: clamp, keep for hit testing, tell the backend.
    private func applyUnhostedOffset(_ id: String, _ offset: CGPoint) {
        guard let e = listScrollers[id] else { return }
        let o = CGPoint(x: min(max(0, offset.x), max(0, e.content.width - e.frame.width)),
                        y: min(max(0, offset.y), max(0, e.content.height - e.frame.height)))
        guard scrollerOffsets[id] != o else { return }
        scrollerOffsets[id] = o
        backend?.scroll(scroller: id, to: o)
        loadDeferredLazyImages()
    }

    /// The fixed layers' scrollers' host follows the viewport (their frames are viewport coordinates).
    private func positionFixedScrollerHost() {
        guard fixedScrollerHost.superview === self else { return }
        let offset = currentDocumentOffset()
        let f = CGRect(origin: offset, size: CGSize(width: bounds.width, height: max(1, hostingScrollView?.bounds.height ?? bounds.height)))
        if fixedScrollerHost.frame != f { fixedScrollerHost.frame = f }
    }

    /// CSS Scroll Snap 1 on a hosted scroller's fling: where its scroll should come to rest, or nil
    /// (no `scroll-snap-type`). Snap positions = the scroller's descendants with `scroll-snap-align`
    /// (layout rects, unscrolled), `mandatory` always snaps, `proximity` within a third of the scrollport;
    /// a fling moves to the next position in its direction (Safari's paging feel on Reels-like pagers).
    fileprivate func snapTarget(scrollerID: String, scrollView: UIScrollView, velocity: CGPoint, target: CGPoint) -> CGPoint? {
        guard let node = nodes[scrollerID], let style = input?.styles[node.id], let port = scrollerFrames[scrollerID],
              let rects = lastRects, let base = rects[node.id] else { return nil }
        let vertical: Bool, horizontal: Bool, strictness: CSSScrollSnapStrictness
        switch style.scrollSnapType {
        case .none: return nil
        case .y(let s), .block(let s): (vertical, horizontal, strictness) = (true, false, s)
        case .x(let s), .inline(let s): (vertical, horizontal, strictness) = (false, true, s)
        case .both(let s): (vertical, horizontal, strictness) = (true, true, s)
        }
        let mandatory = strictness == .mandatory
        _ = port
        // The scrollport's top-left in layout coordinates: the border box inside the border.
        let bw = style.border
        let portOrigin = CGPoint(x: base.minX + (bw.leftWidth ?? bw.width), y: base.minY + (bw.topWidth ?? bw.width))
        var xs: [CGFloat] = [], ys: [CGFloat] = []
        var stack: [(HNode, Int)] = node.flatTreeChildren.map { ($0, 1) }
        var visited = 0
        while let (n, depth) = stack.popLast(), visited < 4000 {
            visited += 1
            guard n.nodeType == .element, let st = input?.styles[n.id] else { continue }
            if st.scrollSnapAlign != .none, let r = rects[n.id] {
                let a = st.scrollSnapAlign
                func pos(_ lo: CGFloat, _ hi: CGFloat, _ portLo: CGFloat, _ portLen: CGFloat) -> CGFloat {
                    switch a {
                    case .center: return (lo + hi) / 2 - portLo - portLen / 2
                    case .end: return hi - portLo - portLen
                    default: return lo - portLo
                    }
                }
                ys.append(pos(r.minY, r.maxY, portOrigin.y, scrollView.bounds.height))
                xs.append(pos(r.minX, r.maxX, portOrigin.x, scrollView.bounds.width))
            }
            if depth < 6, st.scrollSnapType == .none { stack.append(contentsOf: n.flatTreeChildren.map { ($0, depth + 1) }) }
        }
        func pick(_ list: [CGFloat], current: CGFloat, target: CGFloat, v: CGFloat, len: CGFloat, maxOff: CGFloat) -> CGFloat {
            let cands = list.map { min(max(0, $0), maxOff) }
            guard !cands.isEmpty else { return target }
            var best: CGFloat
            if abs(v) > 0.2 {
                let ahead = v > 0 ? cands.filter { $0 > current + 1 } : cands.filter { $0 < current - 1 }
                best = (v > 0 ? ahead.min() : ahead.max()) ?? cands.min { abs($0 - target) < abs($1 - target) }!
            } else {
                best = cands.min { abs($0 - target) < abs($1 - target) }!
            }
            if !mandatory && abs(best - target) > len / 3 { return target }
            return best
        }
        var out = target
        let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        let maxX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
        if vertical { out.y = pick(ys, current: scrollView.contentOffset.y, target: target.y, v: velocity.y, len: scrollView.bounds.height, maxOff: maxY) }
        if horizontal { out.x = pick(xs, current: scrollView.contentOffset.x, target: target.x, v: velocity.x, len: scrollView.bounds.width, maxOff: maxX) }
        return out
    }

    fileprivate func scrollerID(of view: UIScrollView) -> String? {
        scrollerViews.first { $0.value === view }?.key
    }

    private func makeScrollerView(_ id: String) -> UIScrollView {
        let v = UIScrollView()
        v.backgroundColor = .clear
        v.isOpaque = false
        v.showsVerticalScrollIndicator = false     // drawn under the backend's view anyway
        v.showsHorizontalScrollIndicator = false
        v.contentInsetAdjustmentBehavior = .never
        v.scrollsToTop = false
        v.delegate = snapDelegate
        scrollerViews[id] = v
        scrollerObservations[id] = v.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
            MainActor.assumeIsolated { self?.scrollerScrolled(id, sv.contentOffset) }
        }
        return v
    }

    private func scrollerScrolled(_ id: String, _ offset: CGPoint) {
        let o = CGPoint(x: max(0, offset.x), y: max(0, offset.y))
        guard scrollerOffsets[id] != o else { return }
        scrollerOffsets[id] = o
        backend?.scroll(scroller: id, to: o)
        loadDeferredLazyImages()
        // A scroll view being made for the scroller (its frame / size / seeded offset) moved, not the user.
        if seedingScrollerID == id {
            if HydraScrollerRehost.debug { print("[HydraScrollerRehost] \(id.prefix(8)) new view at \(o): not reported") }
            return
        }
        if !HydraScrollerRehost.legacy, pendingScrollerOffsets[id]?.retryID == nil { scrollerKnownOffsets[id] = o }
        // A size change on the existing native view can move its offset while the requested
        // CSSOM position is waiting for the new list. Do not feed that stale clamp back into JS.
        if pendingScrollerOffsets[id]?.retryID == nil, let node = nodes[id] {
            onScrollerScroll?(node, o)
        }
        if Self.debug { print("[Hydra] scroller \(id.prefix(8)) scrolled \(o) node=\(nodes[id] != nil) hook=\(onScrollerScroll != nil)") }
    }

    /// A script scroll of an `overflow` scroller (`el.scrollTop = …`, `scrollTo`, `scrollIntoView`) —
    /// `PageEngine.scheduleScriptScroll`'s Hydra hook.
    func scrollElement(nodeID: UUID, to offset: CGPoint) {
        if Self.debug { print("[Hydra] scrollElement \(nodeID.uuidString.prefix(8)) to \(offset) hosted=\(scrollerViews[nodeID.uuidString] != nil)") }
        TouchScrollLog.note("hydra scrollElement \(nodeID.uuidString.prefix(8)) → \(Int(offset.x)),\(Int(offset.y)) hosted=\(scrollerViews[nodeID.uuidString] != nil)")
        let id = nodeID.uuidString
        pendingScrollerOffsets[id] = PendingScrollerOffset(target: offset)
        if !HydraScrollerRehost.legacy { scrollerKnownOffsets[id] = offset }
        guard let view = scrollerViews[id] else {
            if !Self.unhostedScrollLegacy { applyUnhostedOffset(id, offset) }
            return
        }
        applyPendingScrollerOffset(id, to: view)
    }

    /// A scroller got a new scroll view (first paint, or back after a list without one: a social site sets `overflow-x:
    /// hidden` while its carousel animates): it starts at the position the page knows, and the view's set-up is not
    /// reported to the page as a user scroll. Before, the new view sat at 0 and reported 0, a `scroll` event read
    /// `scrollLeft` 0 and a social site snapped its carousel back to the first image.
    /// `HYDRADOM_SCROLLER_REHOST_LEGACY=1` = old.
    private func seedNewScrollerView(_ id: String, _ view: UIScrollView) {
        defer { seedingScrollerID = nil }
        guard pendingScrollerOffsets[id] == nil, let known = scrollerKnownOffsets[id] else { return }
        let target = clampedScrollerOffset(in: view, target: known)
        if view.contentOffset != target { view.setContentOffset(target, animated: false) }
        scrollerScrolled(id, view.contentOffset)
        if HydraScrollerRehost.debug { print("[HydraScrollerRehost] \(id.prefix(8)) new view starts at \(view.contentOffset) (known \(known))") }
    }

    private func applyPendingScrollerOffset(_ id: String, to view: UIScrollView) {
        guard var pending = pendingScrollerOffsets[id] else { return }
        if let node = nodes[id], !isScrollerAttached(node) {
            pendingScrollerOffsets[id] = nil
            return
        }
        let clamped = clampedScrollerOffset(in: view, target: pending.target)
        let fits = abs(clamped.x - pending.target.x) < 0.5 && abs(clamped.y - pending.target.y) < 0.5
        if fits || view.isDragging || view.isDecelerating {
            finishScrollerOffset(id, view: view, offset: clamped, reconcile: !fits)
            return
        }
        guard pending.retryID == nil else { return }
        let retryID = UUID()
        pending.retryID = retryID
        pendingScrollerOffsets[id] = pending
        // Layout is current on the page thread, but a hosted scroller can still have its previous paint's extent.
        // Let syncScrollers try the target after each new list. Bound the wait if the native extent cannot reach it.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scrollerOffsetRetryInterval) { [weak self] in
            self?.expireScrollerOffset(id, retryID: retryID)
        }
    }

    private func expireScrollerOffset(_ id: String, retryID: UUID) {
        guard let pending = pendingScrollerOffsets[id], pending.retryID == retryID else { return }
        pendingScrollerOffsets[id] = nil
        guard let view = scrollerViews[id], let node = nodes[id], isScrollerAttached(node) else { return }
        finishScrollerOffset(id, view: view, offset: clampedScrollerOffset(in: view, target: pending.target),
                             reconcile: true)
    }

    private func isScrollerAttached(_ node: HNode) -> Bool {
        var root = node
        while let parent = root.parent ?? root.shadowHost { root = parent }
        return root.nodeType == .document
    }

    private func finishScrollerOffset(_ id: String, view: UIScrollView, offset: CGPoint, reconcile: Bool) {
        pendingScrollerOffsets[id] = nil
        let previous = view.contentOffset
        view.setContentOffset(offset, animated: false)
        // UIKit may already be at the final clamped offset, so KVO alone cannot reconcile the logical position.
        if reconcile, view.contentOffset == previous, let node = nodes[id] {
            onScrollerScroll?(node, view.contentOffset)
        }
    }

    private func clampedScrollerOffset(in view: UIScrollView, target: CGPoint) -> CGPoint {
        let maxX = max(0, view.contentSize.width - view.bounds.width)
        let maxY = max(0, view.contentSize.height - view.bounds.height)
        return CGPoint(x: min(max(0, target.x), maxX), y: min(max(0, target.y), maxY))
    }

    fileprivate func cancelPendingScrollerOffset(for view: UIScrollView) {
        guard let id = scrollerID(of: view), pendingScrollerOffsets.removeValue(forKey: id) != nil,
              let node = nodes[id] else { return }
        onScrollerScroll?(node, view.contentOffset)
    }

    @objc func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, !textSelection.swallowsTap else { return }
        performTap(at: gesture.location(in: self))
    }

    /// `HYDRADOM_TAP_AT=x,y` (viewport points): one scripted tap through the same
    /// path as a finger's, 3 s after the first paint — a check of the hit regions
    /// and the link default action (`[Hydra] tap …` in the log).
    private static let tapTest: CGPoint? = {
        guard let raw = ProcessInfo.processInfo.environment["HYDRADOM_TAP_AT"] else { return nil }
        let parts = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return parts.count == 2 ? CGPoint(x: parts[0], y: parts[1]) : nil
    }()
    private var tapTestDone = false

    private func scheduleTapTest() {
        guard let p = Self.tapTest, !tapTestDone else { return }
        tapTestDone = true
        // `HYDRADOM_TAP_DELAY=<s>`: when the tap runs (default 3 s after the first paint).
        let delay = ProcessInfo.processInfo.environment["HYDRADOM_TAP_DELAY"].flatMap(Double.init) ?? 3
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let o = self.currentDocumentOffset()
            print("[Hydra] tap-test at viewport (\(Int(p.x)),\(Int(p.y)))")
            self.performTap(at: CGPoint(x: p.x + o.x, y: p.y + o.y), forceLog: true)
        }
    }

    /// A scripted finger tap at a viewport point (`DeviceScript`): the same path as `handleTap`.
    func scriptedTap(viewportPoint vp: CGPoint) {
        let o = currentDocumentOffset()
        performTap(at: CGPoint(x: vp.x + o.x, y: vp.y + o.y), forceLog: true)
    }

    /// A scripted touch drag (`DeviceScript`): pointer/touch phases through `onTouchPhase`, 10 moves over 160 ms.
    func scriptedDrag(from p: CGPoint, by d: CGSize) {
        guard let node = elementsFromPoint(viewportPoint: p).first else { return }
        onTouchPhase?(node, 0, p)
        for i in 1...10 {
            let f = CGFloat(i) / 10
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016 * Double(i)) { [weak self] in
                self?.onTouchPhase?(node, 1, CGPoint(x: p.x + d.width * f, y: p.y + d.height * f))
                if i == 10 { self?.onTouchPhase?(node, 2, CGPoint(x: p.x + d.width, y: p.y + d.height)) }
            }
        }
    }

    /// A scripted finger fling over a hosted inner scroller (`DeviceScript` `swipe`): the scroller under the
    /// point moves by the drag, snapping like a finger's release (`snapTarget`). False when none is there.
    @discardableResult
    func scriptedFling(at vp: CGPoint, by d: CGSize) -> Bool {
        // The innermost hosted scroller among the elements under the point (and their ancestors).
        var best: UIScrollView?
        for n in elementsFromPoint(viewportPoint: vp) {
            if let v = scrollerViews[n.id.uuidString] { best = v; break }
        }
        guard let sv = best else { return false }
        var target = CGPoint(x: sv.contentOffset.x - d.width, y: sv.contentOffset.y - d.height)
        let velocity = CGPoint(x: d.width < 0 ? 1 : d.width > 0 ? -1 : 0, y: d.height < 0 ? 1 : d.height > 0 ? -1 : 0)
        snapDelegate.scrollViewWillEndDragging(sv, withVelocity: velocity, targetContentOffset: &target)
        let maxX = max(0, sv.contentSize.width - sv.bounds.width), maxY = max(0, sv.contentSize.height - sv.bounds.height)
        target = CGPoint(x: min(max(0, target.x), maxX), y: min(max(0, target.y), maxY))
        print("[Hydra] scripted fling \(sv.contentOffset) → \(target)")
        sv.setContentOffset(target, animated: true)
        return true
    }

    /// `document.elementsFromPoint` at a viewport point: every element whose hit region holds it, topmost first (the
    /// order `performTap` picks), then their ancestors. HydraDOM taps fix: the inert UIKit shell has no node views, so
    /// `elementFromPoint` was always null with HydraDOM on, and a social site's pressables (a social site Log in, like,
    /// save), which check the release point is still on the button, ignored every tap. Same gap and fix as the watch
    /// (`WatchRenderEngineModel.elementsFromPoint`).
    func elementsFromPoint(viewportPoint vp: CGPoint) -> [HNode] {
        let offset = currentDocumentOffset()
        let p = CGPoint(x: vp.x + offset.x, y: vp.y + offset.y)
        var out: [HNode] = []
        var seen = Set<UUID>()
        func element(_ n: HNode) -> HNode? {
            var cur: HNode? = n
            while let c = cur {
                if let e = tapEntry(c) {
                    if e.isPseudo { cur = e.parent; continue }
                    if e.isElement { return c }
                    if e.isDocument { return tapSnapshot?.firstElement[c.id] }
                    cur = e.parent
                    continue
                }
                if c.tagName == PseudoElementStore.tagName { cur = c.parent; continue }
                if c.nodeType == .element { return c }
                if c.nodeType == .document { return c.flatTreeChildren.first(where: { $0.nodeType == .element }) }
                cur = c.parent
            }
            return nil
        }
        for r in hitRegions.reversed() where liveRect(r, documentOffset: offset).contains(r.fixed ? vp : p) {
            guard let n = nodes[r.nodeID], let e = element(n), seen.insert(e.id).inserted else { continue }
            out.append(e)
        }
        if out.isEmpty, let doc = input?.document, let root = element(doc) { out.append(root) }
        if let first = out.first {
            var cur = tapParent(first)
            while let c = cur {
                let isElement = tapEntry(c)?.isElement ?? (c.nodeType == .element)
                if isElement, seen.insert(c.id).inserted { out.append(c) }
                cur = tapParent(c)
            }
        }
        return out
    }

    private func performTap(at p: CGPoint, forceLog: Bool = false) {
        textSelection.viewWasTapped()   // a tap ends a page-text selection (HydraTextSelection.swift)
        if videoOverlays.controlsTap(at: p, from: self) { return }   // `<video controls>` bar (HydraVideoOverlay.swift)
        let offset = currentDocumentOffset()
        let viewportPoint = CGPoint(x: p.x - offset.x, y: p.y - offset.y)
        var hit: (nodeID: String, href: String?)?
        if Self.hitFixedFirst {
            for r in hitRegions.reversed() where r.fixed && liveRect(r, documentOffset: offset).contains(viewportPoint) {
                hit = (r.nodeID, r.href); break
            }
        }
        if hit == nil {
            // Regions are in paint order: the topmost painted one under the finger wins, each tested in its own space
            // (fixed = viewport, else document). Fixed regions used to win outright, so a social site's fixed dialog
            // backdrop took the taps meant for the dialog painted above it ("Save your login info?" never closed).
            for r in hitRegions.reversed() where liveRect(r, documentOffset: offset).contains(r.fixed ? viewportPoint : p) {
                if Self.hitFixedFirst && r.fixed { continue }
                hit = (r.nodeID, r.href); break
            }
        }
        guard let hit, var node = nodes[hit.nodeID] else {
            if forceLog { print("[Hydra] tap (\(Int(viewportPoint.x)),\(Int(viewportPoint.y))): no hit region") }
            return
        }
        // A generated box resolves to its originating element.
        while tapIsPseudo(node), let parent = tapParent(node) { node = parent }
        pendingEditorFocus = nil
        let href = hit.href
        if Self.debug || forceLog {
            print("[Hydra] tap (\(Int(viewportPoint.x)),\(Int(viewportPoint.y))) <\(node.tagName ?? "?")#\(node.attributes["id"] ?? "")> href=\(href ?? "-")")
        }
        #if !os(watchOS)
        if tapHaptics { HydraTapHaptics.tapped(node, href: href, snapshot: tapSnapshot, styles: input?.styles) }
        #endif
        if HydraTextEditor.enabled, tapCanEdit(node) {
            // A finger on a text control gives it the keyboard at touch-up (UIKit's fields do it
            // themselves); the page's click / focus follow through `onTap` and the editor's focus.
            beginTextEditing(node)
        }
        if let onTap {
            onTap(node, viewportPoint) { [weak self] allowed in
                guard allowed, let href, !href.isEmpty else { return }
                DispatchQueue.main.async { self?.followLink(href) }
            }
        } else if let href {
            followLink(href)
        }
    }

    /// `UIKitRenderView.followLink`: the default action of `<a href>`.
    private func followLink(_ href: String) {
        let lower = href.lowercased()
        if lower.hasPrefix("javascript:") || href == "#" { return }
        let base = tapSnapshot?.documentBaseURL
            ?? input.map { DocumentBaseURL.of($0.document, fallback: $0.baseURL ?? URL(string: "about:blank")!) }
        var resolved: URL?
        if let url = URL(string: href), url.scheme != nil { resolved = url }
        else if let base { resolved = URL(string: href, relativeTo: base)?.absoluteURL }
        guard let url = resolved else { return }
        switch (url.scheme ?? "").lowercased() {
        case "http", "https", "file", "about":
            print("[Hydra] follow link \(url.absoluteString)")
            onNavigate?(url)
        case "mailto", "tel", "sms", "facetime", "maps", "itms-apps": UIApplication.shared.open(url)
        default: break
        }
    }

    // MARK: Text editing (HydraTextEditing.swift)

    /// Script focus / blur of a text control (`UIKitRenderView.setNativeFocus` forwards here: with
    /// HydraDOM on the shell has no field of its own).
    func setNativeFocus(_ node: HNode, focused: Bool) {
        if KeyboardViewport.debug { print("[Keyboard] hydra setNativeFocus <\(node.tagName ?? "?")> \(focused) canEdit=\(HydraTextEditor.canEdit(node))") }
        guard HydraTextEditor.enabled else { return }
        if focused {
            pendingEditorFocus = nil
            guard HydraTextEditor.canEdit(node), node.attributes["disabled"] == nil,
                  node.attributes["readonly"] == nil else { return }
            if nodes[node.id.uuidString] == node, editingBox(for: node) != nil {
                beginTextEditing(node, fromScript: true)
            } else {
                pendingEditorSequence = KeyboardViewport.shared.scriptFocusSequence
                pendingEditorFocus = node
            }
        } else {
            if pendingEditorFocus == node { pendingEditorFocus = nil }
            if textEditor.node == node {
                textEditor.end(notify: false)
                editorCoverage = nil
            }
        }
    }

    /// The control's border box in this view's coordinates (the anchor of a native picker, HydraFormControlPickers).
    func controlBox(for node: HNode) -> CGRect? { editingBox(for: node)?.rect }

    /// The control's border box in this view's coordinates now: its topmost hit region (inner
    /// scrollers, sticky and fixed layers applied), else its layout rect.
    private func editingBox(for node: HNode) -> (rect: CGRect, fixed: Bool)? {
        let id = node.id.uuidString
        let offset = currentDocumentOffset()
        if let r = hitRegions.last(where: { $0.nodeID == id }) {
            var rect = liveRect(r, documentOffset: offset)
            if r.fixed { rect = rect.offsetBy(dx: offset.x, dy: offset.y) }
            return (rect, r.fixed)
        }
        if let rect = lastRects?[node.id] { return (rect, false) }
        return nil
    }

    /// The colour the field sits on: the control's own opaque background, else the nearest opaque
    /// ancestor's, else the canvas.
    private func editingBackground(for node: HNode) -> UIColor {
        var n: HNode? = node
        var hops = 0
        while let cur = n, hops < 64 {
            if let c = input?.styles[cur.id]?.backgroundColor {
                let ui = UIColor(c)
                var a: CGFloat = 0
                ui.getRed(nil, green: nil, blue: nil, alpha: &a)
                if a > 0.98 { return ui }
            }
            n = cur.parent
            hops += 1
        }
        return canvasColor
    }

    /// Where the field lives: over the Metal view when it is stationary above the page scroll view
    /// (it covers this view), else in this view. Returns the container, the sibling to sit above,
    /// the rect converted into the container, and whether it is inside the page's visible area.
    private func editorPlacement(_ rect: CGRect) -> (container: UIView, above: UIView?, rect: CGRect, visible: Bool) {
        if let backend, backendIsStationary, let host = backend.view.superview, backend.view.window != nil {
            textEditor.zoom = isPageZoomed ? transform.a : 1
            let r = convert(rect, to: host)
            return (host, backend.view, r, backend.view.frame.intersects(r))
        }
        textEditor.zoom = 1
        return (self, nil, rect, true)
    }

    /// Lays the `<video>` players over their content boxes (`newList`: the list changed, re-read its
    /// draws and rebind; else a scroll moved them). Same placement as the text editor; the parts under
    /// fixed boxes are masked out.
    private func refreshVideoOverlays(newList: Bool) {
        guard HydraVideoOverlays.enabled, let list else {
            if !videoOverlays.isEmpty { videoOverlays.removeAll() }
            videoDraws = []
            return
        }
        if newList {
            // Each draw's box through the CSS transforms of the layers around it (a social site moves reels with
            // `translate3d` on their wrappers: the player stayed at the untransformed box, off screen, while the hole
            // was cut where the reel really is). 2D part of each layer's document matrix.
            var draws: [(id: String, content: CGRect)] = []
            var stack: [CGAffineTransform] = [.identity]
            for c in list.commands {
                switch c {
                case .beginLayer(let l):
                    var t = stack.last ?? .identity
                    if let m = l.transform?.m, m.count == 16, !(l.transform?.isIdentity ?? true) {
                        let a = CGAffineTransform(a: CGFloat(m[0]), b: CGFloat(m[1]), c: CGFloat(m[4]), d: CGFloat(m[5]),
                                                  tx: CGFloat(m[12]), ty: CGFloat(m[13]))
                        t = a.concatenating(t)
                    }
                    stack.append(t)
                case .endLayer:
                    if stack.count > 1 { stack.removeLast() }
                case .video(let r):
                    let t = stack.last ?? .identity
                    draws.append((r.nodeID, t.isIdentity ? r.rect.cg : r.rect.cg.applying(t)))
                default: break
                }
            }
            videoDraws = draws
        }
        guard !videoDraws.isEmpty else {
            if !videoOverlays.isEmpty { videoOverlays.removeAll() }
            (backend?.view as? HydraMetalView)?.showsVideoHoles = false
            return
        }
        let offset = currentDocumentOffset()
        // Metal: under its view (it cuts the holes); else over the page as the text editor is.
        let holes = HydraGPUScene.videoHoles && backend is HydraMetalBackend && !HydraMetalView.captureMode
        var container: UIView = self, sibling: UIView? = nil, clip = bounds
        if holes, let backend, let host = backend.view.superview {
            container = host; sibling = backend.view; clip = backend.view.frame
            (backend.view as? HydraMetalView)?.showsVideoHoles = true
        } else {
            let probe = editorPlacement(.zero)
            container = probe.container; sibling = probe.above; clip = probe.above.map { $0.frame } ?? bounds
        }
        let fixedCovers: [CGRect] = holes ? [] : hitRegions.compactMap { r in
            r.fixed ? convert(liveRect(r, documentOffset: offset).offsetBy(dx: offset.x, dy: offset.y), to: container) : nil
        }
        var items: [HydraVideoOverlays.Item] = []
        for d in videoDraws {
            guard let node = nodes[d.id] else { continue }
            var content = d.content
            var fixed = false
            if let r = hitRegions.last(where: { $0.nodeID == d.id }) {
                let live = liveRect(r, documentOffset: offset)
                content = content.offsetBy(dx: live.minX - r.rect.minX, dy: live.minY - r.rect.minY)
                if r.fixed { content = content.offsetBy(dx: offset.x, dy: offset.y); fixed = true }
            }
            items.append(HydraVideoOverlays.Item(node: node, rect: convert(content, to: container),
                                                 style: input?.styles[node.id], covers: fixed ? [] : fixedCovers))
        }
        // The Metal view moves into the scroll view's host once the page is in a window
        // (`positionBackend`): follow it.
        if newList || videoOverlays.container !== container {
            videoOverlays.update(items, in: container, sibling: sibling, below: holes, clip: clip, baseURL: lastBaseURL,
                                 document: _lastDocument.unverifiedNode)
        } else {
            videoOverlays.move(items, clip: clip)
        }
    }

    private func beginTextEditing(_ node: HNode, fromScript: Bool = false) {
        guard node.attributes["disabled"] == nil, node.attributes["readonly"] == nil,
              var box = editingBox(for: node) else {
            if KeyboardViewport.debug {
                print("[Keyboard] hydra: no editor for <\(node.tagName ?? "?")> disabled=\(node.attributes["disabled"] != nil) readonly=\(node.attributes["readonly"] != nil) box=\(editingBox(for: node).map { "\($0.rect)" } ?? "nil")")
            }
            return
        }
        if textEditor.node != node, zoomToFocusedControl(node, rect: box.rect, fixed: box.fixed),
           let zoomed = editingBox(for: node) {
            box = zoomed
        }
        let place = editorPlacement(box.rect)
        if fromScript, textEditor.node != node {
            // The DOM already moved focus. Resigning the old native view must not send
            // another blur after the replacement field's focus event.
            textEditor.end(notify: false)
        }
        textEditor.begin(node, style: input?.styles[node.id], borderBox: place.rect, fixed: box.fixed,
                         background: editingBackground(for: node), in: place.container, above: place.above)
        updateEditorVisibility(place.visible, for: node)
    }

    private func updateEditorVisibility(_ visible: Bool, for node: HNode) {
        textEditor.setVisible(visible)
        guard let list, let control = textEditor.control else { return }
        let id = node.id.uuidString
        if editorCoverage?.generation != list.generation || editorCoverage?.nodeID != id {
            editorCoverage = HydraEditorCoverage(list: list, nodeID: id)
        }
        let box = convert(control.bounds, from: control)
        // Alpha leaves the focused responder available for further input and lets an opaque
        // covering element receive touches. Scrolling or a new list can reveal it again.
        control.alpha = editorCoverage?.obscures(box, offset: currentDocumentOffset(), scrollers: scrollerOffsets) == true ? 0 : 1
    }

    /// After a new list (or a scroll, for a fixed control): follow the control, show the page's
    /// value, or drop the editor when the control is no longer painted.
    private func refreshTextEditor(syncValue: Bool = true) {
        guard let node = textEditor.node else {
            editorCoverage = nil
            return
        }
        guard let box = editingBox(for: node) else {
            editorCoverage = nil
            if textEditor.control?.isFirstResponder == true { KeyboardViewport.shared.editorLostByRenderAt = CFAbsoluteTimeGetCurrent() }
            textEditor.end(notify: false)
            return
        }
        let place = editorPlacement(box.rect)
        if let current = textEditor.container, current !== place.container {
            // The GPU view came or went: the field moves with the keyboard kept (re-begin).
            textEditor.end(notify: false)
            beginTextEditing(node)
            return
        }
        textEditor.place(borderBox: place.rect, style: input?.styles[node.id])
        updateEditorVisibility(place.visible, for: node)
        if syncValue { textEditor.sync() }
    }

    // MARK: Far images
    //
    // A page's decoded bitmaps used to stay resident while it was shown (`retainedImages`, the shown list's
    // `HydraResources`, the build session's table): a long a social site feed held every photo it ever showed and the
    // phone ran out of memory (blank white page, no jetsam). Images whose draws all lie more than `farReleaseScreens`
    // from the viewport now give their bitmap back (the draw stays in the list with its natural size; the builder is
    // told through `Input.farImageIDs` and neither restores nor requests them); within `farReloadScreens` they are
    // loaded again (pipeline memory cache, else the HTTP cache) and patched in place like any landing image. Draws in
    // fixed / sticky / transformed layers, inner scrollers, masks, canvases and videos are never released. Bitmaps no
    // draw references any more (removed elements) are released too. A memory warning releases everything beyond one
    // screen and trims the GPU textures. `HYDRADOM_FAR_IMAGES=0` = keep everything (old behaviour); `HYDRADOM_DEBUG=1`
    // logs.
    static let farImagesEnabled = ProcessInfo.processInfo.environment["HYDRADOM_FAR_IMAGES"] != "0"
    /// `HYDRADOM_FAR_RESTORE_LEGACY=1`: a far image coming back near always reloads through the image queue (old: blank
    /// for a second or more on a fast scroll back up, retail pagees). New: restored in the same scroll step from
    /// `RenderImagePipeline`'s decoded-image cache when it holds that size, as the browser app's `restorePurgedImage`.
    static let farRestoreLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_FAR_RESTORE_LEGACY"] == "1"
        if on { print("[Hydra] far images reload through the queue (HYDRADOM_FAR_RESTORE_LEGACY=1)") }
        return on
    }()
    /// A build submitted while an image was released as far (`Input.farImageIDs`) and applied after the scroll brought
    /// it back: the builder drew it without a bitmap and sent no request, and the host no longer counts it as far, so
    /// nothing restored it: a hero stayed blank on screen for good (a retail site, fast scroll back to the top).
    /// Entries of the new list in that state get their bitmap from the retained / decoded-image cache, else a new
    /// request. Ids released as far and brought back near since (`updateFarImages`): the only ones a stale build can
    /// blank.
    private var staleFarCandidates: Set<Int> = []
    private func restoreStaleFarEntries() {
        guard !staleFarCandidates.isEmpty, var shown = list, let res = resources else { return }
        var restored: [(Int, CGImage)] = []
        var due: [HydraImageRequest] = []
        for i in shown.images.indices {
            let e = shown.images[i]
            guard staleFarCandidates.contains(i), e.kind == .image, !e.decoded, res.images[i] == nil, farImages[i] == nil,
                  let key = keyByImageID[i], let req = loadedRequests[key] else { continue }
            staleFarCandidates.remove(i)   // one restore / request each (a failing image is not asked again)
            if let hit = retainedImages[key] ?? RenderImagePipeline.cached(source: req.source, targetSize: req.targetSize),
               let cg = hit.image.cgImage {
                retainedImages[key] = hit
                restored.append((i, cg))
            } else if !farKeys.contains(key) {
                due.append(req)   // a lazy one stays lazy (`shouldDeferLazy`); in-flight keys are not launched twice
            }
        }
        if !restored.isEmpty {
            let copy = HydraResources()
            copy.images = res.images
            copy.fonts = res.fonts
            for (i, cg) in restored {
                copy.images[i] = cg
                shown.images[i].decoded = true
            }
            list = shown
            resources = copy
        }
        if Self.debug, !restored.isEmpty || !due.isEmpty {
            print("[Hydra] stale far entries: restored=\(restored.count) requested=\(due.count)")
        }
        if !due.isEmpty { startImageLoads(due) }
    }

    static let farReleaseScreens: CGFloat = 3
    static let farReloadScreens: CGFloat = 2
    /// Released image ids with their fetch identity preserved for reload.
    private var farImages: [Int: RenderImagePipeline.Source] = [:]
    /// Image keys of released images that are still drawn (far away): their requests wait. Keyed by the exact key,
    /// never the URL — an earlier build parked by URL, so when a box changed size (new key, new id; the old id
    /// unreferenced and released) the new size's load waited forever (blank feed images).
    private var farKeys: Set<String> = []
    /// Requests for released images that a build re-reported (loaded when the image is near), by key.
    private var farRequests: [String: HydraImageRequest] = [:]
    /// Image key → table id (the last build's), and key → the request it was last loaded with.
    private var imageIDByKey: [String: Int] = [:]
    private var imageSources: [Int: RenderImagePipeline.Source] = [:]
    private var keyByImageID: [Int: String] = [:]
    private var loadedRequests: [String: HydraImageRequest] = [:]
    /// Image id → union of its draws (document coordinates), for ids that may be released.
    private var imageExtents: [Int: CGRect] = [:]
    /// Ids drawn somewhere that must keep their bitmap (see above).
    private var pinnedImageIDs: Set<Int> = []
    private var imagePaintPositions: [String: [ImagePaintPosition]] = [:]
    private var farCheckY: CGFloat = -1e9

    private struct ImagePaintPosition {
        enum Step {
            case fixed
            case transform(HydraTransform)
            case sticky(HydraSticky)
            case scroller(String, CGPoint)
        }

        let rect: CGRect
        let steps: [Step]

        func viewportRect(documentOffset: CGPoint, scrollers: [String: CGPoint]) -> CGRect? {
            var world = simd_float4x4.translation(-Float(documentOffset.x), -Float(documentOffset.y))
            // Compose in the same order as the painter's spaces. A fixed layer starts
            // a viewport space and therefore discards ancestor transforms and scroll.
            for step in steps {
                switch step {
                case .fixed:
                    world = matrix_identity_float4x4
                case .transform(let transform):
                    world = world * simd_float4x4(hydra: transform)
                case .sticky(let sticky):
                    let offset = sticky.scrollerID.map { scrollers[$0] ?? .zero } ?? documentOffset
                    let shift = sticky.translation(scroll: offset)
                    world = world * .translation(Float(shift.width), Float(shift.height))
                case .scroller(let id, let base):
                    let offset = scrollers[id] ?? base
                    world = world * .translation(-Float(offset.x), -Float(offset.y))
                }
            }
            guard let result = world.bounds(of: rect), result.minY.isFinite, result.maxY.isFinite else { return nil }
            return result
        }
    }

    private func resetFarImages() {
        farImages.removeAll(); farKeys.removeAll(); farRequests.removeAll(); loadedRequests.removeAll()
        staleFarCandidates.removeAll()
        imageIDByKey.removeAll(); keyByImageID.removeAll(); imageSources.removeAll()
        imageExtents.removeAll(); pinnedImageIDs.removeAll(); imagePaintPositions.removeAll(); farCheckY = -1e9
    }

    private func indexImageExtents(_ list: HydraDisplayList) {
        imagePaintPositions.removeAll(keepingCapacity: true)
        var pending: [Int: (key: String, rect: CGRect)] = [:]
        for (key, patches) in imagePatches {
            for patch in patches {
                if let rect = patch.visibilityRect { pending[patch.commandIndex] = (key, rect) }
            }
        }
        guard Self.farImagesEnabled || !pending.isEmpty else { return }
        let trackPositions = !pending.isEmpty
        var extents: [Int: CGRect] = [:]
        var pinned = Set<Int>()
        var stack: [(pinned: Bool, steps: Int)] = []
        var steps: [ImagePaintPosition.Step] = []
        var pinCount = 0
        for (index, command) in list.commands.enumerated() {
            switch command {
            case .beginLayer(let layer):
                if case .image(let id)? = layer.mask?.source { pinned.insert(id) }
                let transform = layer.transform.flatMap { $0.isIdentity ? nil : $0 }
                let pin = layer.fixed == true || layer.sticky != nil || transform != nil
                stack.append((pin, steps.count))
                if pin { pinCount += 1 }
                if trackPositions {
                    if layer.fixed == true { steps.append(.fixed) }
                    if let sticky = layer.sticky { steps.append(.sticky(sticky)) }
                    if let transform { steps.append(.transform(transform)) }
                }
            case .beginScroller(let scroller):
                stack.append((true, steps.count))
                pinCount += 1
                if trackPositions { steps.append(.scroller(scroller.nodeID, scroller.offset.cg)) }
            case .endLayer, .endScroller:
                if let outer = stack.popLast() {
                    if outer.pinned { pinCount -= 1 }
                    if steps.count > outer.steps { steps.removeLast(steps.count - outer.steps) }
                }
            case .image(let draw):
                let placement = pending[index]
                if let placement {
                    imagePaintPositions[placement.key, default: []].append(.init(rect: placement.rect, steps: steps))
                }
                if pinCount > 0 { pinned.insert(draw.imageID); continue }
                var rect = draw.tiling?.area.rect.cg ?? draw.clip?.rect.cg ?? draw.dest.cg
                // A worker rebuild can turn a released image back into a zero-size placeholder.
                // Keep its painted footprint so returning to it can restart the image request.
                if rect.width <= 0, rect.height <= 0, let placement { rect = placement.rect }
                guard rect.width > 0 || rect.height > 0 else { continue }
                extents[draw.imageID] = extents[draw.imageID].map { $0.union(rect) } ?? rect
            case .canvas(let draw), .video(let draw):
                if let id = draw.imageID { pinned.insert(id) }
            default: break
            }
        }
        for id in pinned { extents[id] = nil }
        imageExtents = extents
        pinnedImageIDs = pinned
    }

    /// Releases far bitmaps and reloads near released ones. True when the shown list changed
    /// (presented unless `present` is false: `apply` presents it itself).
    @discardableResult
    private func updateFarImages(screens: CGFloat = HydraRenderView.farReleaseScreens, present: Bool = true) -> Bool {
        guard Self.farImagesEnabled, var shown = list, let res = resources else { return false }
        let top = currentDocumentOffset().y
        farCheckY = top
        let h = max(200, CGFloat(shown.viewport.h))
        let keep = CGRect(x: -1e7, y: top - h * screens, width: 2e7, height: h * (2 * screens + 1))
        let reload = CGRect(x: -1e7, y: top - h * Self.farReloadScreens, width: 2e7, height: h * (2 * Self.farReloadScreens + 1))
        // Reload released images that are near again.
        var due: [HydraImageRequest] = []
        var restored: [(id: Int, cg: CGImage)] = []
        for (id, source) in farImages {
            // A new list can move a released image into a fixed, sticky, transformed
            // or inner-scroll layer. Those draws deliberately have no far extent.
            guard pinnedImageIDs.contains(id) || imageExtents[id]?.intersects(reload) == true else { continue }
            farImages[id] = nil
            staleFarCandidates.insert(id)
            let key = keyByImageID[id]
            if let key { farKeys.remove(key) }
            if let key, let req = farRequests.removeValue(forKey: key) ?? loadedRequests[key] {
                // The browser app `UIKitRenderView.restorePurgedImage`: back from the decoded-image cache at once when
                // it is there.
                if !Self.farRestoreLegacy, let hit = RenderImagePipeline.cached(source: req.source, targetSize: req.targetSize),
                   let cg = hit.image.cgImage {
                    retainedImages[key] = hit
                    restored.append((id, cg))
                    continue
                }
                var q = req; q.lazyRect = nil; due.append(q); continue
            }
            due.append(HydraImageRequest(source: source, targetSize: nil, density: 1, node: nil))
        }
        // Release far bitmaps (also ones a build started before their release brought back).
        var released: [Int] = []
        for i in shown.images.indices {
            let e = shown.images[i]
            guard e.kind == .image, let source = imageSources[i], res.images[i] != nil, !pinnedImageIDs.contains(i) else { continue }
            if farImages[i] == nil, let r = imageExtents[i], r.intersects(keep) { continue }
            released.append(i)
            farImages[i] = source
            // Only a drawn image's requests wait; an unreferenced one (an old size) never blocks a load.
            if imageExtents[i] != nil, let key = keyByImageID[i] { farKeys.insert(key) }
        }
        if Self.debug {
            // Drawn on screen without a bitmap (blank boxes): should be 0 once loads land.
            let visible = CGRect(x: -1e7, y: top, width: 2e7, height: h)
            let blank = imageExtents.filter { $0.value.intersects(visible) && res.images[$0.key] == nil }.map { $0.key }
            if !blank.isEmpty {
                print("[Hydra] far images visible without bitmap: \(blank.count) ids=\(blank.prefix(6)) far=\(blank.filter { farImages[$0] != nil }.count) parked=\(farRequests.count)")
                for id in blank.prefix(3) where id < shown.images.count {
                    let key = keyByImageID[id] ?? "?"
                    print("[Hydra]   blank id=\(id) kind=\(shown.images[id].kind) decoded=\(shown.images[id].decoded) inFlight=\(inFlightImages.contains(key)) queued=\(imageQueue[key] != nil) lazy=\(deferredLazyImages[key] != nil) retained=\(retainedImages[key] != nil) \((shown.images[id].url ?? "nil").prefix(110))")
                }
            }
        }
        if Self.debug, !released.isEmpty || !due.isEmpty {
            print("[Hydra] far images released=\(released.count) reloading=\(due.count) far=\(farImages.count) top=\(Int(top)) footprint=\(Int(PerfTrace.memoryFootprint().footprint / 1_048_576))MB")
        }
        if !due.isEmpty { startImageLoads(due, fromScroll: true) }
        guard !released.isEmpty || !restored.isEmpty else { return false }
        PerfTrace.count("hydra.farImagesReleased", ms: 0)
        let copy = HydraResources()        // the CG tiles rasterise off main from the old one
        copy.images = res.images
        copy.fonts = res.fonts
        for r in restored where shown.images.indices.contains(r.id) {
            copy.images[r.id] = r.cg
            shown.images[r.id].decoded = true
        }
        if Self.debug, !restored.isEmpty { print("[Hydra] far images restored from the decoded cache: \(restored.count)") }
        for id in released {
            copy.images[id] = nil
            shown.images[id].decoded = false   // `patchImage` puts it back when it lands
            if let key = keyByImageID[id] { retainedImages[key] = nil }
        }
        // Retained bitmaps of any released id (several keys can map to one image over a page's life).
        for key in Array(retainedImages.keys) {
            if let id = imageIDByKey[key], farImages[id] != nil { retainedImages[key] = nil }
        }
        listGeneration += 1
        shown.generation = listGeneration
        list = shown
        resources = copy
        if present {
            if let backend { backend.present(shown, resources: copy) } else { scheduleVisibleTiles() }
            setNeedsLayout()
        }
        return true
    }

    /// Page report section (2026-10-21, a social site white screen): what the shown list holds around the viewport and
    /// what the backend last drew.
    func reportLines() -> [String] {
        var out: [String] = []
        let top = currentDocumentOffset().y
        out.append("hydra view frame=\(frame) documentHeight=\(Int(documentHeight)) docOffset=\(top) pageScale=\(String(format: "%.3f", pageScale)) backend=\(backend.map { String(describing: type(of: $0)) } ?? "CG tiles")")
        out.append("builds submitted=\(buildsSubmitted) applied=\(buildsApplied) workerBusy=\(worker.isBusy) lastBuildMs=\(String(format: "%.1f", lastBuildMs)) lastApplied=\(lastAppliedBuild) listGeneration=\(listGeneration) cullDebt=\(cullDebt)")
        guard let list else { out.append("no list shown"); return out + (backend?.reportLines() ?? []) }
        let h = CGFloat(list.viewport.h)
        let visible = CGRect(x: -1e7, y: top, width: 2e7, height: h)
        var counts: [String: Int] = [:]
        var fixedDepth = 0, layers: [Bool] = []
        for c in list.commands {
            switch c {
            case .beginLayer(let l): let f = l.fixed == true; layers.append(f); if f { fixedDepth += 1 }
            case .endLayer: if layers.popLast() == true { fixedDepth -= 1 }
            case .fillRect(let r, _, _): if fixedDepth == 0, r.cg.intersects(visible) { counts["fill", default: 0] += 1 }
            case .image(let d): if fixedDepth == 0, d.dest.cg.intersects(visible) { counts["image", default: 0] += 1 }
            case .glyphRun(let g): if fixedDepth == 0, abs(CGFloat(g.origin.y) - top - h / 2) < h / 2 + 40 { counts["text", default: 0] += 1 }
            case .hitRegion(let r): if fixedDepth == 0, r.rect.cg.intersects(visible) { counts["hit", default: 0] += 1 }
            default: break
            }
        }
        let blank = imageExtents.filter { $0.value.intersects(visible) && resources?.images[$0.key] == nil }.count
        out.append("list gen=\(list.generation) cmds=\(list.commands.count) images=\(list.images.count) docSize=\(list.documentSize.cg) viewport=\(list.viewport.cg) canvas=\(list.canvasColor)")
        out.append("in viewport (non-fixed): \(counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")) imagesWithoutBitmap=\(blank)")
        let t = imageTiming, n = Double(max(1, t.n))
        out.append(String(format: "image loads: n=%d avgWait=%.0fms maxWait=%.0fms avgLoad=%.0fms maxLoad=%.0fms (wait = queued before starting, load = fetch + decode)",
                          t.n, t.wait / n, t.maxWait, t.load / n, t.maxLoad))
        out.append("image timelines (ms after the first stage):")
        out.append(contentsOf: ImageTrace.reportLines())
        out.append("images: retained=\(retainedImages.count) inFlight=\(inFlightImages.count) queued=\(imageQueue.count) deferredLazy=\(deferredLazyImages.count) patchesPending=\(imagePatches.count) far=\(farImages.count) farKeys=\(farKeys.count) parked=\(farRequests.count) resident=\(resources?.images.count ?? 0)")
        if let n = textEditor.node, let c = textEditor.container {
            out.append("text editor: <\((n.tagName ?? "?").lowercased())> in \(type(of: c)) visible")
        }
        if !videoOverlays.isEmpty { out.append("video overlays: \(videoDraws.count) draws, container=\(videoOverlays.container.map { String(describing: type(of: $0)) } ?? "nil")") }
        return out + (backend?.reportLines() ?? [])
    }

    private func didReceiveMemoryWarning() {
        print("[Hydra] memory warning: releasing images beyond one screen, trimming GPU textures")
        updateFarImages(screens: 1)
        backend?.trimMemory()
    }

    // MARK: Images

    /// `loading=lazy` images outside the lazy-load margin (phase 3: they stay lazy, as on
    /// the UIKit path), by in-flight key; re-checked on scroll (`loadDeferredLazyImages`).
    private var deferredLazyImages: [String: HydraImageRequest] = [:]
    private var dueLaunchScheduled = false
    private var pumpCheckInFlight = false
    private var pumpAgainAfterCheck = false
    private var pumpDistances: [String: CGFloat] = [:]
    static let imageQueueMainReadsLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_QUEUE_MAIN_READS_LEGACY"] == "1"
        if on { print("[Hydra] image queue reads nodes on main (HYDRADOM_IMAGE_QUEUE_MAIN_READS_LEGACY=1)") }
        return on
    }()

    private func shouldDeferLazy(_ request: HydraImageRequest, documentOffset: CGPoint, viewportHeight: CGFloat) -> Bool {
        guard let fallback = request.lazyRect else { return false }
        func isFar(_ rect: CGRect) -> Bool {
            rect.minY > viewportHeight * 2 || rect.maxY < -viewportHeight
        }
        let key = HydraDisplayListBuilder.imageKey(request.source, request.targetSize)
        if let positions = imagePaintPositions[key] {
            // All placements of this resource are outside the margin. An
            // unprojectable perspective box is conservatively allowed to load.
            return positions.allSatisfy {
                $0.viewportRect(documentOffset: documentOffset, scrollers: scrollerOffsets).map(isFar) ?? false
            }
        }
        return isFar(fallback.offsetBy(dx: -documentOffset.x, dy: -documentOffset.y))
    }

    private func loadDeferredLazyImages() {
        guard !deferredLazyImages.isEmpty else { return }
        let offset = currentDocumentOffset()
        let height = CGFloat(list?.viewport.h ?? Float(window?.bounds.height ?? 800))
        if !Self.scrollTreeReadsLegacy {
            // Geometry only: a node read takes the page tree's lock, which the page thread holds through a whole style
            // / layout pass, so every scroll frame waited for it (a retail site: 100-250 ms frames). A due request goes
            // to the queue under the key it was deferred with; a gone node is dropped when its load is launched off the
            // scroll path.
            var dueKeys: [(String, HydraImageRequest)] = []
            for (key, request) in deferredLazyImages where !shouldDeferLazy(request, documentOffset: offset, viewportHeight: height) {
                var ready = request
                ready.lazyRect = nil
                dueKeys.append((key, ready))
            }
            for (key, _) in dueKeys { deferredLazyImages[key] = nil }
            if !dueKeys.isEmpty { queueDueLazyImages(dueKeys) }
            return
        }
        var due: [HydraImageRequest] = []
        for (key, request) in deferredLazyImages {
            guard request.node != nil else { deferredLazyImages[key] = nil; continue }
            if !shouldDeferLazy(request, documentOffset: offset, viewportHeight: height) {
                deferredLazyImages[key] = nil
                var ready = request
                ready.lazyRect = nil
                due.append(ready)
            }
        }
        if !due.isEmpty { startImageLoads(due) }
    }

    /// Lazy images a scroll brought near: `startImageLoads` without reading their nodes (the keys are the ones
    /// they were deferred under). The launch itself waits for the next main-queue turn, outside the scroll frame.
    private func queueDueLazyImages(_ due: [(String, HydraImageRequest)]) {
        for (key, req) in due {
            let imageKey = HydraDisplayListBuilder.imageKey(req.source, req.targetSize)
            if farKeys.contains(imageKey) { farRequests[imageKey] = req; continue }
            loadedRequests[imageKey] = req
            if imageQueuedAt[key] == nil { imageQueuedAt[key] = CACurrentMediaTime(); ImageTrace.mark(req.url.absoluteString, "queued") }
            if !inFlightImages.contains(key) { imageQueue[key] = req }
        }
        if Self.scrollSteps { print("[HydraScrollSteps] \(due.count) lazy image(s) due, queued without tree reads") }
        schedulePump()
    }

    private func startImageLoads(_ requests: [HydraImageRequest], fromScroll: Bool = false) {
        let scale = window?.screen.scale ?? UIScreen.main.scale
        let offset = currentDocumentOffset()
        let height = CGFloat(list?.viewport.h ?? Float(window?.bounds.height ?? 800))
        for req in requests {
            let nodeHash = Self.scrollTreeReadsLegacy ? (req.node.map { $0.hkey.hashValue } ?? 0) : (req.nodeKeyUnverified?.hashValue ?? 0)
            let key = "\(req.source.cacheID)|\(req.targetSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "")|\(nodeHash)"
            if shouldDeferLazy(req, documentOffset: offset, viewportHeight: height) {
                if !inFlightImages.contains(key) { deferredLazyImages[key] = req }
                continue
            }
            deferredLazyImages[key] = nil
            let imageKey = HydraDisplayListBuilder.imageKey(req.source, req.targetSize)
            if farKeys.contains(imageKey) {
                // released as far from the viewport: `updateFarImages` loads it again when it is near
                farRequests[imageKey] = req
                continue
            }
            loadedRequests[imageKey] = req
            if imageQueuedAt[key] == nil { imageQueuedAt[key] = CACurrentMediaTime(); ImageTrace.mark(req.url.absoluteString, "queued") }
            if Self.imageQueueEnabled {
                if !inFlightImages.contains(key) { imageQueue[key] = req }
                continue
            }
            launchImageLoad(key: key, req, scale: scale)
        }
        if fromScroll, !Self.scrollTreeReadsLegacy { schedulePump() } else { pumpImageQueue() }
    }

    /// The image queue's launch (it reads nodes: the tree's lock) on the next main-queue turn, not in a scroll frame.
    private func schedulePump() {
        guard !dueLaunchScheduled else { return }
        dueLaunchScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.dueLaunchScheduled = false
            let t0 = CACurrentMediaTime()
            self.pumpImageQueue()
            if Self.scrollSteps, CACurrentMediaTime() - t0 > 0.004 {
                print(String(format: "[HydraScrollSteps] deferred image launch %.1f ms", (CACurrentMediaTime() - t0) * 1000))
            }
        }
    }

    // Image loads nearest the viewport first (2026-10-21, a social site images "super slow"): every request of a build
    // used to start at once — a social site's feed holds ~860 <img>, so the visible ones queued behind the network and
    // decode work of the whole feed. Now at most `maxImageLoads` run, the nearest to the viewport (requests without a
    // box first) taken whenever a slot frees or the page scrolls. Off in auto-compare runs (the capture waits for every
    // load); `HYDRADOM_IMAGE_QUEUE=0` = all at once.
    static let imageQueueEnabled = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_QUEUE"] != "0"
        && !UserDefaults.standard.bool(forKey: "hydradom.autoCompare")
    static let maxImageLoads = 16
    private var imageQueue: [String: HydraImageRequest] = [:]
    /// Image load timing (page report, `HYDRADOM_DEBUG=1` lines): queued → started → landed.
    private var imageQueuedAt: [String: CFTimeInterval] = [:]
    private var imageTiming = (n: 0, wait: 0.0, load: 0.0, maxWait: 0.0, maxLoad: 0.0)

    /// Requests whose element was out of the document when their turn came (retail page fix). React moves nodes by
    /// removing and re-inserting them, and a page that then goes quiet builds no later list to ask again: the $500 hero
    /// stayed blank for good. They wait here and go back in the queue once their element is in a document again; a
    /// released element drops out. `HYDRADOM_PARK_DETACHED=0` = dropped as before (A/B).
    private var parkedDetachedImages: [String: HydraImageRequest] = [:]
    static let parkDetachedImages = ProcessInfo.processInfo.environment["HYDRADOM_PARK_DETACHED"] != "0"

    /// `pumpImageQueue` with its node reads (liveness, document membership, parked images) on the page thread, the
    /// tree's owner: on Just's tree each read takes the tree's lock, which the page thread holds through a style or
    /// layout pass, so main stalled on them for tens of ms while scrolling (a retail site). Main orders the queue by
    /// geometry, the page thread says which nodes are still in the document, main launches.
    /// `HYDRADOM_IMAGE_QUEUE_MAIN_READS_LEGACY=1` = the reads on main.
    private func pumpImageQueueOffMainReads() {
        guard let treeWriter else { return }
        if !Self.imageDirectLaunchLegacy { launchDrawnNearImages() }
        guard !pumpCheckInFlight else { pumpAgainAfterCheck = true; return }
        let parked = Array(parkedDetachedImages)
        guard !imageQueue.isEmpty || !parked.isEmpty else { return }
        let free = Self.maxImageLoads + 6 - inFlightImages.count
        guard free > 0 || !parked.isEmpty else { return }
        let offset = currentDocumentOffset()
        let height = CGFloat(list?.viewport.h ?? 800)
        func distance(_ request: HydraImageRequest) -> CGFloat {
            func viewportDistance(_ rect: CGRect) -> CGFloat { max(0, rect.minY - height, -rect.maxY) }
            let key = HydraDisplayListBuilder.imageKey(request.source, request.targetSize)
            if let positions = imagePaintPositions[key] {
                return positions.map {
                    $0.viewportRect(documentOffset: offset, scrollers: scrollerOffsets).map(viewportDistance) ?? 0
                }.min() ?? 0
            }
            return request.rect.map { viewportDistance($0.offsetBy(dx: -offset.x, dy: -offset.y)) } ?? 0
        }
        let order = imageQueue.map { (key: $0.key, request: $0.value, distance: distance($0.value)) }
            .sorted { $0.distance < $1.distance }
            .prefix(max(0, free) + 8)
        let candidates = order.map { (key: $0.key, request: $0.request) }
        pumpDistances = Dictionary(order.map { ($0.key, $0.distance) }, uniquingKeysWith: { a, _ in a })
        pumpCheckInFlight = true
        let boxed = UncheckedSend((candidates, parked))
        treeWriter { [weak self] in
            let (cands, parkedNow) = boxed.value
            // nil: the node is gone; true / false: in the document or not. Requests with no node stay "true".
            let queueState: [Bool?] = cands.map { c in
                guard c.request.rect != nil || c.request.nodeKeyUnverified != nil else { return true }
                guard let n = c.request.node else { return c.request.rect == nil ? true : nil }
                return HydraRenderView.isInDocumentOnTreeThread(n)
            }
            let parkedState: [Bool?] = parkedNow.map { p in p.value.node.map(HydraRenderView.isInDocumentOnTreeThread) }
            let result = UncheckedSend((cands, queueState, parkedNow, parkedState))
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finishImagePump(result.value) }
            }
        }
    }

    /// Images the shown list draws within a screen of the viewport launch on main at once, with no liveness check on
    /// the page thread (2026-12-25, a browser app parity). The check rode the page thread, so on a page whose scripts
    /// hold it (a retail site: layout reads of hundreds of ms, long tasks) every slot that freed waited for the next
    /// gap between page tasks: images queued 5-14 s with nothing in flight, and the screen stayed half blank. the
    /// browser app's UIKit renderer loads a drawn image without asking the page. A node drawn by the shown list is in
    /// the document as of that list; the stamp still checks the current source on the tree's thread. Farther images
    /// keep the page-thread check. `HYDRADOM_IMAGE_DIRECT_LAUNCH_LEGACY=1` = every launch waits for the check (old);
    /// `HYDRADOM_DEBUG=1` prints `[HydraImg] direct launch N`.
    static let imageDirectLaunchLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_DIRECT_LAUNCH_LEGACY"] == "1"
        if on { print("[HydraImg] image launches wait for the page thread's liveness check (HYDRADOM_IMAGE_DIRECT_LAUNCH_LEGACY=1)") }
        return on
    }()

    private func launchDrawnNearImages() {
        guard !imageQueue.isEmpty, inFlightImages.count < Self.maxImageLoads + 6 else { return }
        let offset = currentDocumentOffset()
        let height = CGFloat(list?.viewport.h ?? 800)
        var near: [(key: String, request: HydraImageRequest, distance: CGFloat)] = []
        func viewportDistance(_ rect: CGRect) -> CGFloat { max(0, rect.minY - height, -rect.maxY) }
        for (key, request) in imageQueue {
            let d: CGFloat
            if let positions = imagePaintPositions[HydraDisplayListBuilder.imageKey(request.source, request.targetSize)],
               !positions.isEmpty {
                d = positions.map {
                    $0.viewportRect(documentOffset: offset, scrollers: scrollerOffsets).map(viewportDistance) ?? 0
                }.min() ?? 0
            } else if let rect = request.rect {
                d = viewportDistance(rect.offsetBy(dx: -offset.x, dy: -offset.y))
            } else if request.nodeKeyUnverified == nil {
                d = 0   // no element (a far image reloaded, a CSS image): the page-thread check always passes it
            } else { continue }
            if d <= height { near.append((key, request, d)) }
        }
        guard !near.isEmpty else { return }
        near.sort { $0.distance < $1.distance }
        let scale = window?.screen.scale ?? UIScreen.main.scale
        var launched = 0
        for c in near {
            guard inFlightImages.count < Self.maxImageLoads || (c.distance == 0 && inFlightImages.count < Self.maxImageLoads + 6) else { break }
            imageQueue[c.key] = nil
            launchImageLoad(key: c.key, c.request, scale: scale)
            launched += 1
        }
        if Self.debug, launched > 0 { print("[HydraImg] direct launch \(launched) (queued \(imageQueue.count))") }
    }

    nonisolated static func isInDocumentOnTreeThread(_ node: HNode) -> Bool {
        var cur: HNode? = node
        var hops = 0
        while let c = cur, hops < 4096 {
            if c.nodeType == .document { return true }
            cur = c.parent
            hops += 1
        }
        return false
    }

    private func finishImagePump(_ r: ([(key: String, request: HydraImageRequest)], [Bool?], [(key: String, value: HydraImageRequest)], [Bool?])) {
        pumpCheckInFlight = false
        let (cands, queueState, parked, parkedState) = r
        for (i, p) in parked.enumerated() {
            guard parkedDetachedImages[p.key] != nil else { continue }
            switch parkedState[i] {
            case nil: parkedDetachedImages[p.key] = nil
            case true?:
                parkedDetachedImages[p.key] = nil
                if !inFlightImages.contains(p.key), imageQueue[p.key] == nil {
                    imageQueue[p.key] = p.value
                    imageQueuedAt[p.key] = CACurrentMediaTime()
                    ImageTrace.mark(p.value.url.absoluteString, "unparked")
                }
            case false?: break
            }
        }
        let scale = window?.screen.scale ?? UIScreen.main.scale
        for (i, c) in cands.enumerated() {
            guard imageQueue[c.key] != nil else { continue }   // launched or dropped meanwhile
            let req = c.request
            let near = (pumpDistances[c.key] ?? 1) == 0
            guard inFlightImages.count < Self.maxImageLoads || (near && inFlightImages.count < Self.maxImageLoads + 6) else { break }
            switch queueState[i] {
            case nil:
                imageQueue[c.key] = nil
                ImageTrace.mark(req.url.absoluteString, "droppedGone")
            case false?:
                imageQueue[c.key] = nil
                imageQueuedAt[c.key] = nil; ImageTrace.mark(req.url.absoluteString, "droppedDetached")
                if Self.parkDetachedImages { parkedDetachedImages[c.key] = req }
            case true?:
                imageQueue[c.key] = nil
                launchImageLoad(key: c.key, req, scale: scale)
            }
        }
        if pumpAgainAfterCheck { pumpAgainAfterCheck = false; pumpImageQueueOffMainReads() }
    }

    private func unparkReattachedImages() {
        guard !parkedDetachedImages.isEmpty else { return }
        for (key, req) in parkedDetachedImages {
            guard let n = req.node else { parkedDetachedImages[key] = nil; continue }
            if isInDocument(n) {
                parkedDetachedImages[key] = nil
                if !inFlightImages.contains(key), imageQueue[key] == nil {
                    imageQueue[key] = req
                    imageQueuedAt[key] = CACurrentMediaTime()
                    ImageTrace.mark(req.url.absoluteString, "unparked")
                }
            }
        }
    }

    private func pumpImageQueue() {
        if treeWriter != nil, !Self.imageQueueMainReadsLegacy { pumpImageQueueOffMainReads(); return }
        unparkReattachedImages()
        // Images in the viewport get 6 more slots: a screen that just opened shows first, whatever the
        // page queued before it.
        guard !imageQueue.isEmpty, inFlightImages.count < Self.maxImageLoads + 6 else { return }
        let scale = window?.screen.scale ?? UIScreen.main.scale
        let offset = currentDocumentOffset()
        let height = CGFloat(list?.viewport.h ?? 800)
        func distance(_ request: HydraImageRequest) -> CGFloat {
            func viewportDistance(_ rect: CGRect) -> CGFloat { max(0, rect.minY - height, -rect.maxY) }
            let key = HydraDisplayListBuilder.imageKey(request.source, request.targetSize)
            if let positions = imagePaintPositions[key] {
                return positions.map {
                    $0.viewportRect(documentOffset: offset, scrollers: scrollerOffsets).map(viewportDistance) ?? 0
                }.min() ?? 0
            }
            return request.rect.map { viewportDistance($0.offsetBy(dx: -offset.x, dy: -offset.y)) } ?? 0
        }
        let order = imageQueue.map { (key: $0.key, request: $0.value, distance: distance($0.value)) }
            .sorted { $0.distance < $1.distance }
        for (key, req, distance) in order {
            guard inFlightImages.count < Self.maxImageLoads || (distance == 0 && inFlightImages.count < Self.maxImageLoads + 6) else { break }
            imageQueue[key] = nil
            if req.node == nil, req.rect != nil { ImageTrace.mark(req.url.absoluteString, "droppedGone"); continue }   // its element is gone
            // Its element left the document (a social site swaps whole screens: the feed's queued photos kept every
            // slot busy and the photo viewer's own photo waited 7 s behind them). A later list asks again.
            if let n = req.node, !isInDocument(n) {
                imageQueuedAt[key] = nil; ImageTrace.mark(req.url.absoluteString, "droppedDetached")
                if Self.parkDetachedImages { parkedDetachedImages[key] = req }
                continue
            }
            launchImageLoad(key: key, req, scale: scale)
        }
    }

    /// Whether `node` is still in a document tree, as of the shown list's tap snapshot (it holds the ancestors of the
    /// list's image requests); a node outside it walks the tree.
    private func isInDocument(_ node: HNode) -> Bool {
        guard tapSnapshot != nil, tapEntry(node) != nil else { return Self.isInDocument(node) }
        var cur: HNode? = node
        var hops = 0
        while let c = cur, hops < 4096 {
            guard let e = tapEntry(c) else { return Self.isInDocument(c) }
            if e.isDocument { return true }
            cur = e.parent
            hops += 1
        }
        return false
    }

    /// Whether `node` is still in a document tree (its ancestor chain ends at a document node).
    private static func isInDocument(_ node: HNode) -> Bool {
        var cur: HNode? = node
        var hops = 0
        while let c = cur, hops < 4096 {
            if c.nodeType == .document { return true }
            cur = c.parent
            hops += 1
        }
        return false
    }

    private func launchImageLoad(key: String, _ req: HydraImageRequest, scale: CGFloat) {
            if let allows = allowsNetworkURL, ["http", "https"].contains(req.url.scheme?.lowercased() ?? ""),
               !allows(req.url) {
                ImageTrace.mark(req.url.absoluteString, "blockedByPolicy")
                imageQueuedAt[key] = nil
                return
            }
            guard inFlightImages.insert(key).inserted else { return }
            let node = req.node
            let source = req.source, url = req.url, target = req.targetSize, density = req.density
            let started = CACurrentMediaTime()
            let queued = imageQueuedAt.removeValue(forKey: key) ?? started
            ImageTrace.mark(url.absoluteString, "start")
            ImagePaintTracker.task { [weak self] in
                let loaded = await RenderImagePipeline.shared.load(source: source, targetSize: target, scale: scale)
                guard let self else { return }
                self.inFlightImages.remove(key)
                let now = CACurrentMediaTime(), wait = (started - queued) * 1000, load = (now - started) * 1000
                self.imageTiming.n += 1; self.imageTiming.wait += wait; self.imageTiming.load += load
                self.imageTiming.maxWait = max(self.imageTiming.maxWait, wait); self.imageTiming.maxLoad = max(self.imageTiming.maxLoad, load)
                if Self.debug {
                    print(String(format: "[HydraImg] wait=%.0fms load=%.0fms inFlight=%d queued=%d ok=%d %@", wait, load,
                                 self.inFlightImages.count, self.imageQueue.count, loaded != nil ? 1 : 0, String(url.absoluteString.prefix(90))))
                }
                if let loaded { self.retainedImages[HydraDisplayListBuilder.imageKey(source, target)] = loaded }
                ImageTrace.mark(url.absoluteString, loaded != nil ? "landed" : "failed")
                if let cg = loaded?.image.cgImage { ImageTrace.bind(cg, url: url.absoluteString) }
                if let node {
                    HydraMainStall.main(.stamp) {
                        if let loaded { self.stampDecoded(node, loaded: loaded, density: density, source: source) }
                        else { self.stampFailed(node, density: density, source: source) }
                    }
                }
                if let loaded {
                    // Paint it in place (phase 3: no list rebuild).
                    self.queueLandedImage(key: HydraDisplayListBuilder.imageKey(source, target), source: source, loaded: loaded)
                }
                self.pumpImageQueue()
            }
    }

    private var settledImageSources: [UUID: RenderImagePipeline.Source] = [:]

    private func isCurrentImageSource(_ node: HNode, density: Double, source: RenderImagePipeline.Source) -> Bool {
        guard node.tagName == "img", node.attributes["data-rn-pseudo-image"] == nil else { return true }
        guard let document = node.justOwnerDocument as? HNode, let input else { return false }
        let viewport: CSSViewport
        let fallback: URL?
        if document == input.document {
            viewport = input.viewport
            fallback = input.baseURL
        } else if let frame = input.frames.values.first(where: { $0.document == document }) {
            viewport = frame.viewport
            fallback = frame.baseURL
        } else {
            // An active frame can stop being laid out while its request is in flight.
            return source.cacheID == source.url.absoluteString && NestedBrowsingContextStore.shared.context(owningDocument: document) != nil
        }
        let selection = ImageSourceResolver.selectImageSource(
            for: node, viewport: viewport, baseURL: fallback.map { DocumentBaseURL.of(document, fallback: $0) })
        guard let selection, selection.density == density else { return false }
        return RenderImagePipeline.Source(selection.url, node: node) == source
    }

    private func recordSettledImageSource(_ node: HNode, source: RenderImagePipeline.Source) -> Bool {
        guard node.tagName == "img" else { return false }
        let previous = settledImageSources.updateValue(source, forKey: node.id)
        let currentURL = source.url.absoluteString
        let selectedChanged = node.attributes["__currentsrc"] != currentURL
        if selectedChanged { writeTree(node, [("__currentsrc", currentURL)]) }
        return previous != source || selectedChanged
    }

    private func imageCompletionEventKey(_ node: HNode, density: Double, source: RenderImagePipeline.Source) -> String? {
        let signature = PageRules.imageSourceKey(node)
        guard isCurrentImageSource(node, density: density, source: source),
              PageRules.imageSourceKey(node) == signature else { return nil }
        return PageRules.imageEventKey(node, sourceKey: signature, selectedURL: source.url)
    }

    /// `UIKitRenderView.noteImageDecoded`: the natural size layout reads.
    private func stampDecoded(_ node: HNode, loaded: RenderImagePipeline.LoadedImage, density: Double, source: RenderImagePipeline.Source) {
        if stampOnTreeThread(node, loaded: loaded, density: density, source: source) { return }
        guard let eventKey = imageCompletionEventKey(node, density: density, source: source) else { return }
        let wKey = RenderRules.intrinsicWidthAttribute, hKey = RenderRules.intrinsicHeightAttribute
        let rKey = CSSLayoutEngine.naturalRatioAttribute, eKey = CSSLayoutEngine.imageErrorAttribute
        var ops: [(name: String, value: String?)] = []
        var changed = node.attributes[eKey] != nil
        if changed { ops.append((eKey, nil)) }
        if recordSettledImageSource(node, source: source) { changed = true }
        if !loaded.natural.hasSize {
            let r = loaded.natural.ratio.map { String(format: "%.6f", $0) } ?? "0"
            if node.attributes[wKey] != nil { ops.append((wKey, nil)); changed = true }
            if node.attributes[hKey] != nil { ops.append((hKey, nil)); changed = true }
            if node.attributes[rKey] != r { ops.append((rKey, r)); changed = true }
            writeTree(node, ops)   // before `settled`: the host may read them there
            if changed { settled(node, eventKey: eventKey) }
            return
        }
        let size = loaded.intrinsicSize
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            writeTree(node, ops)   // before `settled`: the host may read them there
            if changed { settled(node, eventKey: eventKey) }
            return
        }
        let d = CGFloat(density > 0 ? density : 1)
        let w = String(format: "%.2f", size.width / d), h = String(format: "%.2f", size.height / d)
        if node.attributes[rKey] != nil { ops.append((rKey, nil)); changed = true }
        if node.attributes[wKey] != w || node.attributes[hKey] != h {
            ops.append((wKey, w))
            ops.append((hKey, h))
            changed = true
        }
        writeTree(node, ops)   // before `settled`: the host may read them there
        if changed { settled(node, eventKey: eventKey) }
    }

    private func stampFailed(_ node: HNode, density: Double, source: RenderImagePipeline.Source) {
        if stampOnTreeThread(node, loaded: nil, density: density, source: source) { return }
        guard let eventKey = imageCompletionEventKey(node, density: density, source: source) else { return }
        let changedSource = recordSettledImageSource(node, source: source)
        guard changedSource || node.attributes[CSSLayoutEngine.imageErrorAttribute] == nil else { return }
        var ops: [(name: String, value: String?)] = [(CSSLayoutEngine.imageErrorAttribute, "1")]
        for key in [RenderRules.intrinsicWidthAttribute, RenderRules.intrinsicHeightAttribute,
                    CSSLayoutEngine.naturalRatioAttribute] where node.attributes[key] != nil {
            ops.append((key, nil))
        }
        writeTree(node, ops)
        settled(node, eventKey: eventKey)
    }

    // MARK: Image stamps on the tree's thread
    //
    // With a `treeWriter` (HydraDOM stage 2: the page thread owns the tree) a decoded or failed image's whole stamp —
    // the current-source check (`selectImageSource`, `DocumentBaseURL.of`'s walk for `<base>`), the event key, the
    // `__currentsrc` / natural-size attribute reads and writes and the pseudo-image's origin — runs where the writes
    // run, and main only gets the outcome back (`settled`). Main used to make each of those reads itself, every one a
    // tree-lock acquire that waited out the page thread's layout read batch: a reference site's image stamps were ~0.7
    // s of main in a 14 s sample, all `__ulock_wait2`. A frame's image whose document is not one this view laid out
    // falls back to main's check (the frame store is main's). `HYDRADOM_IMAGE_STAMP_MAIN_LEGACY=1` = the reads on main
    // (old).

    nonisolated static let imageStampMainLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_STAMP_MAIN_LEGACY"] == "1"
        print(on ? "[HydraImg] image stamps read the tree on main (HYDRADOM_IMAGE_STAMP_MAIN_LEGACY=1)"
                 : "[HydraImg] image stamps read the tree on the tree's thread")
        return on
    }()

    /// What a stamp needs from main, captured there.
    private struct StampContext: @unchecked Sendable {
        let node: HNode
        let loaded: RenderImagePipeline.LoadedImage?   // nil = the load failed
        let density: Double
        let source: RenderImagePipeline.Source
        let mainDocument: HNode?
        let viewport: CSSViewport
        let baseURL: URL?
        let frames: [(document: HNode, viewport: CSSViewport, baseURL: URL?)]
        let previous: RenderImagePipeline.Source?
        let wantsDocumentRoot: Bool
    }

    /// The stamp's outcome, for main.
    private enum StampOutcome: @unchecked Sendable {
        /// Not the image's current source (or nothing to do).
        case none
        /// The source is current; `changed` = layout or the page must hear of it (`settled`).
        case current(eventKey: String, isImage: Bool, changed: Bool, pseudoOrigin: HNode?, root: HNode?)
        /// The image's document is not one of this view's: main decides (the old path).
        case frameMiss
    }

    /// Runs the stamp on the tree's thread when this view has one; false = the caller stamps on main.
    private func stampOnTreeThread(_ node: HNode, loaded: RenderImagePipeline.LoadedImage?, density: Double,
                                   source: RenderImagePipeline.Source) -> Bool {
        guard let treeWriter, !Self.imageStampMainLegacy, !stampsOnMainOnly else { return false }
        let ctx = StampContext(node: node, loaded: loaded, density: density, source: source,
                               mainDocument: input?.document, viewport: input?.viewport ?? CSSViewport(width: 1, height: 1),
                               baseURL: input?.baseURL,
                               frames: (input?.frames.values).map { $0.map { ($0.document, $0.viewport, $0.baseURL) } } ?? [],
                               previous: settledImageSources[node.id], wantsDocumentRoot: frameLayouts.hasFrames)
        let wrote = treeWrote
        treeWriter { [weak self] in
            let outcome = Self.stampHere(ctx)
            if case .current(_, _, true, _, _) = outcome { wrote?(ctx.node) }
            let boxed = UncheckedSend(outcome)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { HydraMainStall.main(.stamp) { self?.finishStamp(ctx, boxed.value) } }
            }
        }
        return true
    }

    /// Main: the tree's thread finished a stamp.
    private func finishStamp(_ ctx: StampContext, _ outcome: StampOutcome) {
        guard ctx.mainDocument == input?.document else { return }   // a stamp of the previous document
        switch outcome {
        case .none: return
        case .frameMiss:
            // The old path, on main (frames this view does not lay out; rare).
            if let loaded = ctx.loaded { stampDecodedOnMain(ctx.node, loaded: loaded, density: ctx.density, source: ctx.source) }
            else { stampFailedOnMain(ctx.node, density: ctx.density, source: ctx.source) }
        case .current(let eventKey, let isImage, let changed, let origin, let root):
            if isImage { settledImageSources[ctx.node.id] = ctx.source }
            guard changed else { return }
            imageDidDecode?(ctx.node, eventKey)
            if let root { frameLayouts.noteImageStamp(root: root, mainDocument: shownDocument) }
            if let origin { imageDidDecode?(origin, nil) }
        }
    }

    private func stampDecodedOnMain(_ node: HNode, loaded: RenderImagePipeline.LoadedImage, density: Double,
                                    source: RenderImagePipeline.Source) {
        withoutTreeThreadStamps { stampDecoded(node, loaded: loaded, density: density, source: source) }
    }
    private func stampFailedOnMain(_ node: HNode, density: Double, source: RenderImagePipeline.Source) {
        withoutTreeThreadStamps { stampFailed(node, density: density, source: source) }
    }
    /// Set while main runs the old stamp itself (its writes still go through `writeTree`).
    private var stampsOnMainOnly = false
    private func withoutTreeThreadStamps(_ body: () -> Void) {
        stampsOnMainOnly = true
        defer { stampsOnMainOnly = false }
        body()
    }

    /// The tree's thread: the stamp (`stampDecoded` / `stampFailed` with the current-source check), writes applied here.
    nonisolated private static func stampHere(_ ctx: StampContext) -> StampOutcome {
        let node = ctx.node, source = ctx.source
        // `isCurrentImageSource`
        var current = true
        if node.tagName == "img", node.attributes["data-rn-pseudo-image"] == nil {
            guard let document = node.justOwnerDocument as? HNode, let main = ctx.mainDocument else { return .none }
            let viewport: CSSViewport
            let fallback: URL?
            if document == main {
                viewport = ctx.viewport
                fallback = ctx.baseURL
            } else if let frame = ctx.frames.first(where: { $0.document == document }) {
                viewport = frame.viewport
                fallback = frame.baseURL
            } else {
                return .frameMiss
            }
            let selection = ImageSourceResolver.selectImageSource(
                for: node, viewport: viewport, baseURL: fallback.map { DocumentBaseURL.of(document, fallback: $0) })
            if let selection, selection.density == ctx.density {
                current = RenderImagePipeline.Source(selection.url, node: node) == source
            } else {
                current = false
            }
        }
        // `imageCompletionEventKey`
        let signature = PageRules.imageSourceKey(node)
        guard current, PageRules.imageSourceKey(node) == signature else { return .none }
        let eventKey = PageRules.imageEventKey(node, sourceKey: signature, selectedURL: source.url)
        // `recordSettledImageSource`
        let isImage = node.tagName == "img"
        var sourceChanged = false
        if isImage {
            let currentURL = source.url.absoluteString
            let selectedChanged = node.attributes["__currentsrc"] != currentURL
            if selectedChanged { node.setAttribute(name: "__currentsrc", value: currentURL) }
            sourceChanged = ctx.previous != source || selectedChanged
        }
        let wKey = RenderRules.intrinsicWidthAttribute, hKey = RenderRules.intrinsicHeightAttribute
        let rKey = CSSLayoutEngine.naturalRatioAttribute, eKey = CSSLayoutEngine.imageErrorAttribute
        var ops: [(name: String, value: String?)] = []
        var changed: Bool
        if let loaded = ctx.loaded {
            changed = node.attributes[eKey] != nil
            if changed { ops.append((eKey, nil)) }
            if sourceChanged { changed = true }
            if !loaded.natural.hasSize {
                let r = loaded.natural.ratio.map { String(format: "%.6f", $0) } ?? "0"
                if node.attributes[wKey] != nil { ops.append((wKey, nil)); changed = true }
                if node.attributes[hKey] != nil { ops.append((hKey, nil)); changed = true }
                if node.attributes[rKey] != r { ops.append((rKey, r)); changed = true }
            } else {
                let size = loaded.intrinsicSize
                if size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 {
                    let d = CGFloat(ctx.density > 0 ? ctx.density : 1)
                    let w = String(format: "%.2f", size.width / d), h = String(format: "%.2f", size.height / d)
                    if node.attributes[rKey] != nil { ops.append((rKey, nil)); changed = true }
                    if node.attributes[wKey] != w || node.attributes[hKey] != h {
                        ops.append((wKey, w))
                        ops.append((hKey, h))
                        changed = true
                    }
                }
            }
        } else {
            guard sourceChanged || node.attributes[eKey] == nil else {
                return .current(eventKey: eventKey, isImage: isImage, changed: false, pseudoOrigin: nil, root: nil)
            }
            ops.append((eKey, "1"))
            for key in [wKey, hKey, rKey] where node.attributes[key] != nil { ops.append((key, nil)) }
            changed = true
        }
        for op in ops {
            if let v = op.value {
                if node.attributes[op.name] != v { node.setAttribute(name: op.name, value: v) }
            } else if node.attributes[op.name] != nil {
                node.removeAttribute(name: op.name)
            }
        }
        var origin: HNode?
        var root: HNode?
        if changed {
            if node.attributes["data-rn-pseudo-image"] != nil, let box = node.parent,
               box.attributes["data-rn-pseudo"] != nil { origin = box.parent }
            if ctx.wantsDocumentRoot { root = NestedBrowsingContextStore.documentRoot(of: node) }
        }
        return .current(eventKey: eventKey, isImage: isImage, changed: changed, pseudoOrigin: origin, root: root)
    }

    /// `noteImageSettledForLayout`: relayout (and `load`/`error`) for the image.
    private func settled(_ node: HNode, eventKey: String) {
        imageDidDecode?(node, eventKey)
        frameLayouts.noteImageStamp(node, mainDocument: lastDocument)
        if node.attributes["data-rn-pseudo-image"] != nil, let box = node.parent,
           box.attributes["data-rn-pseudo"] != nil, let origin = box.parent {
            imageDidDecode?(origin, nil)
        }
    }

    // MARK: Debug dump (`HYDRADOM_DUMP=1`)

    /// `Documents/hydra/display-list.json` (+ `.bin`); `visual_loop.sh --hydra`
    /// copies them into the run directory.
    private func dumpList(_ list: HydraDisplayList) {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let dir = docs.appendingPathComponent("hydra", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let json = try? list.encodedJSON(pretty: false) {
            try? json.write(to: dir.appendingPathComponent("display-list.json"))
        }
        if let bin = try? list.encodedBinary() {
            try? bin.write(to: dir.appendingPathComponent("display-list.bin"))
        }
    }
}

// MARK: - Seams for page-text selection and accessibility (HydraTextSelection.swift, HydraAccessibility.swift)

extension HydraRenderView {
    var overlayList: HydraDisplayList? { list }
    var overlayListGeneration: Int { listGeneration }
    var overlayDocumentOffset: CGPoint { currentDocumentOffset() }
    func overlayScrollerOffset(_ id: String) -> CGPoint? { scrollerOffsets[id] }
    /// Where overlays drawn over the page go (the text editor's placement): above the stationary GPU view in its
    /// host, clipped to that view's frame; else inside this view (document coordinates).
    var overlayPlacement: (container: UIView, above: UIView?, clip: CGRect) {
        if let backend, backendIsStationary, let host = backend.view.superview, backend.view.window != nil {
            return (host, backend.view, backend.view.frame)
        }
        return (self, nil, bounds)
    }
    /// The topmost hit region at `p` (document coordinates) is a link or a text field the editor takes.
    func overlayHitIsLinkOrEditable(at p: CGPoint) -> Bool {
        let offset = currentDocumentOffset()
        let vp = CGPoint(x: p.x - offset.x, y: p.y - offset.y)
        for r in hitRegions.reversed() where liveRect(r, documentOffset: offset).contains(r.fixed ? vp : p) {
            if r.href != nil { return true }
            if let n = nodes[r.nodeID], tapSnapshot?.editable.contains(n.id) == true { return true }
            return false
        }
        return false
    }
    func overlayScriptedTap(documentPoint p: CGPoint) { performTap(at: p, forceLog: true) }
    func overlayRequestRebuild() { rebuild() }
    var overlayTapSnapshot: HydraTapSnapshot? { tapSnapshot }
}
#endif

/// Scroll snapping for HydraDOM's hosted scrollers (`HydraRenderView.snapTarget`).
@MainActor
extension HydraRenderView: UIGestureRecognizerDelegate {
    /// The pinch starts even while the page scroll view's pan is tracking the first finger
    /// (`handlePinch` then cancels that pan).
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g === pinchRecognizer
    }
}

private final class HydraScrollSnapDelegate: NSObject, UIScrollViewDelegate {
    weak var owner: HydraRenderView?
    init(owner: HydraRenderView) { self.owner = owner }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        owner?.cancelPendingScrollerOffset(for: scrollView)
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard let owner, let id = owner.scrollerID(of: scrollView),
              let t = owner.snapTarget(scrollerID: id, scrollView: scrollView, velocity: velocity, target: targetContentOffset.pointee)
        else { return }
        scrollView.decelerationRate = .fast
        targetContentOffset.pointee = t
    }
}

#if !(canImport(UIKit) && !os(watchOS))
/// Builds without the page thread (the browser's Debug build has no `HYDRADOM_ENGINE_JUST`): `HydraPageThread.swift`'s hang
/// meter is not compiled there, so the view's main-work timing is a plain call.
enum HydraMainStall {
    enum MainWork { case apply, update, tiles, stamp, frame, land }
    @inline(__always) static func main<T>(_ w: MainWork, _ body: () throws -> T) rethrows -> T { try body() }
}
#endif

/// The `HYDRADOM_TEST_SCROLL` driver: moves a scroll view's offset by `speed` pt/s at the display's rate.
@MainActor
final class HydraTestScrollDriver: NSObject {
    private weak var scrollView: UIScrollView?
    private let speed: Double, seconds: Double
    private var rounds: Int
    private var link: CADisplayLink?
    private var start0: CFTimeInterval = 0, last: CFTimeInterval = 0, windowStart: CFTimeInterval = 0
    private var direction: Double = 1
    private var intervals: [Double] = []

    init(scrollView: UIScrollView, speed: Double, seconds: Double, rounds: Int) {
        self.scrollView = scrollView; self.speed = speed; self.seconds = seconds; self.rounds = max(1, rounds)
    }

    func start() {
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
        print("[HydraTestScroll] start \(speed) pt/s for \(seconds) s x\(rounds) (down and up)")
    }

    @objc private func tick(_ l: CADisplayLink) {
        guard let sv = scrollView else { l.invalidate(); return }
        let now = l.timestamp
        if start0 == 0 { start0 = now; last = now; windowStart = now; return }
        let dt = now - last
        intervals.append(dt * 1000)
        last = now
        var y = sv.contentOffset.y + direction * speed * dt
        let maxY = max(0, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom)
        y = min(max(-sv.adjustedContentInset.top, y), maxY)
        sv.contentOffset.y = y
        if now - windowStart >= 1 { report(now) }
        if now - start0 >= seconds {
            start0 = now
            if direction > 0 { direction = -1 } else {
                rounds -= 1; direction = 1
                if rounds <= 0 { report(now); l.invalidate(); link = nil; print("[HydraTestScroll] done") }
            }
        }
    }

    private func report(_ now: CFTimeInterval) {
        let a = intervals.sorted()
        guard !a.isEmpty else { return }
        let p = { (q: Double) in a[min(a.count - 1, Int(Double(a.count) * q))] }
        let target = 1000.0 / Double(UIScreen.main.maximumFramesPerSecond)
        print(String(format: "[HydraTestScroll] frames=%d interval p50=%.1f p90=%.1f max=%.1f ms over1.5x=%d (target %.1f)",
                     a.count, p(0.5), p(0.9), a.last ?? 0, a.filter { $0 > 1.5 * target }.count, target))
        fflush(stdout)
        intervals.removeAll(); windowStart = now
    }
}
