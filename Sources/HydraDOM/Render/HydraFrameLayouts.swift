#if canImport(UIKit)
import UIKit

// MARK: - HydraDOM: `<iframe>` documents
//
// HydraDOM painted nothing for an iframe (a self-drawn leaf with no content): a third-party widget's checkbox frame was
// an empty box. The UIKit renderer's `NestedDocumentView` styles and lays out a frame's document for the container's
// content box; this does the same for the display list. On main, at each host update, every nested browsing context
// under the page (frames of frames after their frame) gets a `HydraFrameInput`: its document styled with its own sheets
// and laid out with the content box as its viewport (cached per context generation, size and image stamps). The builder
// paints it into the content box (`HydraDisplayListBuilder.paintFrame`); the iframe's render token carries the input's
// token, so an incremental build never splices a layer whose frame changed. A frame's DOM changing (its realm's
// scripts, image natural sizes) calls `onChange`, and the host rebuilds. `HYDRADOM_FRAMES=0` = off (iframes paint
// empty, as before).

extension NestedFrameLayout {
    init(_ result: CSSLayoutEngine.LayoutResult, styles: [UUID: ResolvedStyle], viewport: CGSize, token: Int) {
        var snapshot = CSSOMViewGeometry.Snapshot()
        snapshot.rects = result.rects
        snapshot.visualRects = result.visualRects
        snapshot.inlinePaintBoxes = result.inlinePaintBoxes
        snapshot.fixedNodeIDs = result.fixedNodeIDs
        snapshot.styles = styles
        snapshot.viewport = viewport
        self.init(snapshot: snapshot, token: token)
    }
}

/// `HYDRADOM_JB_SCRIPT_FONTS_LEGACY=1` read here too (JustPageFonts is not in every target that has this file).
nonisolated enum JustFontsLegacyGate {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_JB_SCRIPT_FONTS_LEGACY"] == "1"
}

@MainActor
final class HydraFrameLayouts: NestedBrowsingContextObserver, NestedFrameLayoutSource {
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_FRAMES"] != "0"
    /// `HYDRADOM_FRAMES_DEBUG=1`: one `[HydraFrames]` line per context and pass (painted, or why not).
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_FRAMES_DEBUG"] == "1"

    /// A frame's document changed: the host recomputes the frames and rebuilds.
    var onChange: (() -> Void)?

    private struct Entry {
        let generation: Int
        let size: CGSize
        let stampEpoch: Int
        let animEpoch: Int
        /// Web font layout generation the frame was laid out with (a face that arrives or a script face added later
        /// lays it out again; `HYDRADOM_JB_SCRIPT_FONTS_LEGACY=1` = not compared).
        let fontGeneration: Int
        let input: HydraFrameInput
        let geometry: NestedFrameLayout
        /// Elements with a CSS animation: while one runs, the frame is styled again every frame (30 Hz).
        let animated: Set<UUID>
    }
    private var animEpochs: [UUID: Int] = [:]
    private var animTicks: Set<UUID> = []
    private var cache: [UUID: Entry] = [:]
    private let measurer = CoreTextMeasurer()
    private var stampEpoch = 0
    private var changeQueued = false

    init() {
        NestedBrowsingContextStore.shared.observeAll(self)
        if !HydraFrameGeometry.legacy { NestedBrowsingContextStore.shared.addLayoutSource(self) }
    }

    private var embedder = CSSViewport(width: 0, height: 0)

    /// A geometry read by the frame's script: the box the last pass gave the frame, laid out again when its
    /// document changed since. The next pass paints this same layout.
    func frameLayout(of ctx: NestedBrowsingContext) -> NestedFrameLayout? {
        guard let entry = cache[ctx.containerID] else {
            HydraFrameGeometry.log("read before the frame has a box: \(ctx.url.absoluteString.prefix(80))")
            return nil
        }
        return current(ctx, size: entry.size).geometry
    }

