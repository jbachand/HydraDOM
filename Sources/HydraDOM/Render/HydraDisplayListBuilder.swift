#if canImport(UIKit)
import UIKit
import CoreText
import SwiftUI

// MARK: - HydraDOM v2 display-list builder (phase 1, 2026-09-30)
//
// A read-only walk of exactly what the UIKit renderer consumes — the layout's
// border boxes (`LayoutResult.rects`), its hints (`inlinePaintBoxes`,
// `fragmentRects`, `runFrames`, `fixedNodeIDs`, `collapsedBorders`), the
// resolved styles — producing a flat `HydraDisplayList` (see `DISPLAY_LIST.md`).
// Geometry and paint rules are the renderer's own helpers, called, not copied:
// text is shaped by `InlineTextPainter.makeRunView` (the very lines and
// decoration geometry `InlineTextRunView` would draw), background tiling by
// `CSSBackgroundTiling`, gradients by `CSSGradientRamp`/`CSSGradientRenderer`,
// borders by `CSSBorderSpec`/`CSSBorderPainter`, radii by
// `CSSBorderRadius.used(in:)`, shadows by `CSSPaint`'s rules, transforms by
// `CSSTransformGeometry`, run grouping by `groupChildren`, stacking by
// `CSSStackingContext.createsStackingContext`.
//
// Paint order is CSS 2.2 Appendix E, resolved here once: a *layer* is a
// positioned box or a stacking context; a stacking context paints its own
// background, its negative-z layers, its normal flow (block backgrounds →
// floats → inline content, atomics painted whole), outlines, then its z ≥ 0
// layers (z-auto positioned boxes in tree order with z 0). Overflow clips are
// applied per painted item through the containing-block chain (an abspos box
// escapes a clipping ancestor below its containing block, CSS 2.2 §11.1.1),
// so clipping works across the phases. `position: fixed` layers are marked
// `fixed` and keep their viewport rects.
//
// Everything is iterative (explicit task / walk stacks).
//
// Phase 3 (2026-10-01): the builder runs **off the main thread** on the
// committed snapshot (`HydraBuildWorker`, one build thread, latest input wins):
// styles / rects / hints are immutable values, the DOM is read through its
// reader-safe accessors (one writer + concurrent readers, engine 6cd832a) and
// never written — the few writes paint used to do (`__currentsrc`) and the
// main-actor stores it used to read (canvas bitmaps) are returned in the
// output and applied on main. Text comes from `InlineTextPainter.makeRun`
// (the view-free half of `makeRunView`). Images that are not decoded yet get a
// placeholder command plus a patch the host applies in place when the bitmap
// lands (no rebuild). Incremental: a layer (stacking context / positioned
// box) whose subtree did not change since the previous build is spliced in
// from it (`HydraBuildSession`).

/// One image the list needs that is not decoded yet: the view loads it
/// (`ImagePaintTracker`) and rebuilds the list when it lands.
struct HydraImageRequest {
    let source: RenderImagePipeline.Source
    var url: URL { source.url }
    let targetSize: CGSize?
    let density: Double
    /// An `<img>` (or image `<input>` / `<embed>` / `<object>` / generated
    /// image): its natural size is stamped for layout when the load settles.
    @HWeakRef var node: HNode?
    /// The node's key without a tree read (`HWeakRef.unverifiedKey`).
    var nodeKeyUnverified: HNodeKey? { _node.unverifiedKey }
    /// Presence marks an `<img loading=lazy>`. This untransformed box is a fallback
    /// when the display list lacks a painted placement.
    var lazyRect: CGRect? = nil
    /// The element's border box (document coordinates) when known: the host loads nearest first.
    var rect: CGRect? = nil
}

/// One `<iframe>`'s document as laid out for its container's content box.
nonisolated struct HydraFrameInput {
    let document: HNode
    let styles: [UUID: ResolvedStyle]
    let rects: [UUID: CGRect]
    let hints: RendererLayoutHints
    let viewport: CSSViewport
    let baseURL: URL?
    /// Changes whenever the frame's document, styles, layout or size do (the iframe's render token).
    let token: Int
}

/// Main's tap snapshot (2026-12-24): what a tap, a touch's `touch-action`, `elementsFromPoint` and a link's base URL
/// read, taken by the build worker beside each list (one read batch over the hit regions' nodes and their ancestors),
/// so main resolves them from dictionaries instead of the tree. On Just's tree every main read was a lock acquire
/// that could wait out the page thread's layout read batch (hundreds of ms). The snapshot is as old as the shown list,
/// which is what the taps hit anyway. `HYDRADOM_TAP_SNAPSHOT_LEGACY=1` = main walks the tree (old);
/// `HYDRADOM_TAP_SNAPSHOT_DEBUG=1` prints its size and time per build.
nonisolated struct HydraTapSnapshot {
    struct Entry {
        let parent: HNode?
        let flatParent: HNode?
        let isElement: Bool
        let isDocument: Bool
        let isPseudo: Bool
    }
    private(set) var entries: [UUID: Entry] = [:]
    /// Text controls the native editor can take (`HydraTextEditor.canEdit`).
    private(set) var editable: Set<UUID> = []
    /// Elements `TapActionability.elementIsActionable` accepts (stream-page tap haptics, HydraTapHaptics.swift).
    private(set) var actionable: Set<UUID> = []
    /// A document's first element child (`elementsFromPoint`'s fallback).
    private(set) var firstElement: [UUID: HNode] = [:]
    /// The document's base URL (`<base href>`), for links.
    let documentBaseURL: URL?

    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_TAP_SNAPSHOT_LEGACY"] == "1"
        HydraConsole.banner(on, on ? "[HydraTap] taps read the tree on main (HYDRADOM_TAP_SNAPSHOT_LEGACY=1)"
                 : "[HydraTap] taps read the build's tap snapshot")
        return on
    }()
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_TAP_SNAPSHOT_DEBUG"] == "1"

    static func make(nodes: some Collection<HNode>, document: HNode, baseURL: URL?) -> HydraTapSnapshot {
        let t0 = CFAbsoluteTimeGetCurrent()
        var snap = HydraTapSnapshot(documentBaseURL: baseURL)
        document.withReadBatch {
            var work = Array(nodes)
            while let n = work.popLast() {
                let id = n.id
                guard snap.entries[id] == nil else { continue }
                let type = n.nodeType
                let tag = n.tagName
                let parent = n.parent, flat = n.flatTreeParent
                snap.entries[id] = Entry(parent: parent, flatParent: flat, isElement: type == .element,
                                         isDocument: type == .document, isPseudo: tag == PseudoElementStore.tagName)
                if type == .element, let t = tag?.lowercased(), t == "input" || t == "textarea",
                   TextEntryControl.isTextEntryControl(n) {
                    snap.editable.insert(id)
                }
                if type == .element, let t = tag?.lowercased(), TapActionability.elementIsActionable(n, tag: t) {
                    snap.actionable.insert(id)
                }
                if type == .document, let first = n.flatTreeChildren.first(where: { $0.nodeType == .element }) {
                    snap.firstElement[id] = first
                }
                if let parent { work.append(parent) }
                if let flat, flat != parent { work.append(flat) }
            }
        }
        if debug {
            print(String(format: "[HydraTap] snapshot %d nodes (%d hit) %.1f ms", snap.entries.count, nodes.count,
                         (CFAbsoluteTimeGetCurrent() - t0) * 1000))
        }
        return snap
    }

    func entry(_ n: HNode) -> Entry? { entries[n.id] }
}