    /// The cached layout of the frame's document at `size`, or a new one.
    private func current(_ ctx: NestedBrowsingContext, size: CGSize) -> Entry {
        let animEpoch = animEpochs[ctx.containerID, default: 0]
        let previous = cache[ctx.containerID]
        if let e = previous, e.generation == ctx.generation, e.size == size, e.stampEpoch == stampEpoch,
           e.animEpoch == animEpoch, e.input.document == ctx.document,
           JustFontsLegacyGate.legacy || e.fontGeneration == WebFontRegistry.layoutGenerationNow { return e }
        let (input, geometry) = layout(ctx, size: size, embedder: embedder, animEpoch: animEpoch)
        let animated = Set(input.styles.compactMap { id, st in st.animations.contains { $0.name != "none" } ? id : nil })
        let entry = Entry(generation: ctx.generation, size: size, stampEpoch: stampEpoch,
                          animEpoch: animEpoch, fontGeneration: WebFontRegistry.layoutGenerationNow, input: input, geometry: geometry, animated: animated)
        cache[ctx.containerID] = entry
        if !HydraFrameGeometry.legacy, previous?.size != size || previous?.input.document != ctx.document {
            HydraFrameGeometry.log("viewport \(Int(size.width))x\(Int(size.height)) \(ctx.url.absoluteString.prefix(80))")
            NestedBrowsingContextStore.shared.notifyViewportChanged(ctx, size)
        }
        return entry
    }

    /// A new top-level document.
    func reset() {
        cache.removeAll()
        animEpochs.removeAll()
    }

    /// CSS animations in a frame: the main page's animation driver never restyles a frame's document, so the
    /// frame is styled again at the timeline's next wake while one of its own animations runs (≤ 30 Hz).
    private func scheduleAnimationTick(_ id: UUID, animated: Set<UUID>) {
        guard !animated.isEmpty, !animTicks.contains(id) else { return }
        let now = CSSAnimationTimeline.now()
        let wakeAt = CSSAnimationTimeline.shared.nextRestyleWake(now: now, nodeIDs: animated)
        if Self.debug {
            let rec = animated.filter { CSSAnimationTimeline.shared.hasRecords(for: $0) }.count
            print("[HydraFrames] animated=\(animated.count) withRecords=\(rec) wake=\(wakeAt.map { String(format: "%+.3f", $0 - now) } ?? "none")")
            if let e = cache[id] {
                for a in animated {
                    let st = e.input.styles[a]
                    print("[HydraFrames]   \(a.uuidString.prefix(6)) transform=\(st.map { String(describing: $0.transform).prefix(120) } ?? "-") display=\(st.map { "\($0.display)" } ?? "-") rect=\(e.input.rects[a].map { "\($0)" } ?? "-")")
                }
            }
        }
        guard let wake = wakeAt else { return }
        animTicks.insert(id)
        let delay = max(wake - now, 1.0 / 30.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.animTicks.remove(id)
            guard self.cache[id] != nil else { return }
            self.animEpochs[id, default: 0] += 1
            self.queueChange()
        }
    }

    /// The renderer stamped a natural size on an image of some document: a frame's relayout may follow.
    func noteImageStamp(_ node: HNode, mainDocument: HNode?) {
        guard !cache.isEmpty, let root = NestedBrowsingContextStore.documentRoot(of: node), root != mainDocument else { return }
        stampEpoch += 1
        queueChange()
    }

    /// Frames are laid out (an image stamp then needs its document root, `noteImageStamp(root:)`).
    var hasFrames: Bool { !cache.isEmpty }

    /// `noteImageStamp` with the image's document root found where the tree lives (HydraRenderView's tree-thread stamps).
    func noteImageStamp(root: HNode, mainDocument: HNode?) {
        guard !cache.isEmpty, root != mainDocument else { return }
        stampEpoch += 1
        queueChange()
    }

    func nestedBrowsingContextDidChange(_ context: NestedBrowsingContext) { queueChange() }