nonisolated final class HydraDisplayListBuilder {
    /// `HYDRADOM_EMPTY_CLIP_PATH_LEGACY=1`: a clip-path shape with no area emits its (empty) path (old: painted unclipped).
    nonisolated static let emptyClipPathLegacy = ProcessInfo.processInfo.environment["HYDRADOM_EMPTY_CLIP_PATH_LEGACY"] == "1"

    struct Input {
        let document: HNode
        let styles: [UUID: ResolvedStyle]
        let rects: [UUID: CGRect]
        let hints: RendererLayoutHints
        let viewport: CSSViewport
        let baseURL: URL?
        var generation: Int
        /// Images the host view loaded and keeps (`url|WxH` keys, as `imageKey`):
        /// the pipeline's memory cache is byte-budgeted and may have evicted them.
        var retainedImages: [String: RenderImagePipeline.LoadedImage] = [:]
        /// Device scale (decoration snapping); read on main by the host.
        var scale: CGFloat = 3
        /// Per-node render tokens of the VDOM snapshot (DOM-level changes: text,
        /// attributes, child lists) — compared with the previous build's.
        var renderTokens: [UUID: Int] = [:]
        /// The page's build state (persistent font / image tables, the previous
        /// build's layer ranges for incremental builds). nil = a standalone build.
        var session: HydraBuildSession?
        /// Walk everything (no layer reuse) — the epoch re-run, `HYDRADOM_VERIFY`.
        var forceFull = false
        /// Apple Watch first paint: inline runs whose frame lies outside this rect (document coordinates) are not
        /// shaped — the first screens paint sooner and the full list follows. nil = everything (the phone never sets
        /// it).
        var cull: CGRect? = nil
        /// Image table ids whose bitmaps the host released because they are far from the
        /// viewport (`HydraRenderView` "Far images"): no bitmap in the list, no load request; their
        /// draws keep the known natural size, so the host can put the bitmap back in place.
        var farImageIDs: Set<Int> = []
        /// `<iframe>` documents painted into their containers' content boxes, by container id (`HydraFrameLayouts`
        /// makes them on main).
        var frames: [UUID: HydraFrameInput] = [:]
    }

    /// The key of an image request, including fetch policy and raster size.
    static func imageKey(_ source: RenderImagePipeline.Source, _ target: CGSize?) -> String {
        "\(source.cacheID)|\(target.map { "\(Int($0.width.rounded()))x\(Int($0.height.rounded()))" } ?? "")"
    }

    struct Output {
        var list: HydraDisplayList
        let resources: HydraResources
        /// Node id string → DOM node, for hit regions (taps).
        let nodes: [String: HNode]
        let pendingImages: [HydraImageRequest]
        /// `<img>`-like nodes whose image was already decoded at build time (their
        /// natural size must be stamped, as the UIKit renderer does on a cache hit).
        let decodedImageNodes: [(node: HNode, loaded: RenderImagePipeline.LoadedImage, density: Double, source: RenderImagePipeline.Source)]
        let buildMs: Double
        let canvasColor: UIColor
        /// DOM writes paint owes the page (`<img>.__currentsrc`): applied on main.
        let attributeWrites: [(node: HNode, name: String, value: String)]
        /// `<canvas>` draws whose bitmap lives in a main-actor store: filled on main.
        let canvasPatches: [HydraCanvasPatch]
        /// Draws of images not decoded at build time, by image key: the host fills
        /// the placeholder command when the bitmap lands.
        let imagePatches: [String: [HydraImagePatch]]
        /// Images whose landing needs a rebuild (a `border-image` source is rasterised).
        var rebuildImageKeys: Set<String> = []
        /// Image key (`imageKey`) → image table id (the session's table; far-image release).
        var imageIDs: [String: Int] = [:]
        var imageSources: [Int: RenderImagePipeline.Source] = [:]
        /// Incremental build stats (`[Hydra] build … reused=`).
        var stats: HydraBuildStats
        /// What main's taps, touches and links read instead of the tree (`HydraTapSnapshot`; nil = legacy).
        var tap: HydraTapSnapshot? = nil
        /// Text nodes of the glyph runs' `HydraGlyphText` (text selection), by id string.
        var textNodes: [String: HNode] = [:]
        /// The page's accessibility snapshot (HydraAccessibility.swift), only while assistive technology asked.
        var accessibility: HydraAccessibilitySnapshot? = nil
    }

    // MARK: Inputs

    private let input: Input
    private let styleMap: BoxedStyleMap
    private let rects: [UUID: CGRect]
    private let hints: RendererLayoutHints
    private let viewport: CSSViewport
    private let baseURL: URL?
    private var resourceBaseURL: URL?
    private let scale: CGFloat

    // MARK: Output state

    private var commands: [HydraCommand] = []
    private var fonts: [HydraFontFace] = []
    private var fontIDs: [String: Int] = [:]
    private var images: [HydraImageEntry] = []
    private var imageIDs: [String: Int] = [:]
    private var imageSources: [Int: RenderImagePipeline.Source] = [:]
    private let resources: HydraResources
    private var nodesByID: [String: HNode] = [:]
    private var textNodesByID: [String: HNode] = [:]
    private var pendingImages: [HydraImageRequest] = []
    private var pendingImageKeys: Set<String> = []
    private var decodedImageNodes: [(node: HNode, loaded: RenderImagePipeline.LoadedImage, density: Double, source: RenderImagePipeline.Source)] = []
    private var attributeWrites: [(node: HNode, name: String, value: String)] = []
    private var canvasPatches: [HydraCanvasPatch] = []
    private var imagePatches: [String: [HydraImagePatch]] = [:]
    /// Images whose landing needs a (incremental) rebuild, not an in-place patch.
    private var rebuildImageKeys: Set<String> = []
    private var stats = HydraBuildStats()
    /// Open effect layers: true = `fixed` or sticky to the viewport (watch rendering fix). Their text is shaped
    /// whatever `Input.cull` says — they paint over every scroll position.
    private var viewportLayerStack: [Bool] = []
    /// Document-wide id index for SVG `url(#id)` / `<use>` misses (`HydraSVGPaintParity`), built on first miss.
    private var documentSVGIDs: [String: HNode]?
    private var viewportLayerDepth = 0

    // Incremental builds (`HydraBuildSession`).
    private let session: HydraBuildSession?
    /// Nodes whose paint inputs changed since the previous build (nil = reuse nothing).
    private var changed: Set<UUID>?
    /// The layer ranges of this build (the next build's splice sources).
    private var ranges: [UUID: HydraBuildSession.LayerRange] = [:]
    /// Open layers: where their commands start, the nodes read outside their subtree.
    private struct LayerRecord {
        let node: HNode
        let start: Int
        var extraNodes: [UUID] = []
        var pendingImages: [HydraBuildSession.PendingImage] = []
        /// Node ids of nested layers (spliced or built), transitively.
        var nested: [UUID] = []
        var effects = HydraBuildEffects()
    }

    // Host effects, recorded on the open layer too (re-reported when it is spliced).
    private func requestImage(_ r: HydraImageRequest) {
        ImageTrace.mark(r.url.absoluteString, "request")
        pendingImages.append(r)
        if session != nil, !layerRecords.isEmpty { layerRecords[layerRecords.count - 1].effects.requests.append(r) }
    }
    private func noteDecoded(_ node: HNode, _ loaded: RenderImagePipeline.LoadedImage, _ density: Double,
                             _ source: RenderImagePipeline.Source) {
        decodedImageNodes.append((node, loaded, density, source))
        if session != nil, !layerRecords.isEmpty {
            layerRecords[layerRecords.count - 1].effects.decoded.append((node, loaded, density, source))
        }
    }
    private func noteWrite(_ node: HNode, _ name: String, _ value: String) {
        attributeWrites.append((node, name, value))
        if session != nil, !layerRecords.isEmpty { layerRecords[layerRecords.count - 1].effects.writes.append((node, name, value)) }
    }
    private var layerRecords: [LayerRecord] = []

    /// A node read outside the open layer's subtree (its range depends on it).
    private func touch(_ id: UUID?) {
        guard let id, session != nil, !layerRecords.isEmpty else { return }
        layerRecords[layerRecords.count - 1].extraNodes.append(id)
    }

    /// Every node of `node`'s box subtree (flat tree + generated boxes + markers).
    private func subtreeIDs(_ node: HNode) -> [UUID] {
        var out: [UUID] = []
        var stack: [HNode] = [node]
        let store = PseudoElementStore.shared
        let memo = !Self.subtreeMemoLegacy
        while let n = stack.popLast() {
            // A nested layer closed earlier in this build already listed its subtree (same tree, same walk).
            if memo, n != node, let done = closedSubtrees[n.id] { out.append(contentsOf: done); continue }
            out.append(n.id)
            if n.nodeType == .element, let m = store.marker(of: n.id) { out.append(m.node.id) }
            stack.append(contentsOf: store.flowChildren(of: n))
        }
        if memo { closedSubtrees[node.id] = out }
        return out
    }
    /// `subtreeIDs` of the layers closed so far in this build (inner layers close before the layers around them).
    private var closedSubtrees: [UUID: [UUID]] = [:]
    /// `HYDRADOM_SUBTREE_MEMO_LEGACY=1`: every layer close walks its whole subtree again (nested layers re-walked).
    static let subtreeMemoLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SUBTREE_MEMO_LEGACY"] == "1"
        if on { print("[Hydra] layer subtree ids: legacy re-walk per layer (HYDRADOM_SUBTREE_MEMO_LEGACY=1)") }
        return on
    }()

    /// Copies `node`'s range from the previous build when nothing it depends on changed.
    private func spliceLayer(_ node: HNode) -> Bool {
        guard let changed, let session, let prev = session.previous, let r = prev.ranges[node.id] else { return false }
        for id in r.nodeIDs where changed.contains(id) { return false }
        for p in r.pendingImages where imageAvailable(p) { return false }
        let base = commands.count
        let delta = base - r.start
        commands.append(contentsOf: prev.commands[r.start..<r.end])
        for c in prev.commands[r.start..<r.end] {
            if case .hitRegion(let h) = c, let n = prev.nodes[h.nodeID] { nodesByID[h.nodeID] = n }
            if case .video(let v) = c, let n = prev.nodes[v.nodeID] { nodesByID[v.nodeID] = n }   // host's video overlays
            if case .glyphRun(let g) = c, let t = g.text, let n = prev.textNodes[t.node] { textNodesByID[t.node] = n }
        }
        for (key, list) in prev.imagePatchesByKey(in: r.start..<r.end) {
            for var p in list { p.commandIndex += delta; imagePatches[key, default: []].append(p) }
        }
        for var p in prev.canvasPatches where p.commandIndex >= r.start && p.commandIndex < r.end {
            p.commandIndex += delta
            canvasPatches.append(p)
        }
        var moved = r
        moved.start = base
        moved.end = commands.count
        ranges[node.id] = moved
        for nid in r.nested {
            guard var nr = prev.ranges[nid] else { continue }
            nr.start += delta
            nr.end += delta
            ranges[nid] = nr
        }
        // Re-report what building it asked of the host (idempotent there).
        pendingImages += r.effects.requests
        decodedImageNodes += r.effects.decoded
        attributeWrites += r.effects.writes
        if !layerRecords.isEmpty {
            let k = layerRecords.count - 1
            layerRecords[k].extraNodes += r.extraNodeIDs
            layerRecords[k].pendingImages += r.pendingImages
            layerRecords[k].nested += [node.id] + r.nested
            layerRecords[k].effects.append(r.effects)
        }
        stats.layersReused += 1
        stats.commandsReused += r.end - r.start
        return true
    }

    /// Ends `node`'s range (built this time): what the next build may splice.
    private func closeLayerRecord(_ node: HNode) {
        guard let rec = layerRecords.last, rec.node == node else { return }
        layerRecords.removeLast()
        guard session != nil else { return }
        ranges[node.id] = HydraBuildSession.LayerRange(
            start: rec.start, end: commands.count, nodeIDs: subtreeIDs(node) + rec.extraNodes,
            extraNodeIDs: rec.extraNodes, pendingImages: rec.pendingImages, nested: rec.nested, effects: rec.effects)
        if !layerRecords.isEmpty {
            let k = layerRecords.count - 1
            layerRecords[k].extraNodes += rec.extraNodes
            layerRecords[k].pendingImages += rec.pendingImages
            layerRecords[k].nested += [node.id] + rec.nested
            layerRecords[k].effects.append(rec.effects)
        }
    }

    private func imageAvailable(_ p: HydraBuildSession.PendingImage) -> Bool {
        input.retainedImages[Self.imageKey(p.source, p.target)] != nil
            || RenderImagePipeline.cached(source: p.source, targetSize: p.target) != nil
    }

    /// The element whose background colour was propagated to the canvas
    /// (CSS 2.2 §14.2; it does not paint it again).
    private var canvasBackgroundOwner: UUID?
    private var canvasColor: UIColor = .white

    /// Caches.
    private var cbCache: [UUID: HNode?] = [:]
    private var hrefCache: [UUID: (href: String?, owner: UUID?)] = [:]

    init(_ input: Input) {
        self.resources = HydraResources()
        self.input = input
        self.styleMap = BoxedStyleMap(lazy: input.styles)
        self.rects = input.rects
        self.hints = input.hints
        self.viewport = input.viewport
        self.baseURL = input.baseURL
        self.resourceBaseURL = input.baseURL.map { DocumentBaseURL.of(input.document, fallback: $0) }
        self.scale = max(1, input.scale)
        self.session = input.session
        if let session {
            fonts = session.fonts
            fontIDs = session.fontIDs
            images = session.images
            imageIDs = session.imageIDs
            imageSources = session.imageSources
            resources.fonts = session.fontRefs
            resources.images = session.imageRefs
            for id in input.farImageIDs where id < images.count {
                resources.images[id] = nil
                images[id].decoded = false
            }
        }
    }

    /// A frame's document, built into `parent`'s tables (fonts, images, resources): its commands
    /// reference the parent list's ids.
    private init(frame input: Input, parent: HydraDisplayListBuilder) {
        self.resources = parent.resources
        self.input = input
        self.styleMap = BoxedStyleMap(lazy: input.styles)
        self.rects = input.rects
        self.hints = input.hints
        self.viewport = input.viewport
        self.baseURL = input.baseURL
        self.resourceBaseURL = input.baseURL.map { DocumentBaseURL.of(input.document, fallback: $0) }
        self.scale = max(1, input.scale)
        self.session = nil
        fonts = parent.fonts
        fontIDs = parent.fontIDs
        images = parent.images
        imageIDs = parent.imageIDs
        imageSources = parent.imageSources
    }

    // MARK: - Nested documents (`<iframe>`)

    /// HTML §15.4.1: the frame's document is painted into the container's content box — clipped to
    /// it, its canvas transparent unless its root / body has a background (the UIKit renderer's
    /// `NestedDocumentView` rule), its `fixed` / `sticky` boxes relative to the frame's viewport (the
    /// frame does not scroll here). Hit regions keep the frame's nodes, so taps reach the frame's realm.
    private func paintFrame(_ node: HNode, content: CGRect) {
        guard let f = input.frames[node.id], content.width >= 1, content.height >= 1 else { return }
        var sub = Input(document: f.document, styles: f.styles, rects: f.rects, hints: f.hints, viewport: f.viewport,
                        baseURL: f.baseURL, generation: input.generation)
        sub.retainedImages = input.retainedImages
        sub.scale = input.scale
        sub.farImageIDs = input.farImageIDs
        var others = input.frames
        others[node.id] = nil
        sub.frames = others
        let child = HydraDisplayListBuilder(frame: sub, parent: self)
        let out = child.build()
        if HydraBuildSession.debugChanges {
            print(String(format: "[Hydra] frame build %.1f ms cmds=%d text=%.1f ms", out.buildMs, out.list.commands.count,
                         out.stats.textMs))
        }
        fonts = child.fonts
        fontIDs = child.fontIDs
        images = child.images
        imageIDs = child.imageIDs
        imageSources = child.imageSources
        let clip = HydraRoundedRect(rect: HydraRect(content), radii: nil)
        commands.append(.beginLayer(HydraLayer(nodeID: node.id.uuidString, bounds: clip, clip: .rect(HydraRect(content)))))
        if child.canvasBackgroundOwner != nil {
            commands.append(.fillRect(rect: HydraRect(content), color: HydraColor(child.canvasColor), radii: nil))
        }
        var shift = HydraTransform.identity
        shift.m[12] = Float(content.minX)
        shift.m[13] = Float(content.minY)
        commands.append(.beginLayer(HydraLayer(nodeID: nil, transform: shift)))
        let base = commands.count
        for c in out.list.commands {
            if case .beginLayer(var l) = c, l.fixed == true || l.sticky != nil {
                l.fixed = nil
                l.sticky = nil
                commands.append(.beginLayer(l))
            } else {
                commands.append(c)
            }
        }
        commands.append(.endLayer)
        commands.append(.endLayer)
        for (k, v) in out.nodes { nodesByID[k] = v }
        for (k, v) in out.textNodes { textNodesByID[k] = v }
        for r in out.pendingImages { requestImage(r) }
        for d in out.decodedImageNodes { noteDecoded(d.node, d.loaded, d.density, d.source) }
        for w in out.attributeWrites { noteWrite(w.node, w.name, w.value) }
        for var p in out.canvasPatches { p.commandIndex += base; canvasPatches.append(p) }
        for (key, list) in out.imagePatches {
            for var p in list { p.commandIndex += base; imagePatches[key, default: []].append(p) }
        }
        rebuildImageKeys.formUnion(out.rebuildImageKeys)
        stats.textMs += out.stats.textMs
        stats.textRuns += out.stats.textRuns
    }

    // MARK: - Entry point

    func build() -> Output {
        let start = CFAbsoluteTimeGetCurrent()
        computeCanvasBackground()
        let fontGeneration = WebFontRegistry.shared.layoutGeneration
        if let session, let prev = session.previous, HydraBuildSession.incrementalEnabled, !input.forceFull,
           prev.canvasOwner == canvasBackgroundOwner {
            let t0 = CFAbsoluteTimeGetCurrent()
            changed = HydraBuildSession.changeSet(prev: prev, input: input, fontGeneration: fontGeneration)
            stats.diffMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            stats.changedNodes = changed?.count ?? -1
            stats.full = changed == nil
        }
        let root = input.document.flatTreeChildren.first { $0.nodeType == .element }
        if let root {
            run(root: root)
        }
        if let session {
            session.fonts = fonts
            session.fontIDs = fontIDs
            session.images = images
            session.imageIDs = imageIDs
            session.imageSources = imageSources
            session.fontRefs = resources.fonts
            session.imageRefs = resources.images
            session.previous = HydraBuildSession.Previous(
                styles: input.styles, rects: input.rects, hints: input.hints, tokens: input.renderTokens,
                viewport: input.viewport, scale: input.scale, baseURL: input.baseURL, fontGeneration: fontGeneration,
                canvasOwner: canvasBackgroundOwner, commands: commands, ranges: ranges, nodes: nodesByID,
                imagePatches: imagePatches, canvasPatches: canvasPatches,
                frameNodes: input.frames.mapValues { Set($0.styles.keys) }, textNodes: textNodesByID)
        }
        var list = HydraDisplayList()
        list.generation = input.generation
        list.viewport = HydraSize(w: Float(viewport.width), h: Float(viewport.height))
        list.documentSize = HydraSize(documentSize())
        list.canvasColor = HydraColor(canvasColor)
        list.fonts = fonts
        list.images = images
        list.commands = commands
        list.url = baseURL?.absoluteString
        let tap = HydraTapSnapshot.legacy ? nil
            : HydraTapSnapshot.make(nodes: Array(nodesByID.values) + pendingImages.compactMap { $0.node },
                                    document: input.document, baseURL: resourceBaseURL)
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
        var output = Output(list: list, resources: resources, nodes: nodesByID, pendingImages: pendingImages,
                      decodedImageNodes: decodedImageNodes, buildMs: ms, canvasColor: canvasColor,
                      attributeWrites: attributeWrites, canvasPatches: canvasPatches, imagePatches: imagePatches,
                      rebuildImageKeys: rebuildImageKeys, imageIDs: imageIDs, imageSources: imageSources, stats: stats,
                      tap: tap)
        output.textNodes = textNodesByID
        output.accessibility = HydraAccessibilitySnapshot.makeIfWanted(
            document: input.document, styles: input.styles, rects: input.rects, hints: input.hints,
            tokens: input.renderTokens, session: input.session)
        return output
    }

    /// The scrollable document size: the union of every non-fixed box (at least
    /// the viewport).
    private func documentSize() -> CGSize {
        let w = CGFloat(viewport.width)   // horizontal overflow is clipped by the host
        var h = CGFloat(viewport.height)
        for (id, r) in rects where !hints.fixedNodeIDs.contains(id) {
            guard r.maxY.isFinite, r.maxX.isFinite, r.maxY < 2_000_000 else { continue }
            if r.maxY > h { h = r.maxY }
        }
        return CGSize(width: w, height: ceil(h))
    }

    // MARK: - Canvas (Backgrounds 3 §2.11.2, CSS 2.2 §14.2, Color Adjust §2.2)

    /// `UIKitRenderView.applyCanvasBackground`'s rule: `<html>`'s opaque
    /// background colour, else `<body>`'s, over the used colour scheme's base.
    private func computeCanvasBackground() {
        var htmlNode: HNode?, bodyNode: HNode?
        var metaLight = false, metaDark = false
        var stack: [HNode] = [input.document]
        var seen = 0
        while let node = stack.popLast(), seen < 256 {
            seen += 1
            if node.nodeType == .element, let tag = node.tagName?.lowercased() {
                switch tag {
                case "html": htmlNode = node
                case "body":
                    if bodyNode == nil { bodyNode = node }
                    continue
                case "meta":
                    if node.attributes["name"]?.lowercased() == "color-scheme",
                       let content = node.attributes["content"]?.lowercased() {
                        let tokens = content.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\t" }).map(String.init)
                        if !tokens.contains("normal") {
                            if tokens.contains("light") { metaLight = true }
                            if tokens.contains("dark") { metaDark = true }
                        }
                    }
                    continue
                case "head": break
                default: continue
                }
            }
            for child in node.flatTreeChildren.reversed() where child.nodeType == .element { stack.append(child) }
        }
        let htmlStyle = htmlNode.flatMap { styleMap[$0.id]?.style }
        let bodyStyle = bodyNode.flatMap { styleMap[$0.id]?.style }
        let light = metaLight || (htmlStyle?.colorSchemeSupportsLight ?? false) || (bodyStyle?.colorSchemeSupportsLight ?? false)
        let dark = metaDark || (htmlStyle?.colorSchemeSupportsDark ?? false) || (bodyStyle?.colorSchemeSupportsDark ?? false)
        let useDark = (dark && light) ? viewport.colorScheme == .dark : dark
        func opaque(_ c: Color?) -> UIColor? {
            guard let c else { return nil }
            let ui = UIColor(c)
            return ui.cgColor.alpha > 0.001 ? ui : nil
        }
        var declared = opaque(htmlStyle?.backgroundColor)
        if declared != nil {
            canvasBackgroundOwner = htmlNode?.id
        } else {
            declared = opaque(bodyStyle?.backgroundColor)
            if declared != nil { canvasBackgroundOwner = bodyNode?.id }
        }
        let base: UIColor = useDark ? .black : .white
        canvasColor = declared.map { RenderRules.flatten($0, over: base) } ?? base
    }

    // MARK: - Tasks (Appendix E, iteratively)

    private enum Task {
        /// Paint a layer (stacking context or positioned box) listed in the
        /// current scope.
        case layer(HNode)
        /// End of a layer: pop its clip scope, close its effect layer.
        case endLayer(node: HNode, hasEffects: Bool)
        /// Paint `root`'s normal flow (phases a–d) in the current scope.
        case flow(HNode)
        /// A box painted atomically: decorations, replaced content, its flow.
        case atomic(HNode)
        /// One block-level box's own decorations (phase a).
        case blockBox(HNode)
        /// One inline run of `owner` (phase c).
        case inlineRun(owner: HNode, nodes: [HNode])
        /// Outlines of the boxes painted by one flow (phase d).
        case outlines([HNode])
    }

    private var tasks: [Task] = []
    /// The root element of each open clip scope (a layer).
    private var scopeRoots: [HNode] = []

    private func push(_ list: [Task]) {
        for t in list.reversed() { tasks.append(t) }
    }

    private func run(root: HNode) {
        scopes = [ClipScope()]
        scopeRoots = []
        tasks = [.layer(root)]
        var guardCount = 0
        let profile = HydraBuildSession.debugChanges
        while let task = tasks.popLast() {
            guardCount += 1
            if guardCount > 2_000_000 { break }
            let t0 = profile ? CFAbsoluteTimeGetCurrent() : 0
            defer {
                if profile {
                    let k: String
                    switch task {
                    case .layer: k = "layer"
                    case .endLayer: k = "endLayer"
                    case .flow: k = "flow"
                    case .atomic: k = "atomic"
                    case .blockBox: k = "blockBox"
                    case .inlineRun: k = "inlineRun"
                    case .outlines: k = "outlines"
                    }
                    stats.profile[k, default: 0] += (CFAbsoluteTimeGetCurrent() - t0) * 1000
                }
            }
            // One read batch per task: the task's tree reads share one hold of the tree's lock (Just tree; a
            // plain call on DOMNode).
            root.withReadBatch {
                switch task {
                case .layer(let node): beginLayer(node)
                case .endLayer(let node, let hasEffects):
                    popScope()
                    scopeRoots.removeLast()
                    if hasEffects {
                        commands.append(.endLayer)
                        if viewportLayerStack.popLast() == true { viewportLayerDepth -= 1 }
                    }
                    closeLayerRecord(node)
                case .flow(let node): expandFlow(node)
                case .atomic(let node): paintAtomic(node)
                case .blockBox(let node): paintBlockBox(node)
                case .inlineRun(let owner, let nodes): paintInlineRun(owner: owner, nodes: nodes)
                case .outlines(let nodes): paintOutlines(nodes)
                }
            }
        }
        // Close whatever is still open (a guard stop).
        while scopes.count > 1 { popScope() }
        setChain([])
    }

    // MARK: Layers

    private func isPositioned(_ s: ResolvedStyle) -> Bool { s.position != .static }

    private func parentElement(_ node: HNode) -> HNode? {
        var p = node.parent
        while let n = p {
            if n.nodeType == .element {
                if styleMap[n.id]?.style.display == .contents, !Self.isRootElement(n) { p = n.parent; continue }
                return n
            }
            if n.nodeType == .document { return nil }
            p = n.parent
        }
        return nil
    }

    private static func isRootElement(_ node: HNode) -> Bool {
        node.nodeType == .element && node.parent?.nodeType == .document
    }

    private func isFlexOrGridItem(_ node: HNode) -> Bool {
        guard let p = parentElement(node), let d = styleMap[p.id]?.style.display else { return false }
        return d == .flex || d == .inlineFlex || d == .grid || d == .inlineGrid
    }

    /// A box with a layer of its own: positioned, or a stacking context.
    private func isLayer(_ node: HNode, _ style: ResolvedStyle) -> Bool {
        if Self.isRootElement(node) { return true }
        // A non-replaced inline box paints with its line (its text is in the
        // run's text), as in the UIKit renderer: never a layer of its own.
        if style.display == .inline, !isOutOfFlow(style),
           !RenderRules.replacedInlineTags.contains(node.tagName ?? "") { return false }
        if isPositioned(style) { return true }
        return CSSStackingContext.createsStackingContext(style: style, isRoot: false,
                                                         isFlexOrGridItem: isFlexOrGridItem(node))
    }

    private func isStackingContext(_ node: HNode, _ style: ResolvedStyle) -> Bool {
        CSSStackingContext.createsStackingContext(style: style, isRoot: Self.isRootElement(node),
                                                  isFlexOrGridItem: isFlexOrGridItem(node))
    }

    /// Box children in paint (order-modified) order.
    private func boxChildren(_ node: HNode) -> [HNode] {
        let children = CSSStackingContext.boxChildren(of: node)
        guard let d = styleMap[node.id]?.style.display,
              d == .flex || d == .inlineFlex || d == .grid || d == .inlineGrid,
              children.contains(where: { (styleMap[$0.id]?.style.order ?? 0) != 0 }) else { return children }
        return children.enumerated().sorted { a, b in
            let oa = styleMap[a.element.id]?.style.order ?? 0
            let ob = styleMap[b.element.id]?.style.order ?? 0
            return oa != ob ? oa < ob : a.offset < b.offset
        }.map(\.element)
    }

    private static let skipTags: Set<String> = [
        "style", "script", "meta", "link", "title", "head", "noscript", "template", "datalist"
    ]

    /// Elements that generate no box to paint.
    private func generatesNoBox(_ node: HNode, _ style: ResolvedStyle?) -> Bool {
        guard node.nodeType == .element else { return true }
        if let tag = node.tagName, Self.skipTags.contains(tag) { return true }
        guard let style else { return false }
        if style.display == .none { return true }
        if style.isSkippedContent { return true }
        return false
    }

    /// The negative / non-negative z-lists of stacking context `sc`.
    private func zLists(of sc: HNode) -> (neg: [HNode], pos: [HNode]) {
        var neg: [(HNode, Int, Int)] = []
        var pos: [(HNode, Int, Int)] = []
        var order = 0
        var stack: [HNode] = boxChildren(sc).reversed()
        while let n = stack.popLast() {
            guard n.nodeType == .element else { continue }
            let boxed = styleMap[n.id]
            if let tag = n.tagName, Self.skipTags.contains(tag) { continue }
            guard let style = boxed?.style else {
                for c in boxChildren(n).reversed() { stack.append(c) }
                continue
            }
            if style.display == .none || style.isSkippedContent { continue }
            if style.display == .contents {
                for c in boxChildren(n).reversed() { stack.append(c) }
                continue
            }
            if HydraTopLayer.isInTopLayer(n) { continue }   // painted last, at the root (HydraTopLayer.swift)
            order += 1
            if isLayer(n, style) {
                let sc = isStackingContext(n, style)
                let z = sc ? (style.zIndex ?? 0) : 0
                if z < 0 { neg.append((n, z, order)) } else { pos.append((n, z, order)) }
                if sc { continue }
            }
            if Self.selfDrawnLeafTags.contains(n.tagName ?? "") { continue }
            for c in boxChildren(n).reversed() { stack.append(c) }
        }
        let sort: ((HNode, Int, Int), (HNode, Int, Int)) -> Bool = { a, b in a.1 != b.1 ? a.1 < b.1 : a.2 < b.2 }
        var top: [HNode] = []
        if Self.isRootElement(sc), let document = sc.parent, !HydraTopLayer.legacy {
            for n in HydraTopLayer.stack(document: document) {
                touch(n.id)
                guard let st = styleMap[n.id]?.style, st.display != .none, !generatesNoBox(n, st) else { continue }
                top.append(n)
            }
        }
        return (neg.sorted(by: sort).map(\.0), pos.sorted(by: sort).map(\.0) + top)
    }

    private func beginLayer(_ node: HNode) {
        guard let boxed = styleMap[node.id] else { return }
        let style = boxed.style
        if generatesNoBox(node, style) { return }
        if HydraTopLayer.isInTopLayer(node) { emitBackdrop(node) }
        // The layer is clipped by the clipping boxes of its containing-block
        // chain inside the current scope.
        if let scopeRoot = scopeRoots.last {
            setChain(clipChain(of: node, scopeRoot: scopeRoot, includeSelf: false))
        }
        if spliceLayer(node) { return }
        layerRecords.append(LayerRecord(node: node, start: commands.count))
        touch(node.parent?.id)   // isFlexOrGridItem, list ordinals, the containing block
        stats.layersBuilt += 1
        let effects = layerEffects(node, style)
        if let effects {
            commands.append(.beginLayer(effects))
            let viewportLayer = effects.fixed == true || (effects.sticky != nil && effects.sticky?.scrollerID == nil)
            viewportLayerStack.append(viewportLayer)
            if viewportLayer { viewportLayerDepth += 1 }
        }
        pushScope()
        scopeRoots.append(node)
        var list: [Task] = []
        list.append(.blockBox(node))
        if isStackingContext(node, style) {
            let z = zLists(of: node)
            list += z.neg.map { .layer($0) }
            list.append(.flow(node))
            list += z.pos.map { .layer($0) }
        } else {
            list.append(.flow(node))
        }
        list.append(.endLayer(node: node, hasEffects: effects != nil))
        push(list)
    }

    /// The group effects of a layer (nil = none): opacity, blend, transform,
    /// filters, clip-path / legacy clip, mask, fixed positioning.
    private func layerEffects(_ node: HNode, _ style: ResolvedStyle) -> HydraLayer? {
        var layer = HydraLayer()
        var any = false
        layer.nodeID = node.id.uuidString
        if style.opacity < 1 { layer.opacity = Float(max(0, style.opacity)); any = true }
        if let blend = style.mixBlendMode, let m = Self.blendMode(blend), m != .normal { layer.blend = m; any = true }
        if style.position == .fixed, hints.fixedNodeIDs.contains(node.id) { layer.fixed = true; any = true }
        if style.position == .sticky, let c = hints.stickyConstraints[node.id] {
            // Phase 3: moved per frame by the painter (no rebuild on scroll).
            layer.sticky = HydraSticky(flowRect: HydraRect(c.flowRect), limitRect: HydraRect(c.limitRect),
                                       scrollportRect: HydraRect(c.scrollportRect),
                                       top: c.top.map { Float($0) }, right: c.right.map { Float($0) },
                                       bottom: c.bottom.map { Float($0) }, left: c.left.map { Float($0) },
                                       layoutOffset: HydraSize(c.layoutOffset), scrollerID: c.scrollerID?.uuidString)
            any = true
        }
        if let rect = rects[node.id] {
            if style.hasAppliedTransform || style.transformRendering.backfaceHidden,
               let t = transform(for: node, style: style, rect: rect) {
                layer.transform = t
                any = true
            }
            if let shape = style.clipPath {
                let path = CSSPaint.path(for: shape, in: rect)
                let box = path.boundingBoxOfPath
                if !Self.emptyClipPathLegacy, box.isNull || box.width <= 0 || box.height <= 0 {
                    // A shape with no area hides the box (the UIKit renderer's CAShapeLayer mask does; a backend
                    // drops an empty path clip, so `clip-path: inset(50%)` screen-reader text painted).
                    layer.clip = .rect(HydraRect(CGRect(x: rect.minX, y: rect.minY, width: 0, height: 0)))
                } else {
                    layer.clip = .path(HydraPath(path), evenOdd: false)
                }
                any = true
            } else if style.position == .absolute || style.position == .fixed, let clip = style.clipRect {
                let r = clip.rect(in: rect.size).offsetBy(dx: rect.minX, dy: rect.minY)
                layer.clip = .rect(HydraRect(r))
                any = true
            }
            if let mask = style.maskImage, let m = self.mask(mask, rect: rect) {
                layer.mask = m
                any = true
            }
        }
        var filters: [HydraFilter] = []
        for f in style.filter.functions where !f.isIdentity {
            switch f {
            case .blur(let v): filters.append(.blur(Float(v)))
            case .brightness(let v): filters.append(.brightness(Float(v)))
            case .contrast(let v): filters.append(.contrast(Float(v)))
            case .grayscale(let v): filters.append(.grayscale(Float(v)))
            case .saturate(let v): filters.append(.saturate(Float(v)))
            case .opacity(let v): filters.append(.opacity(Float(v)))
            case .sepia(let v): filters.append(.sepia(Float(v)))
            case .invert(let v): filters.append(.invert(Float(v)))
            case .hueRotate(let v): filters.append(.hueRotate(Float(v)))
            }
        }
        if style.dropShadows.count == 1, let d = style.dropShadows.first {
            let c = d.colorIsCurrentColor ? (style.color ?? .black) : d.color
            filters.append(.dropShadow(offset: HydraPoint(x: Float(d.offsetX), y: Float(d.offsetY)),
                                       blur: Float(d.blur), color: HydraColor(UIColor(c))))
        }
        if !filters.isEmpty { layer.filters = filters; any = true }
        var backdrop: [HydraFilter] = []
        for f in style.backdropFilter.functions where !f.isIdentity {
            switch f {
            case .blur(let v): backdrop.append(.blur(Float(v)))
            case .brightness(let v): backdrop.append(.brightness(Float(v)))
            case .contrast(let v): backdrop.append(.contrast(Float(v)))
            case .grayscale(let v): backdrop.append(.grayscale(Float(v)))
            case .saturate(let v): backdrop.append(.saturate(Float(v)))
            case .opacity(let v): backdrop.append(.opacity(Float(v)))
            case .sepia(let v): backdrop.append(.sepia(Float(v)))
            case .invert(let v): backdrop.append(.invert(Float(v)))
            case .hueRotate(let v): backdrop.append(.hueRotate(Float(v)))
            }
        }
        if !backdrop.isEmpty {
            layer.backdropFilters = backdrop
            any = true
            if let rect = rects[node.id] {
                layer.bounds = HydraRoundedRect(rect: HydraRect(rect),
                                                radii: Self.radii(CSSBorderPainter.usedOuterCorners(style.borderRadius, in: rect)))
            }
        }
        if style.isolationIsolate { layer.isolate = true }
        return any ? layer : nil
    }

    /// `CSSTransformGeometry.layerTransform` (the renderer's `cssLayerTransform`)
    /// as a document → document matrix: the CA layer transform about the box
    /// centre, conjugated by the centre translation.
    private func transform(for node: HNode, style: ResolvedStyle, rect: CGRect) -> HydraTransform? {
        let me = CSSTransformGeometry.Box(style: style, rect: rect, tag: node.tagName)
        var chain: [CSSTransformGeometry.Box] = []
        var p = node.parent
        while let n = p, chain.count < 64 {
            if n.nodeType == .element, let r = rects[n.id], let st = styleMap[n.id]?.style {
                touch(n.id)
                chain.append(CSSTransformGeometry.Box(style: st, rect: r, tag: n.tagName))
                if !st.usedPreserve3D { break }
            }
            p = n.parent
        }
        guard let r = CSSTransformGeometry.layerTransform(me, chain: chain) else { return nil }
        if r.hidden { return HydraTransform(affine: CGAffineTransform(scaleX: 0, y: 0)) }
        let ca = CSSMatrix3D.caTransform(homography: r.homography)
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let m = CATransform3DConcat(CATransform3DConcat(CATransform3DMakeTranslation(-c.x, -c.y, 0), ca),
                                    CATransform3DMakeTranslation(c.x, c.y, 0))
        return HydraTransform(m: [m.m11, m.m12, m.m13, m.m14, m.m21, m.m22, m.m23, m.m24,
                                  m.m31, m.m32, m.m33, m.m34, m.m41, m.m42, m.m43, m.m44].map { Float($0) })
    }

    // MARK: Flow (Appendix E steps 4–7 + outlines)

    /// Elements the renderer draws as one leaf: their DOM children never paint.
    static let selfDrawnLeafTags: Set<String> = [
        "img", "video", "audio", "svg", "hr", "input", "select", "textarea", "progress", "meter", "canvas",
        "iframe", "embed"
    ]

    /// `UIKitRenderView.paintGroups`: block children and inline runs; in a
    /// flex/grid container every element of a run is an item of its own.
    private func paintGroups(of node: HNode) -> [IdentifiedChildGroup] {
        let groups = groupChildren(PseudoElementStore.shared.flowChildren(of: node), styleMap: styleMap)
        guard node.nodeType == .element, let display = styleMap[node.id]?.style.display else { return groups }
        switch display {
        case .flex, .inlineFlex, .grid, .inlineGrid: break
        default: return groups
        }
        var out: [IdentifiedChildGroup] = []
        for entry in groups {
            guard case .inlineRun(let nodes) = entry.group,
                  nodes.contains(where: { $0.nodeType == .element }) || nodes.count > 1 else { out.append(entry); continue }
            var text: [HNode] = []
            func flush() {
                guard !text.isEmpty else { return }
                out.append(IdentifiedChildGroup(id: "inline", group: .inlineRun(text)))
                text = []
            }
            for member in nodes {
                if member.nodeType == .element {
                    flush()
                    out.append(IdentifiedChildGroup(id: "block", group: .block(member)))
                } else {
                    // Every text node is its own flex/grid item with its own box (`flexCollectItems`): paint each in it
                    // (a search site's local results: React's "1", ". ", "Vito's…" ran one letter per line).
                    flush()
                    text.append(member)
                }
            }
            flush()
        }
        return out
    }

    private func isOutOfFlow(_ s: ResolvedStyle) -> Bool { s.position == .absolute || s.position == .fixed }

    private func isFloat(_ node: HNode, _ s: ResolvedStyle) -> Bool {
        guard s.cssFloat != .none, !isOutOfFlow(s) else { return false }
        return !isFlexOrGridItem(node)
    }

    /// Paints the normal flow of `root` in four phases. Layers met inside are
    /// skipped (their stacking context lists them); floats, inline-level
    /// atomics and flex/grid items paint atomically.
    private func expandFlow(_ root: HNode) {
        var blocks: [Task] = []
        var floats: [Task] = []
        var inline: [Task] = []
        var outlined: [HNode] = []
        if let s = styleMap[root.id]?.style, hasOutline(s) { outlined.append(root) }
        // A self-drawn leaf has no flow.
        if Self.selfDrawnLeafTags.contains(root.tagName ?? "") { return }
        // Containers in tree order whose children are walked.
        var stack: [HNode] = [root]
        var visitedContainers = 0
        while let container = stack.popLast() {
            visitedContainers += 1
            if visitedContainers > 200_000 { break }
            let groups = paintGroups(of: container)
            var nested: [HNode] = []
            for g in groups {
                switch g.group {
                case .inlineRun(let nodes):
                    inline.append(.inlineRun(owner: container, nodes: nodes))
                case .block(let child):
                    guard child.nodeType == .element else { continue }
                    let style = styleMap[child.id]?.style
                    if generatesNoBox(child, style) { continue }
                    guard let style else { continue }
                    if style.display == .contents { continue }   // flattened by groupChildren
                    if isLayer(child, style) { continue }
                    if isFloat(child, style) {
                        floats.append(.atomic(child))
                        continue
                    }
                    if isFlexOrGridItem(child) || style.display.isAtomicInlineLevel {
                        inline.append(.atomic(child))
                        continue
                    }
                    if hasOutline(style) { outlined.append(child) }
                    blocks.append(.blockBox(child))
                    if !Self.selfDrawnLeafTags.contains(child.tagName ?? "") { nested.append(child) }
                }
            }
            // Tree order: the nested containers are walked in order, depth first;
            // their runs come after this container's earlier runs — close enough
            // to tree order for line content (each container's runs are its own).
            for n in nested.reversed() { stack.append(n) }
        }
        var list: [Task] = blocks
        list += floats
        list += inline
        if !outlined.isEmpty { list.append(.outlines(outlined)) }
        push(list)
    }

    private func paintAtomic(_ node: HNode) {
        guard let style = styleMap[node.id]?.style, !generatesNoBox(node, style) else { return }
        if isLayer(node, style) { return }   // listed by its stacking context
        paintBlockBox(node)
        tasks.append(.flow(node))
    }

    // MARK: Boxes

    /// A block-level box's own paint: decorations, replaced content, list marker,
    /// hit region.
    private func paintBlockBox(_ node: HNode) {
        guard let boxed = styleMap[node.id], let rect = rects[node.id] else { return }
        let style = boxed.style
        if generatesNoBox(node, style) { return }
        if let scopeRoot = scopeRoots.last {
            setChain(clipChain(of: node, scopeRoot: scopeRoot, includeSelf: false))
        }
        nodesByID[node.id.uuidString] = node
        let visible = style.visibility == .visible
        // A painted frame's own region goes under its document's regions (taps reach the frame's nodes).
        let framed = node.tagName == "iframe" && input.frames[node.id] != nil
        if visible, framed { emitHitRegion(node, rect: rect, style: style) }
        if visible {
            paintDecorations(node, style: style, rect: rect)
            paintReplacedContent(node, style: style, rect: rect)
        }
        if style.display == .listItem {
            paintListMarker(node, style: style, rect: rect)
        }
        if visible, !framed { emitHitRegion(node, rect: rect, style: style) }
    }

    private func hasOutline(_ s: ResolvedStyle) -> Bool {
        let o = s.outline
        return o.style != "none" && o.style != "hidden" && (o.width > 0 || o.style == "auto") && s.visibility == .visible
    }

    // MARK: Box decorations (Backgrounds 3)

    /// The paint-time style the renderer applies (`applyBoxStyle`): animation
    /// fill, the form-control theme, collapsed table borders.
    private func paintStyle(_ node: HNode, _ raw: ResolvedStyle) -> ResolvedStyle {
        var style = Self.styleWithAnimationFill(raw, viewport: viewport)
        if style.nativeControlLook { FormControlTheme.adjustPaintStyle(for: node, &style) }
        if let collapsed = hints.collapsedBorders[node.id] {
            style.border = collapsed
            if node.tagName == "table" { style.padding = CSSEdgeInsets() }
            style.borderRadius = CSSBorderRadius()
        }
        if node.id == canvasBackgroundOwner { style.backgroundColor = nil }
        return style
    }

    /// `CSSAnimationDriver.styleWithAnimationFill` (an explicitly main-actor class)
    /// restated for the build thread: a generated box's `animation-fill-mode`
    /// forwards/backwards values from its `@keyframes` (the locked registry); an
    /// element's animated values already come from the style layer.
    private static func styleWithAnimationFill(_ style: ResolvedStyle, viewport: CSSViewport) -> ResolvedStyle {
        if style.animationsSampled { return style }
        guard let animation = style.animation, animation.name != "none",
              let keyframes = CSSAtRuleRegistry.shared.keyframes(named: animation.name),
              !keyframes.frames.isEmpty else { return style }
        let useLast: Bool
        switch animation.fillMode {
        case .forwards, .both: useLast = true
        case .backwards: useLast = false
        case .none: return style
        }
        let frame = useLast ? keyframes.frames[keyframes.frames.count - 1] : keyframes.frames[0]
        var out = style
        let parser = CSSValueParser(viewport: viewport)
        for decl in frame.declarations { parser.apply(declaration: decl, to: &out) }
        return out
    }

    private struct Insets { var top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat }

    private static func borderInsets(_ s: ResolvedStyle) -> Insets {
        let b = s.border
        return Insets(top: b.topWidth ?? b.width, left: b.leftWidth ?? b.width,
                      bottom: b.bottomWidth ?? b.width, right: b.rightWidth ?? b.width)
    }

    static func box(_ rect: CGRect, _ s: ResolvedStyle, _ which: CSSBackgroundBox) -> CGRect {
        switch which {
        case .borderBox: return rect
        case .paddingBox:
            let b = borderInsets(s)
            return CGRect(x: rect.minX + b.left, y: rect.minY + b.top,
                          width: max(0, rect.width - b.left - b.right), height: max(0, rect.height - b.top - b.bottom))
        case .contentBox, .text:
            let b = borderInsets(s), p = s.padding
            return CGRect(x: rect.minX + b.left + p.left, y: rect.minY + b.top + p.top,
                          width: max(0, rect.width - b.left - b.right - p.left - p.right),
                          height: max(0, rect.height - b.top - b.bottom - p.top - p.bottom))
        }
    }

    private static func radii(_ c: CSSBorderPainter.Corners) -> HydraCornerRadii? {
        guard !c.isZero else { return nil }
        return HydraCornerRadii(topLeft: HydraSize(c.tl), topRight: HydraSize(c.tr),
                                bottomRight: HydraSize(c.br), bottomLeft: HydraSize(c.bl))
    }

    /// Radii of `which` box of a border box `rect` (§5.3: inner curves).
    private static func corners(_ rect: CGRect, _ s: ResolvedStyle, _ which: CSSBackgroundBox) -> CSSBorderPainter.Corners {
        let outer = CSSBorderPainter.usedOuterCorners(s.borderRadius, in: rect)
        switch which {
        case .borderBox: return outer
        case .paddingBox:
            let b = borderInsets(s)
            return CSSBorderPainter.innerCorners(outer, top: b.top, right: b.right, bottom: b.bottom, left: b.left)
        case .contentBox, .text:
            let b = borderInsets(s), p = s.padding
            return CSSBorderPainter.innerCorners(outer, top: b.top + p.top, right: b.right + p.right,
                                                 bottom: b.bottom + p.bottom, left: b.left + p.left)
        }
    }

    /// Shadows, background colour + layers, inset shadows, border: what
    /// `applyBoxStyle` installs on a box's view, in the same stacking.
    /// `fragment` slices an inline box (CSS Break 3 `box-decoration-break: slice`).
    private func paintDecorations(_ node: HNode, style raw: ResolvedStyle, rect: CGRect,
                                  fragment: (index: Int, count: Int)? = nil) {
        guard rect.width.isFinite, rect.height.isFinite, abs(rect.minX) < 1e6, abs(rect.minY) < 1e7 else { return }
        var style = paintStyle(node, raw)
        if let fragment, fragment.count > 1 {
            if fragment.index > 0 {
                style.border.leftStyle = "none"
                style.borderRadius.topLeft = 0
                style.borderRadius.bottomLeft = 0
            }
            if fragment.index < fragment.count - 1 {
                style.border.rightStyle = "none"
                style.borderRadius.topRight = 0
                style.borderRadius.bottomRight = 0
            }
        }
        let outer = CSSBorderPainter.usedOuterCorners(style.borderRadius, in: rect)
        let outerRadii = Self.radii(outer)
        // box-shadow (+ a second drop-shadow, doubled blur: 12-12).
        let current = style.color ?? .black
        func resolved(_ list: [CSSBoxShadow]) -> [CSSBoxShadow] {
            list.map { var s = $0; if s.colorIsCurrentColor { s.color = current }; return s }
        }
        let boxShadows = resolved(style.boxShadows.isEmpty ? (style.boxShadow.map { [$0] } ?? []) : style.boxShadows)
        let extraDrops: [CSSBoxShadow] = style.dropShadows.count > 1
            ? resolved(style.dropShadows).map { var s = $0; s.blur *= 2; return s } : []
        let shadows = boxShadows + extraDrops
        // Outer: first listed on top → painted last.
        for s in shadows.reversed() where !s.inset {
            let color = UIColor(s.color)
            guard color.cgColor.alpha > 0 else { continue }
            commands.append(.boxShadow(HydraBoxShadow(
                box: HydraRoundedRect(rect: HydraRect(rect), radii: outerRadii),
                offset: HydraPoint(x: Float(s.offsetX), y: Float(s.offsetY)),
                blur: Float(max(0, s.blur)), spread: Float(s.spread), color: HydraColor(color), inset: false)))
        }
        // Background colour: on the bottom layer's clip box.
        if let bg = style.backgroundColor, style.backgroundColorClip != .text {
            let color = UIColor(bg)
            if color.cgColor.alpha > 0 {
                let clip = style.backgroundColorClip
                let r = Self.box(rect, style, clip)
                if r.width > 0, r.height > 0 {
                    commands.append(.fillRect(rect: HydraRect(r), color: HydraColor(color),
                                              radii: Self.radii(Self.corners(rect, style, clip))))
                }
            }
        }
        // Background image layers, bottom first.
        let layers = style.resolvedBackgroundLayers.filter { $0.clip != .text }
        for layer in layers.reversed() {
            emitBackgroundLayer(layer, node: node, style: style, rect: rect)
        }
        // Inset shadows: first listed on top.
        let padding = Self.box(rect, style, .paddingBox)
        let paddingRadii = Self.radii(Self.corners(rect, style, .paddingBox))
        for s in shadows.reversed() where s.inset {
            let color = UIColor(s.color)
            guard color.cgColor.alpha > 0 else { continue }
            commands.append(.boxShadow(HydraBoxShadow(
                box: HydraRoundedRect(rect: HydraRect(padding), radii: paddingRadii),
                offset: HydraPoint(x: Float(s.offsetX), y: Float(s.offsetY)),
                blur: Float(max(0, s.blur)), spread: Float(s.spread), color: HydraColor(color), inset: true)))
        }
        // Border. Backgrounds 3 §6: a border image replaces the border styles (phase 3:
        // rasterised by the renderer's own `CSSBorderImageView.draw`).
        if style.borderImage.source != nil, paintBorderImage(node, style: style, rect: rect) {
            // painted (or loading: nothing, as the renderer's empty `CSSBorderImageView`)
        } else if let spec = CSSBorderSpec(border: style.border, radius: style.borderRadius) {
            let sides = spec.sides
            commands.append(.strokeBorder(HydraBorder(
                rect: HydraRect(rect), radii: outerRadii,
                widths: sides.map { Float($0.width) },
                styles: sides.map { HydraBorderStyle(rawValue: $0.style) ?? .solid },
                colors: sides.map { HydraColor($0.color) })))
        }
    }

    /// `border-image` (Backgrounds 3 §6), as `UIKitRenderView` paints it: the nine
    /// slices drawn by `CSSBorderImageView.draw` into the border image area (border box
    /// + `border-image-outset`), one bitmap per box / area / source (an image entry
    /// reused across builds). A `url()` source still loading paints nothing (the
    /// renderer's empty `CSSBorderImageView`); the build is redone when it lands.
    /// False: not handled here (watchOS: the styled border paints instead).
    private func paintBorderImage(_ node: HNode, style: ResolvedStyle, rect: CGRect) -> Bool {
        #if os(watchOS)
        return false   // `CSSBorderImageView` / `UIGraphicsImageRenderer` / `CAGradientLayer` are iOS-only
        #else
        let b = Self.borderInsets(style)
        let widths = UIEdgeInsets(top: b.top, left: b.left, bottom: b.bottom, right: b.right)
        let spec = style.borderImage
        let o = CSSBorderImagePainter.outsets(spec, borders: widths)
        let area = rect.inset(by: UIEdgeInsets(top: -o.top, left: -o.left, bottom: -o.bottom, right: -o.right))
        guard area.width > 0, area.height > 0, area.width * scale <= 8192, area.height * scale <= 8192 else { return true }
        var sourceKey = ""
        var source: CGImage?
        var ppc: CGFloat = 1
        var gradient: CSSLinearGradient?
        switch spec.source {
        case .gradient(let g)?:
            gradient = g
            sourceKey = "gradient:\(g)"
        case .url(let raw)?:
            guard let url = resolveURL(raw) else { return false }
            let imageSource = RenderImagePipeline.Source(url)
            let key = Self.imageKey(imageSource, nil)
            guard let hit = input.retainedImages[key] ?? RenderImagePipeline.cached(source: imageSource, targetSize: nil),
                  let cg = hit.image.cgImage, hit.intrinsicSize.width > 0 else {
                rebuildImageKeys.insert(key)
                if !layerRecords.isEmpty {
                    layerRecords[layerRecords.count - 1].pendingImages.append(.init(source: imageSource, target: nil))
                }
                if pendingImageKeys.insert(key + "|border-image").inserted {
                    requestImage(HydraImageRequest(source: imageSource, targetSize: nil, density: 1, node: nil))
                }
                return true
            }
            source = cg
            ppc = CGFloat(cg.width) / hit.intrinsicSize.width
            sourceKey = "\(key)|\(ObjectIdentifier(cg).hashValue)"
        case nil:
            return false
        }
        let cacheKey = "border-image|\(node.id.uuidString)|\(area)|\(sourceKey)|\(spec.slice)|\(spec.width)|\(spec.fill)|\(spec.repeatX)|\(spec.repeatY)|\(widths)|\(scale)"
        var id = imageIDs[cacheKey]
        if id == nil || resources.images[id!] == nil {
            let size = area.size
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = scale
            fmt.opaque = false
            if let g = gradient {
                // Concrete object size = the border image area (Images 3 §3.1), as the renderer.
                let gl = CAGradientLayer()
                gl.frame = CGRect(origin: .zero, size: size)
                CSSPaint.configure(gl, with: g, bounds: gl.bounds)
                source = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in gl.render(in: ctx.cgContext) }.cgImage
                ppc = scale
            }
            guard let src = source,
                  let img = UIGraphicsImageRenderer(size: size, format: fmt).image(actions: { ctx in
                      CSSBorderImagePainter.draw(src, pixelsPerCSS: ppc, spec: spec, borders: widths,
                                              in: CGRect(origin: .zero, size: size), context: ctx.cgContext)
                  }).cgImage else { return false }
            let newID = images.count
            imageIDs[cacheKey] = newID
            images.append(HydraImageEntry(id: newID, kind: .image, url: nil, pixelWidth: img.width, pixelHeight: img.height,
                                          naturalSize: HydraSize(size), decoded: true))
            resources.images[newID] = img
            id = newID
        }
        commands.append(.image(HydraImageDraw(imageID: id!, src: nil, dest: HydraRect(area), tiling: nil, clip: nil)))
        return true
        #endif
    }

    /// One background layer (Backgrounds 3 §2.4–2.9) with the renderer's tiling.
    private func emitBackgroundLayer(_ layer: CSSResolvedBackgroundLayer, node: HNode, style: ResolvedStyle,
                                     rect: CGRect) {
        let paintArea = Self.box(rect, style, layer.clip)
        guard paintArea.width > 0, paintArea.height > 0 else { return }
        var area = Self.box(rect, style, layer.origin)
        if layer.attachment == .fixed {
            area = CGRect(x: 0, y: 0, width: CGFloat(viewport.width), height: CGFloat(viewport.height))
        }
        guard area.width > 0, area.height > 0 else { return }
        let clip = HydraRoundedRect(rect: HydraRect(paintArea), radii: Self.radii(Self.corners(rect, style, layer.clip)))
        let blend = layer.blendMode.flatMap { Self.blendMode($0) }
        if let spec = layer.gradient?.spec {
            let tile = CSSBackgroundTiling.tileSize(layer.size, intrinsic: nil, area: area.size, repeat: layer.repeatMode)
            guard let tiling = Self.tiling(layer, area: area, tile: tile, clip: clip),
                  let g = Self.gradient(spec, size: tile) else { return }
            commands.append(.gradient(HydraGradientDraw(gradient: g, tiling: tiling, blend: blend)))
        } else if let legacy = layer.gradient, legacy.colors.count >= 2 {
            // A gradient without a parsed spec (CAGradientLayer approximation).
            let tile = CSSBackgroundTiling.tileSize(layer.size, intrinsic: nil, area: area.size, repeat: layer.repeatMode)
            guard let tiling = Self.tiling(layer, area: area, tile: tile, clip: clip) else { return }
            let stops = zip(legacy.colors, legacy.locations.count == legacy.colors.count
                            ? legacy.locations : legacy.colors.indices.map { CGFloat($0) / CGFloat(legacy.colors.count - 1) })
                .map { HydraGradient.Stop(offset: Float($0.1), color: HydraColor(UIColor($0.0))) }
            let g = HydraGradient(kind: .linear, repeating: false, stops: stops,
                                  start: HydraPoint(x: Float(legacy.startPoint.x * tile.width), y: Float(legacy.startPoint.y * tile.height)),
                                  end: HydraPoint(x: Float(legacy.endPoint.x * tile.width), y: Float(legacy.endPoint.y * tile.height)))
            commands.append(.gradient(HydraGradientDraw(gradient: g, tiling: tiling, blend: blend)))
        } else if let raw = layer.url?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
                  let url = resolveURL(raw) {
            let entry = imageEntry(url: url, targetSize: nil, density: 1, node: nil)
            let id = entry.id
            emitImageDraw(entry, visibilityRect: paintArea) { natural in
                guard natural.width > 0, natural.height > 0 else { return nil }
                let tile = CSSBackgroundTiling.tileSize(layer.size, intrinsic: natural, area: area.size, repeat: layer.repeatMode)
                guard let tiling = Self.tiling(layer, area: area, tile: tile, clip: clip) else { return nil }
                return .image(HydraImageDraw(imageID: id, src: nil, dest: tiling.tile, tiling: tiling,
                                             clip: nil, rendering: tile != natural ? "low" : nil,
                                             objectFit: nil, blend: blend, opacity: nil))
            }
        }
    }

    /// `CSSBackgroundTiling.origins` per axis, as a first tile + step.
    private static func tiling(_ layer: CSSResolvedBackgroundLayer, area: CGRect, tile: CGSize,
                               clip: HydraRoundedRect) -> HydraTiling? {
        guard tile.width > 0.0001, tile.height > 0.0001, tile.width.isFinite, tile.height.isFinite else { return nil }
        func axis(_ style: CSSBackgroundRepeatStyle, start: CGFloat, length: CGFloat, tile: CGFloat,
                  offset: CGFloat) -> (origin: CGFloat, gap: CGFloat, repeats: Bool) {
            switch style {
            case .noRepeat: return (start + offset, 0, false)
            case .space:
                let n = floor((length + 0.0001) / tile)
                if n < 2 { return (start + offset, 0, false) }
                return (start, (length - n * tile) / (n - 1), true)
            case .repeat, .round: return (start + offset, 0, true)
            }
        }
        let ox = layer.position.resolveX(container: area.width, image: tile.width)
        let oy = layer.position.resolveY(container: area.height, image: tile.height)
        let x = axis(layer.repeatMode.horizontal, start: area.minX, length: area.width, tile: tile.width, offset: ox)
        let y = axis(layer.repeatMode.vertical, start: area.minY, length: area.height, tile: tile.height, offset: oy)
        return HydraTiling(area: clip, tile: HydraRect(CGRect(x: x.origin, y: y.origin, width: tile.width, height: tile.height)),
                           repeatX: x.repeats, repeatY: y.repeats, spacing: HydraSize(w: Float(x.gap), h: Float(y.gap)))
    }

    /// A `CSSGradientSpec` resolved against one tile of `size` (the geometry of
    /// `CSSGradientRenderer.render`; stops from `CSSGradientRamp`, hints sampled).
    static func gradient(_ spec: CSSGradientSpec, size: CGSize) -> HydraGradient? {
        let W = Double(size.width), H = Double(size.height)
        guard W > 0, H > 0 else { return nil }
        func stops(_ ramp: CSSGradientRamp) -> [HydraGradient.Stop] {
            var out: [HydraGradient.Stop] = []
            for (i, s) in ramp.stops.enumerated() {
                if i > 0, i - 1 < ramp.hints.count, ramp.hints[i - 1] != nil {
                    // A colour hint: sample the curve (Images 3 §3.4.2 allows any approximation).
                    let a = ramp.stops[i - 1].pos, b = s.pos
                    if b > a {
                        for k in 1..<16 {
                            let t = a + (b - a) * Double(k) / 16
                            out.append(.init(offset: Float(t), color: HydraColor(ramp.color(at: t))))
                        }
                    }
                }
                out.append(.init(offset: Float(s.pos), color: HydraColor(s.c)))
            }
            return out
        }
        switch spec.kind {
        case .linear:
            let (dx, dy) = CSSGradientRenderer.linearDirection(spec, W, H)
            let L = abs(W * dx) + abs(H * dy)
            let ramp = CSSGradientRamp(spec: spec, length: L)
            let cx = W / 2, cy = H / 2
            return HydraGradient(kind: .linear, repeating: spec.repeating, stops: stops(ramp),
                                 start: HydraPoint(x: Float(cx - dx * L / 2), y: Float(cy - dy * L / 2)),
                                 end: HydraPoint(x: Float(cx + dx * L / 2), y: Float(cy + dy * L / 2)))
        case .radial:
            let cx = Double(spec.center.resolveX(container: size.width, image: 0))
            let cy = Double(spec.center.resolveY(container: size.height, image: 0))
            var (rx, ry) = CSSGradientRenderer.radialRadii(spec, W, H, cx, cy)
            rx = max(rx, 1e-3); ry = max(ry, 1e-3)
            let ramp = CSSGradientRamp(spec: spec, length: rx)
            return HydraGradient(kind: .radial, repeating: spec.repeating, stops: stops(ramp),
                                 start: HydraPoint(x: Float(cx), y: Float(cy)),
                                 radius: HydraSize(w: Float(rx), h: Float(ry)))
        case .conic:
            let ramp = CSSGradientRamp(spec: spec, length: 360)
            let cx = Double(spec.center.resolveX(container: size.width, image: 0))
            let cy = Double(spec.center.resolveY(container: size.height, image: 0))
            return HydraGradient(kind: .conic, repeating: spec.repeating, stops: stops(ramp),
                                 start: HydraPoint(x: Float(cx), y: Float(cy)), startAngle: Float(spec.fromDegrees))
        }
    }

    nonisolated static let maskSVGTargetLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_MASK_SVG_TARGET_LEGACY"] == "1"
        if on || ProcessInfo.processInfo.environment["HYDRADOM_DEBUG"] == "1" {
            print(on ? "[Hydra] SVG mask-image rasterised at its intrinsic size (HYDRADOM_MASK_SVG_TARGET_LEGACY=1)"
                     : "[Hydra] SVG mask-image rasterised for its box")
        }
        return on
    }()

    /// `mask-image` (Masking 1 §7, one layer over the border box).
    private func mask(_ source: CSSMaskSource, rect: CGRect) -> HydraMask? {
        let clip = HydraRoundedRect(rect: HydraRect(rect), radii: nil)
        let tiling = HydraTiling(area: clip, tile: HydraRect(rect), repeatX: false, repeatY: false)
        switch source {
        case .gradient(let g):
            if let spec = g.spec, let hg = Self.gradient(spec, size: rect.size) {
                return HydraMask(source: .gradient(hg), tiling: tiling)
            }
            guard g.colors.count >= 2 else { return nil }
            let locs = g.locations.count == g.colors.count
                ? g.locations : g.colors.indices.map { CGFloat($0) / CGFloat(g.colors.count - 1) }
            let stops = zip(g.colors, locs).map { HydraGradient.Stop(offset: Float($0.1), color: HydraColor(UIColor($0.0))) }
            let hg = HydraGradient(kind: .linear, stops: stops,
                                   start: HydraPoint(x: Float(g.startPoint.x * rect.width), y: Float(g.startPoint.y * rect.height)),
                                   end: HydraPoint(x: Float(g.endPoint.x * rect.width), y: Float(g.endPoint.y * rect.height)))
            return HydraMask(source: .gradient(hg), tiling: tiling)
        case .url(let raw):
            guard let url = resolveURL(raw) else { return nil }
            // An SVG mask is rasterised for the box it covers (device scale), not at its intrinsic size: a 16 px icon
            // in a 24 px box came out blurred, and Metal / CG resampled the small raster differently (a documentation
            // site's icons, ~0.15 px apart). `HYDRADOM_MASK_SVG_TARGET_LEGACY=1` = intrinsic size (before 2026-12-24).
            let isSVG = url.pathExtension.lowercased() == "svg" || url.absoluteString.lowercased().hasPrefix("data:image/svg")
            let target: CGSize? = isSVG && !Self.maskSVGTargetLegacy && rect.width > 0.5 && rect.height > 0.5
                && rect.width.isFinite && rect.height.isFinite ? rect.size : nil
            let entry = imageEntry(url: url, targetSize: target, density: 1, node: nil)
            return HydraMask(source: .image(entry.id), tiling: tiling)
        }
    }

    // MARK: Replaced content

    private func paintReplacedContent(_ node: HNode, style raw: ResolvedStyle, rect: CGRect) {
        let tag = node.tagName ?? ""
        let style = paintStyle(node, raw)
        let content = Self.box(rect, style, .contentBox)
        switch tag {
        case "img":
            paintImageElement(node, style: style, rect: rect, content: content)
        case "embed", "object":
            if tag == "object", !StyleResolver.objectIsReplaced(node) { break }
            if StyleResolver.embeddedResourceIsImage(node) {
                paintImageElement(node, style: style, rect: rect, content: content)
            }
        case "input":
            let type = (node.attributes["type"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if type == "image" {
                paintImageElement(node, style: style, rect: rect, content: content)
            } else {
                paintInput(node, style: style, rect: rect, content: content, type: type)
            }
        case "select": paintSelect(node, style: style, rect: rect, content: content)
        case "textarea":
            paintTextarea(node, style: style, content: content)
            // The field edge `renderTextarea` adds (`ThemedFieldChromeView`); HydraFormControlsParity.
            if !HydraFormControlsParity.legacy, style.nativeControlLook { paintFieldChrome(node, rect: rect) }
        case "progress", "meter": paintMeter(node, rect: rect)
        case "hr":
            if style.backgroundColor == nil {
                commands.append(.fillRect(rect: HydraRect(rect), color: HydraColor(UIColor.separator), radii: nil))
            }
        case "svg": paintSVG(node, style: style, rect: rect)
        case "canvas":
            // The bitmap lives in `CanvasBitmapStore` (main actor): the host fills it in.
            canvasPatches.append(HydraCanvasPatch(commandIndex: commands.count, node: node, content: content,
                                                  fit: style.objectFit, position: style.objectPosition))
            commands.append(.canvas(HydraReplacedDraw(nodeID: node.id.uuidString, imageID: nil, rect: HydraRect(content),
                                                      clip: HydraRoundedRect(rect: HydraRect(content), radii: nil))))
        case "video":
            commands.append(.video(HydraReplacedDraw(nodeID: node.id.uuidString, imageID: nil, rect: HydraRect(content),
                                                     clip: nil)))
        case "audio" where !Self.audioControlsLegacy && node.attributes["controls"] != nil:
            // `<audio controls>`: the host's native controls bar, as the UIKit renderer's MediaElementView(isVideo: false)
            // (the box is the UA sheet's 200×25 / WebKit iOS). A `.video` draw: the host places the overlay (its own
            // MediaElementView knows the element is audio) and Metal cuts the hole. `HYDRADOM_AUDIO_CONTROLS_LEGACY=1`: none.
            commands.append(.video(HydraReplacedDraw(nodeID: node.id.uuidString, imageID: nil, rect: HydraRect(content),
                                                     clip: nil)))
        case "iframe":
            paintFrame(node, content: content)
        default:
            break
        }
        // Generated Content 3 §1: an element replaced by its `content` image.
        if let replacement = style.contentReplacementURL, let url = resolveURL(replacement) {
            let entry = imageEntry(url: url, targetSize: nil, density: 1, node: nil)
            commands.append(.image(HydraImageDraw(imageID: entry.id, src: nil, dest: HydraRect(content), tiling: nil,
                                                  clip: nil, rendering: nil, objectFit: "fill", blend: nil, opacity: nil)))
        }
        // An `inside` bullet marker box (an empty inline-block the formatter placed).
        if node.tagName == PseudoElementStore.tagName,
           let shape = node.attributes["data-rn-marker-shape"], !shape.isEmpty {
            paintBullet(shape: shape, box: rect, ascent: markerAscent(style), color: UIColor(style.color ?? .black))
        }
    }

    /// `ObjectFitImageView.layoutSubviews` (Images 3 §5.5).
    static func objectFit(natural: CGSize, box: CGRect, fit: CSSObjectFit, position: CSSBackgroundPosition) -> CGRect {
        guard natural.width > 0, natural.height > 0, box.width > 0, box.height > 0 else { return box }
        let fitted: CGSize
        switch fit {
        case .fill: return box
        case .contain:
            let s = min(box.width / natural.width, box.height / natural.height)
            fitted = CGSize(width: natural.width * s, height: natural.height * s)
        case .cover:
            let s = max(box.width / natural.width, box.height / natural.height)
            fitted = CGSize(width: natural.width * s, height: natural.height * s)
        case .scaleDown:
            let s = min(min(box.width / natural.width, box.height / natural.height), 1)
            fitted = CGSize(width: natural.width * s, height: natural.height * s)
        case .none:
            fitted = natural
        }
        let ox = position.resolveX(container: box.width, image: fitted.width)
        let oy = position.resolveY(container: box.height, image: fitted.height)
        return CGRect(x: box.minX + ox, y: box.minY + oy, width: fitted.width, height: fitted.height)
    }

    private func paintImageElement(_ node: HNode, style: ResolvedStyle, rect: CGRect, content: CGRect) {
        let priorCurrentSource = node.attributes["__currentsrc"]   // before this build's write below
        let selection: ImageSourceResolver.Selection?
        switch node.tagName {
        case "object":
            selection = node.attributes["data"].flatMap { resolveURL($0) }.map { ImageSourceResolver.Selection(url: $0, density: 1) }
        case "embed":
            selection = node.attributes["src"].flatMap { resolveURL($0) }.map { ImageSourceResolver.Selection(url: $0, density: 1) }
        default:
            selection = ImageSourceResolver.selectImageSource(for: node, viewport: viewport, baseURL: resourceBaseURL ?? baseURL)
        }
        if node.tagName == "img" {
            // A DOM write: applied on main by the host (the builder runs off main).
            let current = selection?.url.absoluteString ?? ""
            if node.attributes["__currentsrc"] != current { noteWrite(node, "__currentsrc", current) }
        }
        #if !os(watchOS)
        // A failed load / no source: the outline, broken-image icon and alt text (HydraBrokenImage.swift).
        if node.tagName == "img", !HydraBrokenImage.legacy {
            let failed = node.attributes[CSSLayoutEngine.imageErrorAttribute] != nil
                && (selection == nil || priorCurrentSource == selection?.url.absoluteString)
            if selection == nil || failed {
                paintImageFallback(node, style: style, rect: rect, content: content, failed: failed)
                return
            }
        }
        #endif
        guard let selection else { return }
        let target: CGSize? = (rect.width > 0.5 && rect.height > 0.5 && rect.width.isFinite && rect.height.isFinite)
            ? rect.size : nil
        let lazy = node.tagName == "img" && node.attributes["loading"]?.lowercased() == "lazy" && rect.minY.isFinite
        let entry = imageEntry(url: selection.url, targetSize: target, density: selection.density, node: node,
                               lazyRect: lazy ? rect : nil, rect: rect.minY.isFinite && rect.maxY.isFinite ? rect : nil)
        let d = CGFloat(selection.density > 0 ? selection.density : 1)
        let inner = Self.radii(Self.corners(rect, style, .contentBox))
        let fit = style.objectFit, position = style.objectPosition
        let pixelated = style.imageRendering.usesNearestNeighbour
        let id = entry.id
        emitImageDraw(entry, visibilityRect: rect) { natural in
            let corrected = CGSize(width: natural.width / d, height: natural.height / d)
            let dest = Self.objectFit(natural: corrected, box: content, fit: fit, position: position)
            return .image(HydraImageDraw(
                imageID: id, src: nil, dest: HydraRect(dest), tiling: nil,
                clip: HydraRoundedRect(rect: HydraRect(content), radii: inner),
                rendering: pixelated ? "pixelated" : nil,
                objectFit: "\(fit)", blend: nil, opacity: nil))
        }
    }

    #if !os(watchOS)
    /// The browser app `UIKitNodeRenderer.imageFallback` + `ImageFallbackView.draw` (HydraBrokenImage.swift), as an
    /// image entry.
    private func paintImageFallback(_ node: HNode, style: ResolvedStyle, rect: CGRect, content: CGRect, failed: Bool) {
        guard rect.width.isFinite, rect.height.isFinite, rect.width > 2, rect.height > 2 else { return }
        let insets = UIEdgeInsets(top: content.minY - rect.minY, left: content.minX - rect.minX,
                                  bottom: rect.maxY - content.maxY, right: rect.maxX - content.maxX)
        let alt = node.attributes["alt"] ?? ""
        let font = alt.isEmpty ? nil : CoreTextMeasurer.resolvedFace(style, size: max(0.01, style.fontSize ?? 16)).font
        let color = UIColor(style.color ?? .black)
        let key = "broken|\(failed)|\(rect.width)x\(rect.height)|\(insets.top),\(insets.left),\(insets.bottom),\(insets.right)|\(alt)|\(font.map { "\($0.fontName) \($0.pointSize)" } ?? "")|\(color)|\(scale)"
        var id = imageIDs[key]
        if id == nil || resources.images[id!] == nil {
            guard let img = HydraBrokenImage.raster(size: rect.size, insets: insets, failed: failed, alt: alt, font: font,
                                                    color: color, scale: scale) else { return }
            let newID = images.count
            imageIDs[key] = newID
            images.append(HydraImageEntry(id: newID, kind: .image, url: nil, pixelWidth: img.width, pixelHeight: img.height,
                                          naturalSize: HydraSize(rect.size), decoded: true))
            resources.images[newID] = img
            id = newID
        }
        if HydraBrokenImage.debug { print("[HydraBroken] \(failed ? "failed" : "no source") <img> \(Int(rect.width))x\(Int(rect.height)) alt=\(alt.prefix(30))") }
        commands.append(.image(HydraImageDraw(imageID: id!, src: nil, dest: HydraRect(rect), tiling: nil, clip: nil)))
    }
    #endif

    // MARK: Images

    private struct ImageRef {
        let id: Int; let key: String; let natural: CGSize?
        /// Not decoded at this size yet, but the same URL is decoded at another size (a box that
        /// resized): drawn with that bitmap until the new one lands (`emitImageDraw`).
        var standIn: (cg: CGImage, natural: CGSize)? = nil
    }

    /// `HYDRADOM_IMAGE_STANDIN=0`: an image whose box resized is a blank placeholder until its decode at the new size
    /// lands, as before retail page fix (A/B).
    nonisolated static let imageStandInEnabled =
        ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_STANDIN"] != "0"

    /// Retail page fix: a decoded bitmap of `url` at any size — an earlier entry of this list, or one the host retains
    /// — for an image whose current size is not decoded yet. Images are decoded at their box's device size (`url|WxH`
    /// keys), so every resize of a box (an aspect placeholder replaced by the real ratio, a carousel measured again)
    /// made a new key and blanked the image until the new decode landed: the "images disappear and come back" flashes.
    /// Browsers keep drawing the old bitmap.
    private func standInBitmap(for source: RenderImagePipeline.Source) -> (cg: CGImage, natural: CGSize)? {
        guard Self.imageStandInEnabled else { return nil }
        for e in images.reversed() where e.decoded && imageSources[e.id] == source {
            if let cg = resources.images[e.id] { return (cg, e.naturalSize.cg) }
        }
        let prefix = source.cacheID + "|"
        for (k, loaded) in input.retainedImages where k.hasPrefix(prefix) {
            if let cg = loaded.image.cgImage { return (cg, loaded.image.size) }
        }
        return nil
    }

    private func resolveURL(_ raw: String) -> URL? {
        if raw.lowercased().hasPrefix("data:") { return ImageSourceResolver.normalizedDataURL(raw) }
        if let absolute = URL(string: raw), absolute.scheme != nil { return absolute }
        if let base = resourceBaseURL ?? baseURL { return URL(string: raw, relativeTo: base)?.absoluteURL }
        return URL(string: raw)
    }

    /// The image table entry for `url` (decoded from the pipeline's memory cache
    /// when it is there, else a pending load).
    private func imageEntry(url: URL, targetSize: CGSize?, density: Double, node: HNode?,
                            lazyRect: CGRect? = nil, rect: CGRect? = nil) -> ImageRef {
        let isSVG = url.pathExtension.lowercased() == "svg" || url.absoluteString.lowercased().hasPrefix("data:image/svg")
        let source = RenderImagePipeline.Source(url, node: node)
        let target = targetSize
        let key = Self.imageKey(source, target)
        let hit = input.retainedImages[key] ?? RenderImagePipeline.cached(source: source, targetSize: target)
        if let node, let hit { noteDecoded(node, hit, density, source) }
        if let id = imageIDs[key] {
            if input.farImageIDs.contains(id) {
                // Released by the host (far from the viewport): drawn without a bitmap until it is near.
                return ImageRef(id: id, key: key, natural: images[id].pixelWidth > 0 ? images[id].naturalSize.cg : nil)
            }
            if !images[id].decoded, let hit, let cg = hit.image.cgImage {
                // Decoded since an earlier build of this page (persistent table).
                images[id].pixelWidth = cg.width
                images[id].pixelHeight = cg.height
                images[id].naturalSize = HydraSize(hit.image.size)
                images[id].decoded = true
                resources.images[id] = cg
            }
            if hit == nil {
                if !layerRecords.isEmpty {
                    layerRecords[layerRecords.count - 1].pendingImages.append(.init(source: source, target: target))
                }
                if pendingImageKeys.insert(key + "|" + (node?.id.uuidString ?? "")).inserted {
                    requestImage(HydraImageRequest(source: source, targetSize: target, density: density, node: node,
                                                   lazyRect: lazyRect, rect: rect))
                }
            }
            if images[id].decoded { return ImageRef(id: id, key: key, natural: images[id].naturalSize.cg) }
            return ImageRef(id: id, key: key, natural: nil, standIn: standInBitmap(for: source))
        }
        let id = images.count
        imageIDs[key] = id
        imageSources[id] = source
        var entry = HydraImageEntry(id: id, kind: isSVG ? .svgImage : .image, url: url.absoluteString)
        if let hit, let cg = hit.image.cgImage {
            entry.pixelWidth = cg.width
            entry.pixelHeight = cg.height
            entry.naturalSize = HydraSize(hit.image.size)
            entry.decoded = true
            resources.images[id] = cg
        } else {
            if !layerRecords.isEmpty {
                layerRecords[layerRecords.count - 1].pendingImages.append(.init(source: source, target: target))
            }
            if pendingImageKeys.insert(key + "|" + (node?.id.uuidString ?? "")).inserted {
                requestImage(HydraImageRequest(source: source, targetSize: target, density: density, node: node,
                                               lazyRect: lazyRect, rect: rect))
            }
        }
        _ = isSVG
        let standIn = entry.decoded ? nil : standInBitmap(for: source)
        images.append(entry)
        return ImageRef(id: id, key: key, natural: entry.decoded ? entry.naturalSize.cg : nil, standIn: standIn)
    }

    /// Emits `make(natural)` now, or — the image is not decoded yet — a placeholder
    /// the host replaces in place when the bitmap lands (`HydraImagePatch`).
    private func emitImageDraw(_ entry: ImageRef, visibilityRect: CGRect? = nil,
                               _ make: @escaping (CGSize) -> HydraCommand?) {
        if let natural = entry.natural {
            if let c = make(natural) { commands.append(c) }
            return
        }
        imagePatches[entry.key, default: []].append(HydraImagePatch(commandIndex: commands.count,
                                                                  visibilityRect: visibilityRect, make: make))
        // A stand-in (the same image at another size) is drawn now under the entry's id; the
        // landing replaces the bitmap and the command in place like any placeholder.
        if let standIn = entry.standIn, let c = make(standIn.natural), case .image = c {
            resources.images[entry.id] = standIn.cg
            commands.append(c)
            return
        }
        commands.append(.image(HydraImageDraw(imageID: entry.id, src: nil, dest: .zero, tiling: nil, clip: nil)))
    }

    // MARK: Inline content (Inline 3; `InlineTextPainter`)

    private func paintInlineRun(owner: HNode, nodes allNodes: [HNode]) {
        let nodes = allNodes.contains(where: { $0.nodeType == .element && styleMap[$0.id]?.style.isSkippedContent == true })
            ? allNodes.filter { !($0.nodeType == .element && styleMap[$0.id]?.style.isSkippedContent == true) }
            : allNodes
        guard !nodes.isEmpty else { return }
        if let scopeRoot = scopeRoots.last {
            setChain(clipChain(of: owner, scopeRoot: scopeRoot, includeSelf: true))
        }
        // Inline boxes' decorations per line fragment, then the text.
        var inlineElements: [HNode] = []
        var stack: [HNode] = nodes.reversed()
        while let node = stack.popLast() {
            guard node.nodeType == .element else { continue }
            guard let style = styleMap[node.id]?.style, style.display != .none else { continue }
            if isOutOfFlow(style) { continue }
            if InlineTextPainter.isAtomicInRun(node, style: style)
                || InlineTextPainter.isFloatInRun(node, style: style, styleMap: styleMap) { continue }
            // Atomic inline-level boxes (inline-flex/-grid/-table, replaced) paint as atomics.
            if style.display != .inline || RenderRules.replacedInlineTags.contains(node.tagName ?? "") { continue }
            for child in PseudoElementStore.shared.flowChildren(of: node).reversed() where child.nodeType == .element {
                stack.append(child)
            }
            inlineElements.append(node)
            guard let boxes = hints.inlinePaintBoxes[node.id], !boxes.isEmpty, style.visibility == .visible,
                  Self.inlineBoxNeedsDecoration(style) else { continue }
            for (k, box) in boxes.enumerated() where box.width > 0.5 && box.height > 0.5 {
                paintDecorations(node, style: style, rect: box, fragment: (k, boxes.count))
            }
        }
        // The text, exactly as `InlineTextRunView` would draw it (`makeRun`: no view).
        let painter = InlineTextPainter(styleMap: styleMap, rects: rects, fragmentRects: hints.fragmentRects,
                                        inlinePaintBoxes: hints.inlinePaintBoxes)
        let runRect = inlineRunRect(nodes)
        if let cull = input.cull, viewportLayerDepth == 0, let r = runRect, !r.intersects(cull) {
            // Watch first paint: not shaped (see `Input.cull`).
        } else {
            let t0 = CFAbsoluteTimeGetCurrent()
            // Mostly CoreText work: the task's hold of the tree's lock is given up meanwhile, so other threads may
            // read (Just tree; its own reads lock per call). A plain call on DOMNode.
            let run = owner.outsideReadBatch {
                painter.makeRun(nodes: nodes, owner: owner, runRect: runRect, origin: .zero, scale: scale)
            }
            stats.textMs += (CFAbsoluteTimeGetCurrent() - t0) * 1000
            stats.textRuns += 1
            if let run { emitTextRun(run, owner: owner, inlineElements: inlineElements) }
        }
        // Hit regions of the inline boxes (one per line fragment), on top of the text. A `visibility: hidden` inline
        // box is not a hit-test target (CSS 2.2 §11.2: invisible boxes still affect layout but are not hit; its visible
        // descendants are, as block boxes are in `paintBox`) — a retail site's PLP price spans under `sui-invisible`
        // took the product taps.
        for el in inlineElements {
            guard let style = styleMap[el.id]?.style, style.pointerEvents != .none, style.visibility == .visible else { continue }
            nodesByID[el.id.uuidString] = el
            let frags = hints.inlinePaintBoxes[el.id] ?? hints.fragmentRects[el.id] ?? rects[el.id].map { [$0] } ?? []
            for f in frags where f.width > 0 && f.height > 0 {
                commands.append(.hitRegion(HydraHitRegion(nodeID: el.id.uuidString, rect: HydraRect(f), href: href(of: el))))
            }
        }
        // Atomic inline-level boxes nested in the run (`UIKitRenderView.atomicInlineDescendants`:
        // replaced boxes, boxes the formatter lays out whole, and box-generating
        // non-inline boxes with no text), then its top-level inline-block members.
        var atomics: [HNode] = []
        var seen = Set<UUID>()
        var walk: [(HNode, Bool)] = []
        for n in nodes.reversed() { walk.append((n, true)) }
        while let (n, isRunRoot) = walk.popLast() {
            guard n.nodeType == .element else { continue }
            let st = styleMap[n.id]?.style
            if isRunRoot, let st, isOutOfFlow(st) { continue }
            let display = st?.display ?? .inline
            if display == .none { continue }
            if isRunRoot && display == .inlineBlock { continue }
            let tag = n.tagName?.lowercased() ?? ""
            let replaced = RenderRules.replacedInlineTags.contains(tag) && (tag != "object" || StyleResolver.objectIsReplaced(n))
            let ownBox = st.map { InlineTextPainter.isAtomicInRun(n, style: $0) || InlineTextPainter.isFloatInRun(n, style: $0, styleMap: styleMap) } ?? false
            let qualifies = replaced || ownBox || (display != .inline && !Self.subtreeHasText(n))
            if qualifies, let r = rects[n.id], replaced || (r.width > 0.01 && r.height > 0.01) {
                if seen.insert(n.id).inserted { atomics.append(n) }
                continue
            }
            for c in PseudoElementStore.shared.flowChildren(of: n).reversed() { walk.append((c, false)) }
        }
        for n in nodes where n.nodeType == .element {
            guard let st = styleMap[n.id]?.style, st.display == .inlineBlock, !isOutOfFlow(st) else { continue }
            if seen.insert(n.id).inserted { atomics.append(n) }
        }
        var list: [Task] = []
        for a in atomics {
            guard let st = styleMap[a.id]?.style else { continue }
            if isLayer(a, st) { continue }
            if isFloat(a, st) { list.append(.atomic(a)); continue }
            list.append(.atomic(a))
        }
        push(list)
    }

    /// `UIKitRenderView.subtreeHasText`: any non-white-space text below `node` (256 nodes).
    private static func subtreeHasText(_ node: HNode) -> Bool {
        var stack = node.flatTreeChildren
        var seen = 0
        while let current = stack.popLast(), seen < 256 {
            seen += 1
            if current.nodeType == .text, let text = current.textContent, !isHTMLWhitespaceOnly(text) { return true }
            stack.append(contentsOf: current.flatTreeChildren)
        }
        return false
    }

    private static func inlineBoxNeedsDecoration(_ style: ResolvedStyle) -> Bool {
        if style.backgroundColor != nil { return true }
        if !style.resolvedBackgroundLayers.isEmpty { return true }
        if style.boxShadow != nil || !style.boxShadows.isEmpty { return true }
        let b = style.border
        if b.width > 0 && b.style != "none" { return true }
        if (b.topWidth ?? 0) > 0 || (b.rightWidth ?? 0) > 0 || (b.bottomWidth ?? 0) > 0 || (b.leftWidth ?? 0) > 0 { return true }
        return false
    }

    private func inlineRunRect(_ nodes: [HNode]) -> CGRect? {
        for node in nodes { if let f = hints.runFrames[node.id] { return f } }
        for node in nodes { if let f = rects[node.id] { return f } }
        return nil
    }

    /// The pieces and decoration lines of one run view, in `InlineTextRunView.paint` order.
    private func emitTextRun(_ view: InlineTextRun, owner: HNode, inlineElements: [HNode] = []) {
        let origin = view.frame.origin
        // `background-clip: text` on an inline box of the run (a social site's gradient span): its background, per line
        // fragment, through the run's glyph outlines (the UIKit renderer's `inlineClipTextBackground`).
        if clipTextBox(for: owner) == nil {
            var runs: [HydraGlyphRun]? = nil
            for el in inlineElements {
                guard let style = styleMap[el.id]?.style, style.backgroundClips.contains(.text),
                      let boxes = hints.inlinePaintBoxes[el.id], !boxes.isEmpty else { continue }
                let paint = paintStyle(el, style)
                let layers = paint.resolvedBackgroundLayers.filter { $0.clip == .text }
                let color = paint.backgroundColorClip == .text ? paint.backgroundColor : nil
                guard !layers.isEmpty || color != nil else { continue }
                if runs == nil {
                    runs = view.pieces.flatMap {
                        glyphRuns($0.line, origin: CGPoint(x: origin.x + $0.origin.x, y: origin.y + $0.origin.y), forClip: true)
                    }
                }
                guard let glyphs = runs, !glyphs.isEmpty else { break }
                touch(el.id)
                commands.append(.beginLayer(HydraLayer(nodeID: el.id.uuidString, clip: .glyphs(glyphs))))
                for box in boxes where box.width > 0 && box.height > 0 {
                    if let bg = color { commands.append(.fillRect(rect: HydraRect(box), color: HydraColor(UIColor(bg)), radii: nil)) }
                    for layer in layers.reversed() {
                        var l = layer
                        l.clip = .borderBox
                        emitBackgroundLayer(l, node: el, style: paint, rect: box)
                    }
                }
                commands.append(.endLayer)
            }
        }
        // `background-clip: text`: the box's background through the glyph outlines.
        if let clipBox = clipTextBox(for: owner) {
            var runs: [HydraGlyphRun] = []
            for piece in view.pieces {
                runs += glyphRuns(piece.line, origin: CGPoint(x: origin.x + piece.origin.x, y: origin.y + piece.origin.y),
                                  forClip: true)
            }
            if !runs.isEmpty {
                commands.append(.beginLayer(HydraLayer(nodeID: clipBox.node.id.uuidString, clip: .glyphs(runs))))
                let style = paintStyle(clipBox.node, clipBox.style)
                if let bg = style.backgroundColor, style.backgroundColorClip == .text {
                    commands.append(.fillRect(rect: HydraRect(clipBox.rect), color: HydraColor(UIColor(bg)), radii: nil))
                }
                for layer in style.resolvedBackgroundLayers.reversed() where layer.clip == .text {
                    var l = layer
                    l.clip = .borderBox
                    emitBackgroundLayer(l, node: clipBox.node, style: style, rect: clipBox.rect)
                }
                commands.append(.endLayer)
            }
        }
        var byPiece: [Int: [InlineTextDecoration]] = [:]
        var loose: [InlineTextDecoration] = []
        for d in view.decorations {
            if d.piece >= 0 && d.piece < view.pieces.count { byPiece[d.piece, default: []].append(d) } else { loose.append(d) }
        }
        for (i, piece) in view.pieces.enumerated() {
            let decs = byPiece[i] ?? []
            for d in decs where !d.overText { emitDecoration(d, origin: origin) }
            for run in glyphRuns(piece.line, origin: CGPoint(x: origin.x + piece.origin.x, y: origin.y + piece.origin.y),
                                 forClip: false) {
                commands.append(.glyphRun(run))
            }
            for d in decs where d.overText { emitDecoration(d, origin: origin) }
        }
        for d in loose { emitDecoration(d, origin: origin) }
    }

    /// The nearest box at or above `owner` with a background clipped to text.
    private func clipTextBox(for owner: HNode) -> (node: HNode, style: ResolvedStyle, rect: CGRect)? {
        var node: HNode? = owner
        var hops = 0
        while let n = node, hops < 16 {
            if let style = styleMap[n.id]?.style, style.backgroundClips.contains(.text) {
                let hasLayer = style.resolvedBackgroundLayers.contains { $0.clip == .text }
                let hasColor = style.backgroundColor != nil && style.backgroundColorClip == .text
                if hasLayer || hasColor {
                    touch(n.id)
                    guard let rect = rects[n.id], rect.width > 0, rect.height > 0 else { return nil }
                    return (n, style, rect)
                }
            }
            node = n.parent
            hops += 1
        }
        return nil
    }

    private func emitDecoration(_ d: InlineTextDecoration, origin: CGPoint) {
        var out = HydraDecoration(color: HydraColor(cg: d.color))
        switch d.shape {
        case .rects(let rs):
            out.rects = rs.map { HydraRect($0.offsetBy(dx: origin.x, dy: origin.y)) }
        case .stroke(let path, let width, let dash):
            var t = CGAffineTransform(translationX: origin.x, y: origin.y)
            out.path = path.copy(using: &t).map { HydraPath($0) }
            out.strokeWidth = Float(width)
            out.dash = dash.isEmpty ? nil : dash.map { Float($0) }
        }
        if let clip = d.clip { out.clipRects = clip.map { HydraRect($0.offsetBy(dx: origin.x, dy: origin.y)) } }
        if !d.shadows.isEmpty { out.shadows = d.shadows.map { HydraShadow($0) } }
        commands.append(.decoration(out))
    }

    /// The glyph runs of a CoreText line drawn with its pen at `origin` (baseline left).
    private func glyphRuns(_ line: CTLine, origin: CGPoint, forClip: Bool) -> [HydraGlyphRun] {
        var out: [HydraGlyphRun] = []
        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            let n = CTRunGetGlyphCount(run)
            guard n > 0 else { continue }
            let attrs = CTRunGetAttributes(run) as NSDictionary
            guard let fontRef = attrs[kCTFontAttributeName] else { continue }
            let font = fontRef as! CTFont
            var glyphs = [CGGlyph](repeating: 0, count: n)
            var pos = [CGPoint](repeating: .zero, count: n)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &pos)
            var fill: HydraColor? = .black
            if let c = attrs[kCTForegroundColorAttributeName] {
                fill = HydraColor(cg: c as! CGColor)
            } else if let c = attrs[NSAttributedString.Key.foregroundColor.rawValue] as? UIColor {
                fill = HydraColor(c)
            }
            var strokeWidth: Float?
            var strokeColor: HydraColor?
            if let w = (attrs[kCTStrokeWidthAttributeName] as? NSNumber)?.doubleValue, w != 0 {
                strokeWidth = Float(abs(w) / 100 * Double(CTFontGetSize(font)))
                if let sc = attrs[kCTStrokeColorAttributeName] { strokeColor = HydraColor(cg: sc as! CGColor) } else { strokeColor = fill }
                if w > 0 { fill = nil }   // positive: stroke only
            }
            var shadows: [HydraShadow]?
            if let list = attrs[InlineTextShadowList.shadowKey] as? InlineTextShadowList, !list.shadows.isEmpty {
                shadows = list.shadows.map { HydraShadow($0) }
            }
            if !forClip {
                let fillVisible = (fill?.a ?? 0) > 0
                let strokeVisible = (strokeColor?.a ?? 0) > 0 && (strokeWidth ?? 0) > 0
                if !fillVisible && !strokeVisible && shadows == nil { continue }
            }
            let fontID = fontEntry(font)
            var flat: [Float] = []
            flat.reserveCapacity(n * 2)
            for p in pos { flat.append(Float(p.x)); flat.append(Float(-p.y)) }
            let matrix = CTFontGetMatrix(font)
            let traits = CTFontGetSymbolicTraits(font)
            let text = forClip ? nil : glyphText(run, attrs: attrs, font: font, count: n)
            out.append(HydraGlyphRun(
                fontID: fontID, size: Float(CTFontGetSize(font)), syntheticBold: nil,
                skew: matrix.c != 0 ? Float(-matrix.c) : nil,
                origin: HydraPoint(origin), glyphs: glyphs.map { UInt16($0) }, positions: flat,
                fill: forClip ? .black : fill, strokeWidth: forClip ? nil : strokeWidth,
                strokeColor: forClip ? nil : strokeColor, shadows: forClip ? nil : shadows,
                hasColorGlyphs: traits.contains(.traitColorGlyphs) ? true : nil, text: text))
        }
        return out
    }

    /// The run's characters for text selection (`InlineTextSource` on the run's attributes; nil without one).
    private func glyphText(_ run: CTRun, attrs: NSDictionary, font: CTFont, count n: Int) -> HydraGlyphText? {
        guard !InlineTextSource.legacy, let src = attrs[InlineTextSource.key.rawValue] as? InlineTextSource else { return nil }
        let sr = CTRunGetStringRange(run)
        let start = sr.location - src.itemStart
        let lo = max(0, start), hi = min(src.itemText.length, start + sr.length)
        guard hi > lo else { return nil }
        var idx = [CFIndex](repeating: 0, count: n)
        CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &idx)
        let width = CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil)
        let id = src.node.id.uuidString
        textNodesByID[id] = src.node
        return HydraGlyphText(node: id, start: Int32(lo), chars: src.itemText.substring(with: NSRange(location: lo, length: hi - lo)),
                              indices: idx.map { Int32($0 - sr.location - (lo - start)) }, width: Float(width),
                              ascent: Float(CTFontGetAscent(font)), descent: Float(CTFontGetDescent(font)),
                              selectable: src.selectable ? nil : false)
    }

    private func fontEntry(_ font: CTFont) -> Int {
        let ps = CTFontCopyPostScriptName(font) as String
        let size = CTFontGetSize(font)
        var variations: [String: Float]?
        if let v = CTFontCopyVariation(font) as? [NSNumber: NSNumber], !v.isEmpty {
            var out: [String: Float] = [:]
            for (k, val) in v {
                let tag = k.uint32Value
                let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((tag >> $0) & 0xFF))) }
                out[String(chars)] = val.floatValue
            }
            variations = out
        }
        let m = CTFontGetMatrix(font)
        // The face's data, not only its PostScript name: web fonts share names (a social site's popular-symbols,
        // lite-glyphs-outlined and -filled are all "Lite-Glyphs"; a search site subsets too), and one id for both drew
        // glyph 99 of the first loaded file for every one of them — the wrong icons on a social site's action rows.
        let graphics = CTFontCopyGraphicsFont(font, nil)
        let key = "\(ps)#\(UInt(bitPattern: Unmanaged.passUnretained(graphics).toOpaque()))|\(size)|\(variations.map { $0.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",") } ?? "")|\(m.a),\(m.b),\(m.c),\(m.d)"
        if let id = fontIDs[key] { return id }
        let id = fonts.count
        fontIDs[key] = id
        let traits = CTFontGetSymbolicTraits(font)
        let weightTrait = (CTFontCopyTraits(font) as NSDictionary)[kCTFontWeightTrait] as? NSNumber
        fonts.append(HydraFontFace(id: id, postScriptName: ps, family: CTFontCopyFamilyName(font) as String,
                                   weight: Float(Self.cssWeight(weightTrait?.doubleValue ?? 0)),
                                   italic: traits.contains(.traitItalic), variations: variations,
                                   url: nil))
        resources.fonts[id] = font
        return id
    }

    /// CoreText weight trait (-1…1) → CSS weight.
    private static func cssWeight(_ t: Double) -> Double {
        let table: [(Double, Double)] = [(-0.8, 100), (-0.6, 200), (-0.4, 300), (0, 400), (0.23, 500), (0.3, 600), (0.4, 700), (0.56, 800), (0.62, 900)]
        var best = 400.0, d = Double.infinity
        for (k, v) in table where abs(k - t) < d { d = abs(k - t); best = v }
        return best
    }

    // MARK: Outlines (UI 4 §3)

    private func paintOutlines(_ nodes: [HNode]) {
        for node in nodes {
            guard let style = styleMap[node.id]?.style, let rect = rects[node.id] else { continue }
            if let scopeRoot = scopeRoots.last { setChain(clipChain(of: node, scopeRoot: scopeRoot, includeSelf: false)) }
            let o = style.outline
            let auto = o.style == "auto"
            let width = auto ? 1 : o.width
            let color = auto ? UIColor(red: 128 / 255, green: 195 / 255, blue: 1, alpha: 1) : UIColor(o.color ?? style.color ?? .black)
            let used = CSSBorderPainter.usedOuterCorners(style.borderRadius, in: rect)
            commands.append(.outline(HydraOutline(rect: HydraRect(rect), radii: Self.radii(used), width: Float(width),
                                                  offset: Float(o.offset),
                                                  style: HydraBorderStyle(rawValue: auto ? "solid" : o.style) ?? .solid,
                                                  color: HydraColor(color))))
        }
    }

    // MARK: Top layer

    /// A top-layer element's `::backdrop` (CSS Position 4 §3.2): a viewport-fixed box under it, filled with its
    /// colour. A modal dialog's backdrop takes the taps (they target the dialog, as WebKit's `::backdrop`), so the
    /// page under it is inert to touch; a popover's has `pointer-events: none` (WebKit html.css).
    private func emitBackdrop(_ node: HNode) {
        let rect = CGRect(x: 0, y: 0, width: CGFloat(viewport.width), height: CGFloat(viewport.height))
        let color = HydraTopLayer.backdropColor(of: node)
        let modal = HydraTopLayer.kind(node) == "modal"
        guard color != nil || modal else { return }
        var layer = HydraLayer()
        layer.fixed = true
        commands.append(.beginLayer(layer))
        if let color { commands.append(.fillRect(rect: HydraRect(rect), color: HydraColor(color), radii: nil)) }
        if modal {
            nodesByID[node.id.uuidString] = node
            commands.append(.hitRegion(HydraHitRegion(nodeID: node.id.uuidString, rect: HydraRect(rect), href: nil)))
        }
        commands.append(.endLayer)
    }

    // MARK: Hit regions

    private func emitHitRegion(_ node: HNode, rect: CGRect, style: ResolvedStyle) {
        guard style.pointerEvents != .none, rect.width > 0, rect.height > 0 else { return }
        commands.append(.hitRegion(HydraHitRegion(nodeID: node.id.uuidString, rect: HydraRect(rect), href: href(of: node))))
    }

    /// Resolved URL of the nearest `<a href>` at or above `node`.
    private func href(of node: HNode) -> String? {
        if let cached = hrefCache[node.id] { touch(cached.owner); return cached.href }
        var out: (href: String?, owner: UUID?) = (nil, nil)
        var cur: HNode? = node
        var hops = 0
        while let c = cur, hops < 256 {
            if let cached = hrefCache[c.id] { out = cached; break }
            if c.tagName == "a", let h = c.attributes["href"]?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty {
                out = (h, c.id)
                break
            }
            cur = c.parent
            hops += 1
        }
        hrefCache[node.id] = out
        touch(out.owner)
        return out.href
    }

    // MARK: - Clip chains (CSS 2.2 §11.1.1, Overflow 3 §3)

    /// One open clip of a scope: the clipping element and whether it was opened as a scroller.
    private struct ClipScope { var chain: [UUID] = []; var scroller: [Bool] = [] }
    private var scopes: [ClipScope] = [ClipScope()]

    private func pushScope() { scopes.append(ClipScope()) }

    private func popScope() {
        setChain([])
        if scopes.count > 1 { scopes.removeLast() }
    }

    /// Opens / closes clip layers so exactly `chain` (outermost first) is open
    /// in the current scope.
    private func setChain(_ chain: [UUID]) {
        var scope = scopes[scopes.count - 1]
        var k = 0
        while k < scope.chain.count, k < chain.count, scope.chain[k] == chain[k] { k += 1 }
        while scope.chain.count > k {
            scope.chain.removeLast()
            commands.append(scope.scroller.removeLast() ? .endScroller : .endLayer)
        }
        for id in chain[k...] {
            guard let node = clipNodes[id] else { continue }
            let isScroller = openClip(node)
            scope.chain.append(id)
            scope.scroller.append(isScroller)
        }
        scopes[scopes.count - 1] = scope
    }

    private var clipNodes: [UUID: HNode] = [:]

    /// Does `node`'s box clip its descendants (overflow ≠ visible, `contain: paint`)?
    /// html/body never do (their overflow goes to the viewport).
    private func clips(_ node: HNode) -> Bool {
        guard let style = styleMap[node.id]?.style, rects[node.id] != nil else { return false }
        let tag = node.tagName
        if tag == "html" || tag == "body" { return false }
        if Self.selfDrawnLeafTags.contains(tag ?? "") { return false }
        return style.clipsOverflowX || style.clipsOverflowY || style.containsPaint
    }

    /// Emits the begin command of `node`'s clip; true when it is a scroller.
    private func openClip(_ node: HNode) -> Bool {
        guard let style = styleMap[node.id]?.style, let rect = rects[node.id] else {
            commands.append(.beginLayer(HydraLayer(nodeID: node.id.uuidString)))
            return false
        }
        let padding = Self.box(rect, style, .paddingBox)
        let radii = Self.radii(Self.corners(rect, style, .paddingBox))
        let (ox, oy) = style.computedOverflow
        let scrollX = ox == .scroll || ox == .auto, scrollY = oy == .scroll || oy == .auto
        if scrollX || scrollY {
            commands.append(.beginScroller(HydraScroller(
                nodeID: node.id.uuidString, frame: HydraRoundedRect(rect: HydraRect(padding), radii: radii),
                contentSize: HydraSize(scrollableSize(node, padding: padding)), offset: .zero)))
            return true
        }
        let clipX = style.clipsOverflowX || style.containsPaint, clipY = style.clipsOverflowY || style.containsPaint
        var r = padding
        let big: CGFloat = 1_000_000
        if !clipX { r = CGRect(x: -big, y: r.minY, width: 2 * big, height: r.height) }
        if !clipY { r = CGRect(x: r.minX, y: -big, width: r.width, height: 2 * big) }
        if clipX && clipY, let radii {
            commands.append(.beginLayer(HydraLayer(nodeID: node.id.uuidString, clip: .roundedRect(HydraRoundedRect(rect: HydraRect(r), radii: radii)))))
        } else {
            commands.append(.beginLayer(HydraLayer(nodeID: node.id.uuidString, clip: .rect(HydraRect(r)))))
        }
        return false
    }

    /// The scrollable overflow of a scroller: its padding box ∪ its descendants' boxes.
    nonisolated static let audioControlsLegacy = ProcessInfo.processInfo.environment["HYDRADOM_AUDIO_CONTROLS_LEGACY"] == "1"
    nonisolated static let overflowTransformsLegacy = ProcessInfo.processInfo.environment["HYDRADOM_OVERFLOW_TRANSFORMS_LEGACY"] == "1"

    private func scrollableSize(_ node: HNode, padding: CGRect) -> CGSize {
        // Scrollable overflow includes transformed boxes' bounds (Overflow 3 §2.2): a social site's Reels pager places
        // every reel with `translate3d(0, n·740px, 0)` in a one-screen wrapper, so without them the scroller had no
        // overflow, got no scroll view and never moved. Descendants of a transformed box move with its translation (2D
        // bounds of the box itself; nested non-translation transforms are approximated).
        // `HYDRADOM_OVERFLOW_TRANSFORMS_LEGACY=1` = layout rects only.
        var maxX = padding.maxX, maxY = padding.maxY
        var stack: [(HNode, CGFloat, CGFloat)] = CSSStackingContext.boxChildren(of: node).map { ($0, 0, 0) }
        var seen = 0
        while let (n, dx, dy) = stack.popLast(), seen < 20_000 {
            seen += 1
            guard n.nodeType == .element else { continue }
            var cdx = dx, cdy = dy
            if let r0 = rects[n.id], r0.maxX.isFinite, r0.maxY.isFinite {
                var r = r0.offsetBy(dx: dx, dy: dy)
                if !Self.overflowTransformsLegacy, let st = styleMap[n.id]?.style, !st.transform.functions.isEmpty,
                   let t = transform(for: n, style: st, rect: r0), t.m.count == 16 {
                    let m = t.m.map { CGFloat($0) }
                    let a = CGAffineTransform(a: m[0], b: m[1], c: m[4], d: m[5], tx: m[12], ty: m[13])
                    r = r0.applying(a).offsetBy(dx: dx, dy: dy)
                    cdx += m[12]; cdy += m[13]
                }
                maxX = max(maxX, r.maxX); maxY = max(maxY, r.maxY)
            }
            stack.append(contentsOf: CSSStackingContext.boxChildren(of: n).map { ($0, cdx, cdy) })
        }
        return CGSize(width: maxX - padding.minX, height: maxY - padding.minY)
    }

    /// The element whose box is `node`'s containing block for clipping purposes
    /// (nil: the initial containing block / the viewport).
    private func containingBlock(_ node: HNode) -> HNode? {
        if HydraTopLayer.isInTopLayer(node) { return nil }   // the top layer's containing block is the viewport
        if let cached = cbCache[node.id] { return cached }
        let style = styleMap[node.id]?.style
        var out: HNode?
        switch style?.position ?? .static {
        case .fixed:
            var a = parentElement(node)
            while let p = a {
                if let ps = styleMap[p.id]?.style, ps.establishesFixedContainingBlock { out = p; break }
                a = parentElement(p)
            }
        case .absolute:
            var a = parentElement(node)
            while let p = a {
                if let ps = styleMap[p.id]?.style, ps.position != .static || ps.establishesFixedContainingBlock {
                    out = p; break
                }
                a = parentElement(p)
            }
        default:
            out = parentElement(node)
        }
        cbCache[node.id] = out
        return out
    }

    /// The clipping boxes between `node` and `scopeRoot` (inclusive) along the
    /// containing-block chain, outermost first. `includeSelf`: `node`'s own clip
    /// (its content is being painted).
    private func clipChain(of node: HNode, scopeRoot: HNode, includeSelf: Bool) -> [UUID] {
        var out: [UUID] = []
        if includeSelf {
            if node == scopeRoot || isAncestor(scopeRoot, of: node) {
                if clips(node) { out.append(node.id); clipNodes[node.id] = node }
            }
        }
        if node == scopeRoot { return out.reversed() }
        var cur = node
        var hops = 0
        while hops < 4096 {
            hops += 1
            guard let next = containingBlock(cur) else { break }
            if next != scopeRoot, !isAncestor(scopeRoot, of: next) { break }
            if clips(next) { out.append(next.id); clipNodes[next.id] = next }
            if next == scopeRoot { break }
            cur = next
        }
        return out.reversed()
    }

    private var ancestorCache: [UUID: Set<UUID>] = [:]

    private func isAncestor(_ a: HNode, of node: HNode) -> Bool {
        var p = node.parent
        var hops = 0
        while let n = p, hops < 4096 {
            if n == a { return true }
            p = n.parent
            hops += 1
        }
        return false
    }

    // MARK: - List markers (Lists 3; `UIKitRenderView.installListMarker`)

    private func markerAscent(_ style: ResolvedStyle) -> CGFloat {
        let font = InlineTextPainter.measurer.buildFont(fontFamily: style.fontFamily, fontWeight: style.fontWeight,
                                                        fontStyle: style.fontStyle, size: max(0.01, style.fontSize ?? 16))
        return CTFontGetAscent(font as CTFont).rounded() + FontMetrics.webKitAscentAdjustment(font as CTFont)
    }

    /// `UIKitRenderView.makeMarkerBullet` as vector paint.
    private func paintBullet(shape: String, box: CGRect, ascent a: CGFloat, color: UIColor) {
        let offset = floor(a * 2 / 3)
        let side = floor((offset + 1) / 2)
        guard side > 0 else { return }
        let rect = CGRect(x: (box.minX + 1).rounded(), y: (box.minY + floor(3 * (a - offset) / 2)).rounded(), width: side, height: side)
        var item = HydraVectorItem(path: HydraPath())
        switch shape {
        case "square":
            item.path = HydraPath(CGPath(rect: rect, transform: nil))
            item.fill = .color(HydraColor(color))
        case "circle":
            item.path = HydraPath(CGPath(ellipseIn: rect, transform: nil))
            item.stroke = .color(HydraColor(color))
            item.strokeWidth = 1
        case "disc":
            item.path = HydraPath(CGPath(ellipseIn: rect, transform: nil))
            item.fill = .color(HydraColor(color))
        default:
            return
        }
        commands.append(.svg(HydraVectorGraphic(nodeID: nil, viewport: HydraRect(rect.insetBy(dx: -2, dy: -2)), items: [item])))
    }

    private func emitText(_ text: String, attrs: [NSAttributedString.Key: Any], baselineLeft: CGPoint) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        for run in glyphRuns(line, origin: baselineLeft, forClip: false) { commands.append(.glyphRun(run)) }
    }

    private func paintListMarker(_ node: HNode, style: ResolvedStyle, rect nodeRect: CGRect) {
        if let marker = PseudoElementStore.shared.marker(of: node.id) {
            if marker.inside { return }
            if rects[marker.node.id] != nil {
                paintOutsideMarkerBox(marker.node)
                return
            }
        }
        let rawType = (style.listStyleType ?? "disc").trimmingCharacters(in: .whitespaces)
        let type = rawType.lowercased()
        let imageURL = style.cssValue(for: "list-style-image").flatMap { v -> String? in
            let t = v.trimmingCharacters(in: .whitespaces)
            guard t.lowercased().hasPrefix("url(") else { return nil }
            let inner = String(t.dropFirst(4).dropLast()).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            return inner.isEmpty ? nil : inner
        }
        guard type != "none" || imageURL != nil else { return }
        guard style.visibility == .visible else { return }
        let fontSize = max(0.01, style.markerFontSize ?? style.fontSize ?? 16)
        let font = InlineTextPainter.measurer.buildFont(fontFamily: style.fontFamily, fontWeight: style.fontWeight,
                                                        fontStyle: style.fontStyle, size: fontSize)
        let color = UIColor(style.markerColor ?? style.color ?? .black)
        let ascent = CTFontGetAscent(font as CTFont).rounded() + FontMetrics.webKitAscentAdjustment(font as CTFont)
        let offset = floor(ascent * 2 / 3)
        let rtl = style.direction == .rtl
        let bt = style.border.topWidth ?? style.border.width
        let itemFont = InlineTextPainter.measurer.buildFont(fontFamily: style.fontFamily, fontWeight: style.fontWeight,
                                                            fontStyle: style.fontStyle, size: max(0.01, style.fontSize ?? 16))
        let m = CoreTextMeasurer.contentAreaMetrics(itemFont)
        let lh = style.lineHeight ?? CoreTextMeasurer.normalLineHeight(itemFont)
        let ext = CSSLayoutEngine.inlineBoxExtent(ascent: m.0, descent: m.1, lineHeight: lh)
        let baseline = nodeRect.minY + bt + style.padding.top + ext.0
        let edge = rtl ? nodeRect.maxX : nodeRect.minX
        if let raw = imageURL, let url = resolveURL(raw) {
            let entry = imageEntry(url: url, targetSize: nil, density: 1, node: nil)
            let declared = CSSContentImage.naturalSize(of: raw)
            let id = entry.id
            let make: (CGSize) -> HydraCommand? = { natural in
                let s = declared ?? natural
                let x = rtl ? edge + 7 : edge - s.width - 7
                return .image(HydraImageDraw(imageID: id, src: nil,
                                             dest: HydraRect(CGRect(x: x, y: baseline - s.height, width: s.width, height: s.height)),
                                             tiling: nil, clip: nil, rendering: nil, objectFit: nil, blend: nil, opacity: nil))
            }
            if let declared, entry.natural == nil {
                if let c = make(declared) { commands.append(c) }   // drawn when it lands (entry decoded)
            } else {
                emitImageDraw(entry, make)
            }
            return
        }
        switch type {
        case "disc", "circle", "square":
            let side = floor((offset + 1) / 2)
            let boxX = rtl ? edge + offset + 7 + 1 - side - 2 : edge - offset - 7 - 1
            paintBullet(shape: type, box: CGRect(x: boxX, y: baseline - ascent, width: side + 2, height: ascent),
                        ascent: ascent, color: color)
            return
        default: break
        }
        let markerText: String
        if let first = rawType.first, first == "\"" || first == "'", rawType.count >= 2 {
            markerText = String(rawType.dropFirst().dropLast())
        } else {
            let ordinal = PseudoElementStore.shared.listItemOrdinal(of: node.id) ?? 1
            markerText = CSSCounterStyle.format(ordinal, style: type) + ". "
        }
        guard !markerText.isEmpty else { return }
        var attrs = InlineTextPainter.measurer.layoutAttributes(forBoxed: BoxedStyle(style))
        attrs[.font] = font
        attrs[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = color.cgColor
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: markerText, attributes: attrs))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let right = rtl ? edge + offset / 2 + width : edge - floor(offset / 2)
        for run in glyphRuns(line, origin: CGPoint(x: right - width, y: baseline), forClip: false) {
            commands.append(.glyphRun(run))
        }
    }

    /// `UIKitRenderView.paintOutsideMarkerBox`: the placed `::marker` box.
    private func paintOutsideMarkerBox(_ marker: HNode) {
        guard let box = rects[marker.id], let ms = styleMap[marker.id]?.style, ms.visibility == .visible else { return }
        let color = UIColor(ms.color ?? .black)
        if let img = marker.flatTreeChildren.first(where: { $0.nodeType == .element }) {
            let r = rects[img.id] ?? box
            paintImageElement(img, style: styleMap[img.id]?.style ?? ResolvedStyle(), rect: r, content: r)
            return
        }
        let text = marker.flatTreeChildren.compactMap { $0.nodeType == .text ? $0.textContent : nil }.joined()
        if text.isEmpty {
            let shape = marker.attributes["data-rn-marker-shape"] ?? ""
            paintBullet(shape: shape, box: box, ascent: markerAscent(ms), color: color)
            return
        }
        var attrs = InlineTextPainter.measurer.layoutAttributes(forBoxed: BoxedStyle(ms))
        attrs[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = color.cgColor
        let font = (attrs[.font] as? UIFont) ?? UIFont.systemFont(ofSize: ms.fontSize ?? 16)
        let baseline = box.minY + FontMetrics.contentAscent(font as CTFont)
        emitText(text, attrs: attrs, baselineLeft: CGPoint(x: box.minX, y: baseline))
    }

    // MARK: - Form controls (`FormControlTheme`)

    private func controlFont(_ style: ResolvedStyle) -> UIFont {
        InlineTextPainter.measurer.buildFont(fontFamily: style.fontFamily, fontWeight: style.fontWeight,
                                             fontStyle: style.fontStyle, size: max(0.01, style.fontSize ?? 16))
    }

    /// One line of control text in `rect`, vertically centred like UIKit's
    /// single-line text (UILabel / UITextField): baseline = midY − lineHeight/2 + ascender.
    private func controlText(_ text: String, font: UIFont, color: UIColor, rect: CGRect, align: NSTextAlignment) {
        guard !text.isEmpty, rect.width > 0 else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        var x = rect.minX
        switch align {
        case .center: x = rect.midX - width / 2
        case .right: x = rect.maxX - width
        default: break
        }
        let baseline = rect.midY - font.lineHeight / 2 + font.ascender
        commands.append(.beginLayer(HydraLayer(clip: .rect(HydraRect(rect)))))
        for run in glyphRuns(line, origin: CGPoint(x: x, y: baseline), forClip: false) { commands.append(.glyphRun(run)) }
        commands.append(.endLayer)
    }

    private func vector(_ items: [HydraVectorItem], node: HNode, rect: CGRect) {
        guard !items.isEmpty else { return }
        commands.append(.svg(HydraVectorGraphic(nodeID: node.id.uuidString, viewport: HydraRect(rect.insetBy(dx: -2, dy: -2)), items: items)))
    }

    private func paintInput(_ node: HNode, style: ResolvedStyle, rect: CGRect, content: CGRect, type: String) {
        switch type {
        case "hidden": return
        case "checkbox", "radio":
            guard style.nativeControlLook else { return }
            let checked = node.attributes["checked"] != nil
            vector(Self.toggleGlyph(radio: type == "radio", checked: checked, box: rect), node: node, rect: rect)
        case "range" where !HydraFormControlsParity.legacy:
            guard !style.appearanceNone else { return }
            vector(HydraFormControlsParity.rangeItems(node, content: content, accent: FormControlTheme.accent), node: node, rect: rect)
        case "color" where !HydraFormControlsParity.legacy:
            guard !style.appearanceNone else { return }
            vector(HydraFormControlsParity.colorItems(node, rect: rect), node: node, rect: rect)
        case "file" where !HydraFormControlsParity.legacy:
            let labels = HydraFormControlsParity.fileLabels(node)
            let font = controlFont(style)
            let attrs: [NSAttributedString.Key: Any] = [.font: font]
            let labelW = ceil(NSAttributedString(string: labels.button, attributes: attrs).size().width)
            let pad = ceil((style.fontSize ?? 11) * 0.83)
            let pillH = max(content.height, ceil(font.lineHeight) + 2)
            let pill = CGRect(x: content.minX, y: content.midY - pillH / 2, width: labelW + 2 * pad, height: pillH)
            vector([HydraFormControlsParity.filePill(pill)], node: node, rect: pill)
            let textColor = UIColor(style.color ?? .black)
            controlText(labels.button, font: font, color: textColor, rect: pill, align: .center)
            let gap = ceil((style.fontSize ?? 11) * 0.45)
            let statusRect = CGRect(x: pill.maxX + gap, y: pill.minY, width: max(0, rect.maxX - pill.maxX - gap), height: pill.height)
            controlText(labels.status, font: font, color: textColor, rect: statusRect, align: .left)
            HydraFormControlsParity.log("file '\(labels.button)' / '\(labels.status)' in \(rect)")
        case "submit", "button", "reset":
            let value = node.attributes["value"] ?? (type == "submit" ? "Submit" : (type == "reset" ? "Reset" : "Button"))
            let p = style.padding
            let hasPad = p.top > 0 || p.bottom > 0 || p.left > 0 || p.right > 0
            let inner = CGRect(x: rect.minX + (hasPad ? p.left : 12), y: rect.minY + (hasPad ? p.top : 6),
                               width: rect.width - (hasPad ? p.left + p.right : 24),
                               height: rect.height - (hasPad ? p.top + p.bottom : 12))
            controlText(value, font: controlFont(style), color: UIColor(style.color ?? .black), rect: inner, align: .center)
        default:
            let value = node.attributes["value"] ?? ""
            let font = controlFont(style)
            let align: NSTextAlignment = style.textAlign == .center ? .center : (style.textAlign == .right ? .right : .left)
            if !value.isEmpty {
                var shown = type == "password" ? String(repeating: "•", count: value.count) : value
                if !HydraFormControlsParity.legacy, StyleResolver.uaDateFieldInputTypes.contains(type) {
                    // Mobile Safari shows the formatted value ("Dec 26, 2026"), never the ISO string.
                    shown = HydraFormControlsParity.formattedDateValue(type: type, value: value) ?? ""
                    HydraFormControlsParity.log("\(type) '\(value)' -> '\(shown)'")
                }
                controlText(shown, font: font, color: UIColor(style.color ?? .black), rect: content, align: align)
            } else if let placeholder = node.attributes["placeholder"], !placeholder.isEmpty {
                var color = FormControlTheme.placeholder
                if let o = style.placeholderOpacity {
                    color = UIColor((style.placeholderColor ?? Color.secondary).opacity(o))
                } else if let c = style.placeholderColor {
                    color = UIColor(c)
                }
                if color.cgColor.alpha > 0.001 {
                    controlText(placeholder, font: font, color: color, rect: content, align: align)
                }
            }
            if style.nativeControlLook, FormControlTheme.kind(of: node) == .textField {
                paintFieldChrome(node, rect: rect)
            }
        }
    }

    /// `ThemedFieldChromeView`: the 0.5 pt rounded edge of a themed text field / textarea.
    private func paintFieldChrome(_ node: HNode, rect: CGRect) {
        let line: CGFloat = 0.5
        let r = rect.insetBy(dx: line / 2, dy: line / 2)
        var item = HydraVectorItem(path: HydraPath(CGPath(roundedRect: r, cornerWidth: FormControlTheme.fieldCornerRadius - line / 2,
                                                          cornerHeight: FormControlTheme.fieldCornerRadius - line / 2, transform: nil)))
        item.stroke = .color(HydraColor(FormControlTheme.fieldStroke))
        item.strokeWidth = Float(line)
        vector([item], node: node, rect: rect)
    }

    /// `ThemedToggleGlyphView.draw`.
    private static func toggleGlyph(radio: Bool, checked: Bool, box: CGRect) -> [HydraVectorItem] {
        guard box.width > 0, box.height > 0 else { return [] }
        let side = min(box.width, box.height)
        let scale = side / 16
        let ringWidth = 1.57 * scale
        func shape(_ r: CGRect) -> CGPath {
            radio ? CGPath(ellipseIn: r, transform: nil)
                : UIBezierPath(roundedRect: r, cornerRadius: max(0, 5 * scale - (box.width - r.width) / 2)).cgPath
        }
        var items: [HydraVectorItem] = []
        if checked {
            var bg = HydraVectorItem(path: HydraPath(shape(box)))
            bg.fill = .color(HydraColor(FormControlTheme.accent))
            items.append(bg)
            if radio {
                let d = 4.5 * scale
                var dot = HydraVectorItem(path: HydraPath(CGPath(ellipseIn: CGRect(x: box.midX - d / 2, y: box.midY - d / 2, width: d, height: d), transform: nil)))
                dot.fill = .color(.white)
                items.append(dot)
            } else {
                let p = CGMutablePath()
                let sx = box.width / 16, sy = box.height / 16
                p.move(to: CGPoint(x: box.minX + 3.9 * sx, y: box.minY + 8.3 * sy))
                p.addLine(to: CGPoint(x: box.minX + 6.8 * sx, y: box.minY + 11.9 * sy))
                p.addLine(to: CGPoint(x: box.minX + 11.9 * sx, y: box.minY + 4.3 * sy))
                var check = HydraVectorItem(path: HydraPath(p))
                check.stroke = .color(.white)
                check.strokeWidth = Float(1.6 * scale)
                check.lineCap = "round"
                check.lineJoin = "round"
                items.append(check)
            }
        } else {
            var bg = HydraVectorItem(path: HydraPath(shape(box)))
            bg.fill = .color(.white)
            items.append(bg)
            let ring = CGMutablePath()
            ring.addPath(shape(box))
            ring.addPath(shape(box.insetBy(dx: ringWidth, dy: ringWidth)))
            var r = HydraVectorItem(path: HydraPath(ring))
            r.fill = .color(HydraColor(FormControlTheme.ring))
            r.fillEvenOdd = true
            items.append(r)
        }
        return items
    }

    private func paintSelect(_ node: HNode, style: ResolvedStyle, rect: CGRect, content: CGRect) {
        let options = node.childElements.filter { $0.tagName == "option" }
        let selected = FormControlState.shared.displayedOption(of: node, options: options)
        let text = selected?.textDescendants ?? ""
        let arrowWidth: CGFloat = style.appearanceNone ? 0 : (style.fontSize ?? 11) + 1
        var labelRect = content
        labelRect.size.width = max(0, content.width - arrowWidth)
        controlText(text.trimmingCharacters(in: .whitespacesAndNewlines), font: controlFont(style),
                    color: UIColor(style.color ?? .black), rect: labelRect, align: .left)
        guard arrowWidth > 0 else { return }
        let area = CGRect(x: content.maxX - arrowWidth, y: content.minY, width: arrowWidth, height: content.height)
        let unit = arrowWidth / 12
        let w = 4.2 * unit, h = 2.3 * unit, gap = 1.6 * unit
        let cx = area.midX, cy = area.midY
        let p = CGMutablePath()
        p.move(to: CGPoint(x: cx - w / 2, y: cy - gap / 2))
        p.addLine(to: CGPoint(x: cx, y: cy - gap / 2 - h))
        p.addLine(to: CGPoint(x: cx + w / 2, y: cy - gap / 2))
        p.move(to: CGPoint(x: cx - w / 2, y: cy + gap / 2))
        p.addLine(to: CGPoint(x: cx, y: cy + gap / 2 + h))
        p.addLine(to: CGPoint(x: cx + w / 2, y: cy + gap / 2))
        var item = HydraVectorItem(path: HydraPath(p))
        item.stroke = .color(HydraColor(UIColor(style.color ?? .black)))
        item.strokeWidth = Float(1.1 * unit)
        item.lineCap = "round"
        item.lineJoin = "round"
        vector([item], node: node, rect: rect)
    }

    private func paintTextarea(_ node: HNode, style: ResolvedStyle, content: CGRect) {
        // A dirty (typed / script-set) textarea keeps its raw value in `attributes["value"]` (FormControlState), the
        // child text is only its default value — `renderTextarea`'s rule (Apple Watch inputs, 2026-10-06: a typed a
        // search site query painted the empty default).
        let value = node.attributes["value"] ?? node.textDescendants
        let font = controlFont(style)
        let text = value.isEmpty ? (node.attributes["placeholder"] ?? "") : value
        guard !text.isEmpty else { return }
        var color = value.isEmpty ? FormControlTheme.placeholder : UIColor(style.color ?? .black)
        if value.isEmpty {
            // `::placeholder` (the text field's rule, `renderTextField`).
            if let o = style.placeholderOpacity {
                color = UIColor((style.placeholderColor ?? Color.secondary).opacity(o))
            } else if let c = style.placeholderColor {
                color = UIColor(c)
            }
            if color.cgColor.alpha <= 0.001 { return }
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor]
        let framesetter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: max(1, content.width), height: 100_000), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        let lines = (CTFrameGetLines(frame) as? [CTLine]) ?? []
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        commands.append(.beginLayer(HydraLayer(clip: .rect(HydraRect(content)))))
        for (i, line) in lines.enumerated() {
            let y = content.minY + (100_000 - origins[i].y)
            if y - font.ascender > content.maxY { break }
            for run in glyphRuns(line, origin: CGPoint(x: content.minX + origins[i].x, y: y), forClip: false) {
                commands.append(.glyphRun(run))
            }
        }
        commands.append(.endLayer)
    }

    private func paintMeter(_ node: HNode, rect: CGRect) {
        func number(_ name: String) -> CGFloat? {
            node.attributes[name].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }.map { CGFloat($0) }
        }
        var fraction: CGFloat?
        var barColor = FormControlTheme.accent
        if node.tagName == "meter" {
            let low = number("min") ?? 0
            let high = max(low, number("max") ?? 1)
            let value = min(max(number("value") ?? 0, low), high)
            fraction = high > low ? (value - low) / (high - low) : 0
            barColor = FormControlTheme.meterFill
        } else if let value = number("value") {
            let high = number("max").flatMap { $0 > 0 ? $0 : nil } ?? 1
            fraction = min(max(value, 0), high) / high
        }
        let track = rect.insetBy(dx: min(1, rect.width / 2), dy: min(1, rect.height / 2))
        guard track.width > 0, track.height > 0 else { return }
        let radius = track.height / 2
        var items: [HydraVectorItem] = []
        var t = HydraVectorItem(path: HydraPath(UIBezierPath(roundedRect: track, cornerRadius: radius).cgPath))
        t.fill = .color(HydraColor(FormControlTheme.track))
        items.append(t)
        if let f = fraction, f > 0 {
            var bar = track
            bar.size.width = track.width * min(1, f)
            var b = HydraVectorItem(path: HydraPath(UIBezierPath(roundedRect: bar, cornerRadius: min(radius, bar.width / 2)).cgPath))
            b.fill = .color(HydraColor(barColor))
            items.append(b)
        }
        vector(items, node: node, rect: rect)
    }

    // MARK: - Inline SVG (`UIKitRenderView.installSVGContent` / `addSVGLayers`)

    private func paintSVG(_ node: HNode, style: ResolvedStyle, rect: CGRect) {
        var viewBoxRect: CGRect?
        if let viewBox = node.svgAttribute("viewBox") ?? node.svgAttribute("viewbox") {
            let parts = viewBox.split(separator: " ").flatMap { $0.split(separator: ",") }.compactMap { Double($0) }
            if parts.count == 4, parts[2] > 0, parts[3] > 0 {
                viewBoxRect = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
            }
        }
        let box = Self.box(rect, style, .contentBox)
        let vb = viewBoxRect ?? CGRect(origin: .zero, size: box.size)
        var scaleX = vb.width > 0 ? box.width / vb.width : 1
        var scaleY = vb.height > 0 ? box.height / vb.height : 1
        var alignX: CGFloat = 0, alignY: CGFloat = 0
        let par = (node.svgAttribute("preserveAspectRatio") ?? node.svgAttribute("preserveaspectratio") ?? "")
            .trimmingCharacters(in: .whitespaces)
        if viewBoxRect != nil, !par.hasPrefix("none") {
            let s = par.contains("slice") ? max(scaleX, scaleY) : min(scaleX, scaleY)
            scaleX = s; scaleY = s
            let freeX = box.width - vb.width * s, freeY = box.height - vb.height * s
            alignX = par.contains("xMin") ? 0 : (par.contains("xMax") ? freeX : freeX / 2)
            alignY = par.contains("YMin") ? 0 : (par.contains("YMax") ? freeY : freeY / 2)
        }
        let rootTransform = CGAffineTransform(translationX: box.minX + alignX - vb.origin.x * scaleX,
                                              y: box.minY + alignY - vb.origin.y * scaleY).scaledBy(x: scaleX, y: scaleY)
        let rootColor = svgCurrentColor(node)
        var inheritedFill: CGColor? = svgDeclaredCSSFill(node, currentColor: rootColor)
            ?? svgColorFromString(svgPresentationValue(node, "fill"), currentColor: rootColor)
            ?? svgInheritedCSSFill(above: node, currentColor: rootColor)
            ?? UIColor.black.cgColor
        var inheritedStroke = svgColorFromString(svgPresentationValue(node, "stroke"), currentColor: rootColor)
        // A CSS `stroke` on the root or above it beats the attribute (SVGCSSStroke); the style attribute still wins below.
        if let css = SVGCSSStroke.declared(styleMap[node.id]?.style, currentColor: rootColor) {
            inheritedStroke = css
        } else if svgPresentationValue(node, "stroke") == nil, !SVGCSSStroke.legacy {
            var a = node.parent
            while let n = a, n.nodeType == .element {
                if let css = SVGCSSStroke.declared(styleMap[n.id]?.style, currentColor: rootColor) { inheritedStroke = css; break }
                a = n.parent
            }
        }
        if !SVGRootPaint.legacy {
            // `fill="none"` / `style="fill:none"` on the root (SVGRootPaint): none, not black. A CSS rule still beats
            // the presentation attribute; the style attribute beats both.
            let styleFill = svgStyleAttributeValue(node, "fill")
            if styleFill != nil || svgDeclaredCSSFill(node, currentColor: rootColor) == nil,
               let own = SVGRootPaint.declared("fill", styleValue: styleFill,
                                               attribute: svgPresentationValue(node, "fill"), currentColor: rootColor) {
                inheritedFill = own
            }
            let rootCSSStroke = SVGCSSStroke.declared(styleMap[node.id]?.style, currentColor: rootColor)
            if rootCSSStroke == nil || svgStyleAttributeValue(node, "stroke") != nil,
               let own = SVGRootPaint.declared("stroke", styleValue: svgStyleAttributeValue(node, "stroke"),
                                               attribute: svgPresentationValue(node, "stroke"), currentColor: rootColor) {
                inheritedStroke = own
            }
            if SVGRootPaint.debug {
                print("[SVGRootPaint] builder fill=\(inheritedFill.map { "\($0.components ?? [])" } ?? "none") stroke=\(inheritedStroke.map { "\($0.components ?? [])" } ?? "none")")
            }
        }
        var defs: [String: HNode] = [:]
        var idStack: [HNode] = [node]
        while let n = idStack.popLast() {
            if let id = n.attributes["id"], !id.isEmpty, defs[id] == nil { defs[id] = n }
            idStack.append(contentsOf: n.flatTreeChildren.filter { $0.nodeType == .element })
        }
        // url(#id) resolves document-wide in WebKit (HydraSVGPaintParity): a local miss asks the document's ids.
        func def(_ id: String) -> HNode? {
            if let d = defs[id] { return d }
            if HydraSVGPaintParity.legacy { return nil }
            if documentSVGIDs == nil { documentSVGIDs = HydraSVGPaintParity.indexIDs(input.document) }
            let d = documentSVGIDs?[id]
            HydraSVGPaintParity.log("#\(id) not in its svg: document has it = \(d != nil)")
            if let d { defs[id] = d }
            return d
        }
        struct Frame {
            let node: HNode
            let transform: CGAffineTransform
            let fill: CGColor?
            let stroke: CGColor?
            let strokeWidth: CGFloat
            let opacity: CGFloat
        }
        var items: [HydraVectorItem] = []
        var stack: [Frame] = []
        let rootStrokeWidth = (SVGCSSStroke.legacy ? nil : styleMap[node.id]?.style.strokeWidthCSS)
            ?? parseSVGFloat(node.svgAttribute("stroke-width"))
            ?? (SVGRootPaint.legacy ? nil : parseSVGFloat(svgStyleAttributeValue(node, "stroke-width"))) ?? 1
        for child in node.flatTreeChildren.reversed() where child.nodeType == .element {
            stack.append(Frame(node: child, transform: rootTransform, fill: inheritedFill, stroke: inheritedStroke,
                               strokeWidth: rootStrokeWidth, opacity: 1))
        }
        var budget = 20_000
        while let f = stack.popLast(), budget > 0 {
            budget -= 1
            let n = f.node
            guard let tag = n.tagName else { continue }
            if let st = styleMap[n.id]?.style, st.display == .none { continue }
            var local = f.transform
            if let t = n.svgAttribute("transform") { local = parseSVGTransform(t).concatenating(local) }
            let fillAttr = svgPresentationValue(n, "fill")
            let strokeAttr = svgPresentationValue(n, "stroke")
            let elementColor = svgCurrentColor(n)
            var fill: CGColor? = {
                if fillAttr == "none" || fillAttr == "transparent" { return nil }
                if let a = fillAttr, let c = svgColorFromString(a, currentColor: elementColor) { return c }
                return f.fill
            }()
            var stroke: CGColor? = {
                if strokeAttr == "none" || strokeAttr == "transparent" { return nil }
                if let a = strokeAttr, let c = svgColorFromString(a, currentColor: elementColor) { return c }
                return f.stroke
            }()
            if let sf = svgStyleAttributeValue(n, "fill") {
                fill = (sf == "none" || sf == "transparent") ? nil : (svgColorFromString(sf, currentColor: elementColor) ?? fill)
            } else if let css = svgDeclaredCSSFill(n, currentColor: elementColor) {
                fill = css
            }
            if let ss = svgStyleAttributeValue(n, "stroke") {
                stroke = (ss == "none" || ss == "transparent") ? nil : (svgColorFromString(ss, currentColor: elementColor) ?? stroke)
            } else if let css = SVGCSSStroke.declared(styleMap[n.id]?.style, currentColor: elementColor) {
                stroke = css
            }
            let strokeWidth = (SVGCSSStroke.legacy ? nil : styleMap[n.id]?.style.strokeWidthCSS)
                ?? parseSVGFloat(n.svgAttribute("stroke-width")) ?? f.strokeWidth
            if SVGCSSStroke.debug, styleMap[n.id]?.style.stroke != nil || styleMap[n.id]?.style.strokeCurrentColor == true {
                print("[SVGCSSStroke] builder <\(tag)> stroke=\(stroke.map { "\($0.components ?? [])" } ?? "none") width=\(strokeWidth)")
            }
            let opacity = (parseSVGFloat(n.svgAttribute("opacity")) ?? 1) * f.opacity
            let fillOpacity = parseSVGFloat(n.svgAttribute("fill-opacity")) ?? 1
            func children(_ of: HNode, _ t: CGAffineTransform) {
                for c in of.flatTreeChildren.reversed() where c.nodeType == .element {
                    stack.append(Frame(node: c, transform: t, fill: fill, stroke: stroke, strokeWidth: strokeWidth, opacity: opacity))
                }
            }
            var path: CGPath?
            var fillAllowed = true
            switch tag {
            case "g", "svg", "a":
                children(n, local)
                continue
            case "path":
                if let d = n.svgAttribute("d") { path = parseSVGPathD(d) }
            case "rect":
                let x = parseSVGFloat(n.svgAttribute("x")) ?? 0, y = parseSVGFloat(n.svgAttribute("y")) ?? 0
                let w = parseSVGFloat(n.svgAttribute("width")) ?? 0, h = parseSVGFloat(n.svgAttribute("height")) ?? 0
                let rx = parseSVGFloat(n.svgAttribute("rx")) ?? 0, ry = parseSVGFloat(n.svgAttribute("ry")) ?? rx
                let r = CGRect(x: x, y: y, width: w, height: h)
                path = (rx > 0 || ry > 0) && w > 0 && h > 0
                    ? CGPath(roundedRect: r, cornerWidth: min(rx, w / 2), cornerHeight: min(ry, h / 2), transform: nil)
                    : CGPath(rect: r, transform: nil)
            case "circle":
                let cx = parseSVGFloat(n.svgAttribute("cx")) ?? 0, cy = parseSVGFloat(n.svgAttribute("cy")) ?? 0
                let r = parseSVGFloat(n.svgAttribute("r")) ?? 0
                path = CGPath(ellipseIn: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r), transform: nil)
            case "ellipse":
                let cx = parseSVGFloat(n.svgAttribute("cx")) ?? 0, cy = parseSVGFloat(n.svgAttribute("cy")) ?? 0
                let rx = parseSVGFloat(n.svgAttribute("rx")) ?? 0, ry = parseSVGFloat(n.svgAttribute("ry")) ?? 0
                path = CGPath(ellipseIn: CGRect(x: cx - rx, y: cy - ry, width: 2 * rx, height: 2 * ry), transform: nil)
            case "line":
                let p = CGMutablePath()
                p.move(to: CGPoint(x: parseSVGFloat(n.svgAttribute("x1")) ?? 0, y: parseSVGFloat(n.svgAttribute("y1")) ?? 0))
                p.addLine(to: CGPoint(x: parseSVGFloat(n.svgAttribute("x2")) ?? 0, y: parseSVGFloat(n.svgAttribute("y2")) ?? 0))
                path = p
                if stroke == nil { stroke = fill }
                fillAllowed = false
            case "polyline", "polygon":
                if let pts = parseSVGPoints(n.svgAttribute("points")) {
                    let p = CGMutablePath()
                    for (i, pt) in pts.enumerated() { if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) } }
                    if tag == "polygon" { p.closeSubpath() } else {
                        if fillAttr == nil { fillAllowed = false }
                        if stroke == nil { stroke = fill }
                    }
                    path = p
                }
            case "use":
                let href = n.svgAttribute("href") ?? n.svgAttribute("xlink:href") ?? ""
                guard href.hasPrefix("#"), let target = def(String(href.dropFirst())) else { continue }
                let dx = parseSVGFloat(n.svgAttribute("x")) ?? 0, dy = parseSVGFloat(n.svgAttribute("y")) ?? 0
                let t = CGAffineTransform(translationX: dx, y: dy).concatenating(local)
                let tt = target.tagName ?? ""
                if tt == "symbol" || tt == "svg" || tt == "g" {
                    children(target, t)
                } else {
                    stack.append(Frame(node: target, transform: t, fill: fill, stroke: stroke, strokeWidth: strokeWidth, opacity: opacity))
                }
                continue
            case "defs", "clipPath", "mask", "linearGradient", "radialGradient", "pattern", "symbol", "title", "desc", "metadata", "style":
                continue
            case "text":
                // Approximation, as the renderer's CATextLayer: one line at (x, y) baseline.
                let x = parseSVGFloat(n.svgAttribute("x")) ?? 0, y = parseSVGFloat(n.svgAttribute("y")) ?? 0
                let size = parseSVGFloat(n.svgAttribute("font-size")) ?? parseSVGFloat(extractSVGStyleProperty("font-size", from: n)) ?? 16
                let text = n.textDescendants.trimmingCharacters(in: .whitespacesAndNewlines)
                let font = UIFont.systemFont(ofSize: size)
                let color = fill ?? UIColor.black.cgColor
                let p = CGPoint(x: x, y: y).applying(local)
                let scaled = UIFont.systemFont(ofSize: size * sqrt(abs(local.a * local.d - local.b * local.c)))
                _ = font
                emitText(text, attrs: [.font: scaled, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color],
                         baselineLeft: p)
                continue
            default:
                children(n, local)
                continue
            }
            guard let raw = path else { continue }
            var t = local
            guard let docPath = raw.copy(using: &t) else { continue }
            var item = HydraVectorItem(path: HydraPath(docPath))
            if fillAllowed, let fill {
                item.fill = .color(HydraColor(cg: fill).withAlpha(Float(fill.alpha * fillOpacity)))
            }
            // Paint server: fill="url(#gradient)".
            let rawFill = extractSVGStyleProperty("fill", from: n) ?? n.svgAttribute("fill")
            if let ref = RenderRules.svgPaintReference(rawFill), let server = def(ref),
               let g = svgGradient(server, bbox: raw.boundingBoxOfPath, transform: local, defs: defs, opacity: fillOpacity) {
                item.fill = .gradient(g)
            }
            if HydraSVGPaintParity.legacy {
                if let stroke {
                    item.stroke = .color(HydraColor(cg: stroke))
                    item.strokeWidth = Float(strokeWidth * sqrt(abs(local.a * local.d - local.b * local.c)))
                }
            } else {
                // Stroke paint server + stroke-opacity (HydraSVGPaintParity).
                let strokeOpacity = parseSVGFloat(svgStyleAttributeValue(n, "stroke-opacity") ?? n.svgAttribute("stroke-opacity")) ?? 1
                let rawStroke = extractSVGStyleProperty("stroke", from: n) ?? n.svgAttribute("stroke")
                var strokePaint: HydraPaint? = stroke.map { .color(HydraColor(cg: $0).withAlpha(Float($0.alpha * strokeOpacity))) }
                if let ref = RenderRules.svgPaintReference(rawStroke) {
                    if let server = def(ref),
                       let g = svgGradient(server, bbox: raw.boundingBoxOfPath, transform: local, defs: defs, opacity: strokeOpacity) {
                        strokePaint = .gradient(g)
                        HydraSVGPaintParity.log("stroke url(#\(ref)) -> \(g.kind) gradient, \(g.stops.count) stops")
                    } else {
                        HydraSVGPaintParity.log("stroke url(#\(ref)) unresolved")
                    }
                }
                if let strokePaint {
                    item.stroke = strokePaint
                    item.strokeWidth = Float(strokeWidth * sqrt(abs(local.a * local.d - local.b * local.c)))
                }
            }
            if n.svgAttribute("fill-rule") == "evenodd" { item.fillEvenOdd = true }
            if let cap = SVGRootPaint.inheritedAttribute("stroke-linecap", of: n) { item.lineCap = cap }
            if let join = SVGRootPaint.inheritedAttribute("stroke-linejoin", of: n) { item.lineJoin = join }
            if opacity < 1 { item.opacity = Float(opacity) }
            if item.fill != nil || item.stroke != nil { items.append(item) }
        }
        guard !items.isEmpty else { return }
        commands.append(.svg(HydraVectorGraphic(nodeID: node.id.uuidString, viewport: HydraRect(rect), items: items)))
    }

    /// `makeSVGGradientLayer` as a gradient paint in document coordinates.
    private func svgGradient(_ def: HNode, bbox: CGRect, transform: CGAffineTransform, defs: [String: HNode],
                             opacity: CGFloat) -> HydraGradient? {
        guard bbox.width > 0, bbox.height > 0 else { return nil }
        let tag = def.tagName ?? ""
        guard tag == "linearGradient" || tag == "radialGradient" else { return nil }
        var stopHost = def
        if def.flatTreeChildren.first(where: { $0.tagName == "stop" }) == nil,
           let href = def.svgAttribute("href") ?? def.svgAttribute("xlink:href"), href.hasPrefix("#"),
           let inherited = defs[String(href.dropFirst())]
            ?? (HydraSVGPaintParity.legacy ? nil : documentSVGIDs?[String(href.dropFirst())]) { stopHost = inherited }
        var stops: [HydraGradient.Stop] = []
        for stop in stopHost.flatTreeChildren where stop.tagName == "stop" {
            let raw = stop.svgAttribute("offset") ?? extractSVGStyleProperty("offset", from: stop) ?? "0"
            let offset: CGFloat = raw.hasSuffix("%") ? CGFloat((Double(raw.dropLast()) ?? 0) / 100) : (parseSVGFloat(raw) ?? 0)
            var color = HydraColor(cg: svgColorFromString(stop.svgAttribute("stop-color") ?? extractSVGStyleProperty("stop-color", from: stop))
                                    ?? UIColor.black.cgColor)
            if let o = parseSVGFloat(stop.svgAttribute("stop-opacity") ?? extractSVGStyleProperty("stop-opacity", from: stop)), o < 1 {
                color.a *= Float(o)
            }
            color.a *= Float(opacity)
            stops.append(.init(offset: Float(min(max(offset, 0), 1)), color: color))
        }
        guard stops.count >= 2 else { return nil }
        let userSpace = (def.svgAttribute("gradientUnits") ?? "objectBoundingBox") == "userSpaceOnUse"
        func coord(_ raw: String?, _ fallback: CGFloat, _ len: CGFloat, _ origin: CGFloat) -> CGFloat {
            guard let raw else { return fallback }
            if raw.hasSuffix("%"), let v = Double(raw.dropLast()) { return CGFloat(v / 100) }
            guard let v = parseSVGFloat(raw) else { return fallback }
            if userSpace { return len > 0 ? (v - origin) / len : fallback }
            return v
        }
        func doc(_ u: CGFloat, _ v: CGFloat) -> HydraPoint {
            HydraPoint(CGPoint(x: bbox.minX + u * bbox.width, y: bbox.minY + v * bbox.height).applying(transform))
        }
        if tag == "linearGradient" {
            return HydraGradient(kind: .linear, stops: stops,
                                 start: doc(coord(def.svgAttribute("x1"), 0, bbox.width, bbox.minX),
                                            coord(def.svgAttribute("y1"), 0, bbox.height, bbox.minY)),
                                 end: doc(coord(def.svgAttribute("x2"), 1, bbox.width, bbox.minX),
                                          coord(def.svgAttribute("y2"), 0, bbox.height, bbox.minY)))
        }
        let cx = coord(def.svgAttribute("cx"), 0.5, bbox.width, bbox.minX)
        let cy = coord(def.svgAttribute("cy"), 0.5, bbox.height, bbox.minY)
        let r = coord(def.svgAttribute("r"), 0.5, bbox.width, 0)
        let c = doc(cx, cy)
        let edge = doc(cx + r, cy + r)
        return HydraGradient(kind: .radial, stops: stops, start: c,
                             radius: HydraSize(w: abs(edge.x - c.x), h: abs(edge.y - c.y)))
    }

    private func svgPresentationValue(_ node: HNode, _ name: String) -> String? {
        substitutingSVGVariables(node.svgAttribute(name), node: node)
    }

    private func svgStyleAttributeValue(_ node: HNode, _ name: String) -> String? {
        substitutingSVGVariables(extractSVGStyleProperty(name, from: node), node: node)
    }

    private func substitutingSVGVariables(_ raw: String?, node: HNode) -> String? {
        guard let raw, raw.range(of: "var(", options: .caseInsensitive) != nil else { return raw }
        let custom = styleMap[node.id]?.style.customProperties ?? [:]
        return StyleResolver.substituteVariables(in: raw) { custom[$0] }?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func svgCurrentColor(_ node: HNode) -> CGColor? {
        styleMap[node.id]?.style.color.map { UIColor($0).cgColor }
    }

    private func svgDeclaredCSSFill(_ node: HNode, currentColor: CGColor?) -> CGColor? {
        guard let style = styleMap[node.id]?.style else { return nil }
        if style.fillCurrentColor { return currentColor ?? UIColor.black.cgColor }
        return style.fill.map { UIColor($0).cgColor }
    }

    private func svgInheritedCSSFill(above node: HNode, currentColor: CGColor?) -> CGColor? {
        var a = node.parent
        while let n = a, n.nodeType == .element {
            if let fill = svgDeclaredCSSFill(n, currentColor: currentColor) { return fill }
            a = n.parent
        }
        return nil
    }

    // MARK: - Helpers

    static func blendMode(_ css: String) -> HydraBlendMode? {
        switch css.lowercased() {
        case "normal": return .normal
        case "multiply": return .multiply
        case "screen": return .screen
        case "overlay": return .overlay
        case "darken": return .darken
        case "lighten": return .lighten
        case "color-dodge": return .colorDodge
        case "color-burn": return .colorBurn
        case "hard-light": return .hardLight
        case "soft-light": return .softLight
        case "difference": return .difference
        case "exclusion": return .exclusion
        case "hue": return .hue
        case "saturation": return .saturation
        case "color": return .color
        case "luminosity": return .luminosity
        case "plus-lighter": return .plusLighter
        case "plus-darker": return .plusDarker
        default: return nil
        }
    }
}