    private func queueChange() {
        guard !changeQueued else { return }
        changeQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.changeQueued = false
            self.onChange?()
        }
    }

    /// Every frame under `document` that has a box, laid out for its content box.
    func frames(document: HNode, styles: [UUID: ResolvedStyle], rects: [UUID: CGRect],
                viewport: CSSViewport) -> [UUID: HydraFrameInput] {
        guard Self.enabled else { return [:] }
        let store = NestedBrowsingContextStore.shared
        guard store.hasContexts else { return [:] }
        embedder = viewport
        var out: [UUID: HydraFrameInput] = [:]
        // The styles and rects each document's containers are laid out with.
        var layouts: [HNodeKey: ([UUID: ResolvedStyle], [UUID: CGRect])] = [document.hkey: (styles, rects)]
        var live: Set<UUID> = []
        let contexts = store.contextsInTreeOrder(from: document)
        if Self.debug { print("[HydraFrames] pass: \(contexts.count) contexts") }
        for ctx in contexts {
            func skip(_ why: String) { if Self.debug { print("[HydraFrames] skip \(ctx.url.absoluteString.prefix(70)): \(why)") } }
            guard let container = ctx.container else { skip("no container"); continue }
            guard let root = NestedBrowsingContextStore.documentRoot(of: container) else { skip("container not in a document"); continue }
            guard let (s, r) = layouts[root.hkey] else { skip("embedder document not laid out"); continue }
            guard let style = s[container.id] else { skip("no style"); continue }
            guard let rect = r[container.id] else { skip("no box"); continue }
            guard style.display != .none else { skip("display none"); continue }
            let content = HydraDisplayListBuilder.box(rect, style, .contentBox)
            let size = CGSize(width: max(0, content.width.rounded()), height: max(0, content.height.rounded()))
            guard style.visibility == .visible, size.width >= 1, size.height >= 1 else {
                // An empty box paints nothing, but its document is still laid out at that viewport (Safari): an embed
                // made 0 px tall measures its content and asks its embedder for a height (X's tweet frame).
                if !HydraFrameGeometry.legacy, size.width >= 1 || size.height >= 1 {
                    live.insert(ctx.containerID)
                    let entry = current(ctx, size: size)
                    layouts[ctx.document.hkey] = (entry.input.styles, entry.input.rects)
                    skip("hidden or empty content box \(size): laid out for geometry, not painted")
                } else {
                    skip("hidden or empty content box \(size)")
                }
                continue
            }
            if Self.debug { print("[HydraFrames] paint \(ctx.url.absoluteString.prefix(70)) at \(content) gen=\(ctx.generation)") }
            live.insert(ctx.containerID)
            let entry = current(ctx, size: size)
            let input = entry.input
            scheduleAnimationTick(ctx.containerID, animated: entry.animated)
            out[ctx.containerID] = input
            layouts[ctx.document.hkey] = (input.styles, input.rects)
        }
        for id in cache.keys where !live.contains(id) { cache[id] = nil }
        return out
    }

    /// `NestedDocumentView.render`'s style → layout of the frame's document at `size`.
    private func layout(_ ctx: NestedBrowsingContext, size: CGSize, embedder: CSSViewport, animEpoch: Int) -> (HydraFrameInput, NestedFrameLayout) {
        let document = ctx.document
        let viewport = CSSViewport(
            width: Double(size.width), height: Double(size.height),
            colorScheme: embedder.colorScheme,
            prefersReducedMotion: embedder.prefersReducedMotion,
            devicePixelRatio: embedder.devicePixelRatio
        )
        let styleMap = StyleResolver(stylesheets: ctx.orderedStyleSheets(), viewport: viewport).resolveAll(root: document)
        let result = CSSLayoutEngine.computeLayoutSynchronously(
            root: document, styleMap: styleMap, viewport: viewport, textMeasurer: measurer,
            quirksMode: document.quirksMode == .quirks,
            limitedQuirksMode: document.quirksMode == .limitedQuirks,
            threadName: "CSSLayoutEngine.hydraFrame"
        )
        var h = Hasher()
        h.combine(document.hkey)
        h.combine(ctx.generation)
        h.combine(size.width)
        h.combine(size.height)
        h.combine(stampEpoch)
        h.combine(animEpoch)
        let token = h.finalize()
        let input = HydraFrameInput(document: document, styles: styleMap, rects: result.rects, hints: RendererLayoutHints(result),
                                    viewport: viewport, baseURL: ctx.baseURL, token: token)
        return (input, NestedFrameLayout(result, styles: styleMap, viewport: size, token: token))
    }
}
#endif