// MARK: - Conversions

extension HydraColor {
    init(_ c: UIColor) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if !c.getRed(&r, green: &g, blue: &b, alpha: &a) {
            var w: CGFloat = 0
            if c.getWhite(&w, alpha: &a) { r = w; g = w; b = w }
        }
        self.init(r: Float(r), g: Float(g), b: Float(b), a: Float(a))
    }

    init(cg: CGColor) {
        if let srgb = CGColorSpace(name: CGColorSpace.extendedSRGB),
           let conv = cg.converted(to: srgb, intent: .defaultIntent, options: nil),
           let c = conv.components, c.count >= 4 {
            self.init(r: Float(c[0]), g: Float(c[1]), b: Float(c[2]), a: Float(c[3]))
        } else {
            self.init(UIColor(cgColor: cg))
        }
    }

    init(_ c: CSSGradientRGBA) {
        self.init(r: Float(c.r), g: Float(c.g), b: Float(c.b), a: Float(c.a))
    }

    func withAlpha(_ a: Float) -> HydraColor { HydraColor(r: r, g: g, b: b, a: a) }
}

extension HydraShadow {
    init(_ s: InlineTextShadow) {
        self.init(offset: HydraPoint(x: Float(s.offset.width), y: Float(s.offset.height)), blur: Float(s.blur),
                  color: HydraColor(cg: s.color))
    }
}

#endif
