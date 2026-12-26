import Foundation
import CoreGraphics
#if canImport(UIKit)
import UIKit
import SwiftUI
#endif

// MARK: - CSS Layout Engine

/// A CPU-based CSS layout engine that computes absolute-position frames
/// for every visible DOM node.  Output format is `[UUID: CGRect]`, the
/// same format HydraDOM GPU layout produces, so the UIKit renderer's
/// existing fast-path can consume it unchanged.
///
/// Algorithm overview:
///   1. Top-down width propagation (parent determines child width)
///   2. Bottom-up height accumulation (children determine parent height)
///   3. Positioning pass (block flow, flex, absolute/fixed/relative)
///
/// The engine is a pure function: (HNode, StyleMap, Viewport, TextMeasurer) → [UUID: CGRect]
final class CSSLayoutEngine {
    /// WebKit's LayoutUnit range (int32 / 64 px): positions and sizes beyond it saturate (`saneLayoutRect`).
    /// `HYDRADOM_LAYOUT_MAX_100K_LEGACY=1` = the old rule (beyond 100 000 px → 0).
    nonisolated static let maxLayoutCoordinate: CGFloat =
        ProcessInfo.processInfo.environment["HYDRADOM_LAYOUT_MAX_100K_LEGACY"] == "1" ? 100_000 : 33_554_431
    nonisolated static let legacyZeroOversizedRects = ProcessInfo.processInfo.environment["HYDRADOM_LAYOUT_MAX_100K_LEGACY"] == "1"

    /// nil when `rect` is already sane; else the rect with non-finite parts 0 and the rest saturated.
    nonisolated static func saneLayoutRect(_ rect: CGRect) -> CGRect? {
        let m = maxLayoutCoordinate
        let x = rect.origin.x, y = rect.origin.y, w = rect.size.width, h = rect.size.height
        guard !x.isFinite || !y.isFinite || !w.isFinite || !h.isFinite || abs(x) > m || abs(y) > m || w > m || h > m else { return nil }
        if legacyZeroOversizedRects {
            return CGRect(x: (x.isFinite && abs(x) <= m) ? x : 0, y: (y.isFinite && abs(y) <= m) ? y : 0,
                          width: (w.isFinite && w <= m) ? w : 0, height: (h.isFinite && h <= m) ? h : 0)
        }
        func clamp(_ v: CGFloat) -> CGFloat { v.isFinite ? min(max(v, -m), m) : 0 }
        return CGRect(x: clamp(x), y: clamp(y), width: max(0, clamp(w)), height: max(0, clamp(h)))
    }

    var styleMap: BoxedStyleMap = [:]
    /// Nodes whose percentage margin/padding and intrinsic sizing keywords have
    /// already been resolved this pass (see `resolveWidthDependentValues`).
    var widthDependentResolved: Set<UUID> = []
    /// True when *some* style on the page has a percentage margin/padding side;
    /// `hasWidthDependentValues` adds the intrinsic sizing keywords. Pages with
    /// neither — nearly all of them — skip the resolution pass entirely.
    var hasPercentEdges = false
    var hasWidthDependentValues = false
    var textMeasurer: TextMeasurer!
    var viewport: CSSViewport!
    var results: [UUID: CGRect] = [:]
    /// Value parser used to resolve deferred calc() expressions at layout time.
    var valueParser: CSSValueParser!

    /// Layout depth is bounded by the stack left, not by a count (search results page stack overflow, 2026-09-28;
    /// `CSSLayoutDepth.swift`): every `depth < maxDepth` guard passes while the current thread has at least
    /// `layoutStackReserve` bytes of stack, and fails once it has not. (It was a fixed 40, which dropped every box
    /// below level 40 and still let a Debug build overflow its 8 MB at level ~27.)
    var maxDepth: Int {
        Self.layoutStackHeadroom() >= Self.layoutStackReserve ? Self.layoutDepthCeiling : 0
    }
    /// `[Layout] depth limit` is logged once per engine.
    var depthLimitReported = false
    static let rnLayoutDebug = ProcessInfo.processInfo.environment["HYDRADOM_LAYOUT_DEBUG"] != nil
    /// Per-line inline-formatting trace (`HYDRADOM_INLINE_DEBUG=1`), keyed on the
    /// CSSLayoutTest case ids — this is what pinned the line-box advance.
    static let rnInlineDebug = ProcessInfo.processInfo.environment["HYDRADOM_INLINE_DEBUG"] != nil
    /// `HYDRADOM_ABSPOS_INSET_HEIGHT_LEGACY=1`: an abspos flex/grid container's `top` + `bottom` height is not handed to its
    /// items as definite (before the watch modal fix, A/B).
    static let absposInsetHeightLegacy = ProcessInfo.processInfo.environment["HYDRADOM_ABSPOS_INSET_HEIGHT_LEGACY"] == "1"
    @inline(__always) func dbgName(_ n: HNode) -> String {
        let t = n.tagName ?? (n.nodeType == .text ? "#text" : "?")
        let c = n.attributes["class"] ?? ""
        let i = n.attributes["id"] ?? ""
        return "\(t)#\(i).\(c.prefix(40))"
    }

    /// Maximum depth reached during the most recent layout pass.
    private(set) var lastMaxDepthReached: Int = 0
    /// Total number of nodes laid out during the most recent pass.
    private(set) var lastNodeCount: Int = 0
    /// Tracks depth during the current layout pass.
    var currentMaxDepth: Int = 0
    var currentNodeCount: Int = 0

    // MARK: - Containing-block state

    /// The document is in **quirks mode** (no doctype, or a quirky one —
    /// HTML §13.2.6.4.1), from the parser's own decision (`renderengine.swift`).
    /// Keys the quirks-only rules of the Quirks Mode Standard: the percentage
    /// height calculation quirk (§3.5), the html/body fill-the-viewport quirks
    /// (§3.6/§3.7), WebKit's quirky UA margins in table cells / body, and the
    /// auto table layout's fixed-width "Nav/IE" rule.
    var quirksMode: Bool = false
    /// The document is in **limited-quirks mode** (HTML 4.01 Transitional/Frameset with a system id, XHTML 1.0
    /// Transitional/Frameset). Only the line height calculation quirk (Quirks Mode §3.3/§3.4) applies there — see
    /// `lineHeightQuirk`.
    var limitedQuirksMode: Bool = false
    /// Quirks Mode §3.3 line height calculation quirk, which applies in quirks **and** limited-quirks mode: CSS 2.1
    /// §10.8's *strut* rules run in WebKit's "quirks" flavour — an inline box, including the block's own root inline
    /// box, only contributes its `line-height` to a line box that holds text **directly** inside it
    /// (`InlineFlowBox::computeLogicalBoxHeights`'s `noQuirksMode || hasTextChildren()`). a table-layout site has no
    /// doctype, which is the whole of its 19-vs-17 px baseline advance on wrapped story rows.
    var lineHeightQuirk: Bool { quirksMode || limitedQuirksMode }

    /// Definite content height of the nearest ancestor that can act as a percentage-height base. `nil` means "the
    /// parent's height is auto", in which case percentage heights compute to `auto`.
    var percentHeightBase: CGFloat?
    /// Set for the duration of a stretched flex item's re-layout: the definite cross size `align-items: stretch` just
    /// gave it. A nested `height: auto` flex/grid container has to use it as its own container cross size, or a
    /// `height: 100%` grandchild (a product site's `li.nav` inside the stretched `ul.nav`) resolves against the
    /// pre-stretch content height and collapses.
    var stretchedCrossOverride: CGFloat?
    /// `measureIntrinsicSize` of a plain block (not a BFC root): how far the floats inside it reach below its margin
    /// box (CSS 2.2 §9.5 — they belong to the enclosing block formatting context, whose root's auto height contains
    /// them, §10.6.7). Read by the parent's block branch right after measuring that child.
    var measuredFloatOverhang: CGFloat = 0

    // MARK: - Float state (CSS 2.2 §9.5; see `CSSFloatLayout.swift`)

    /// The float list of every block formatting context root currently being
    /// laid out, keyed by the root's id.
    var floatContexts: [UUID: CSSFloatContext] = [:]
    /// Floats whose own box is being laid out right now (the float path calls
    /// back into `layoutElement` for the box itself).
    var floatLayoutInProgress: Set<UUID> = []
    /// Shrink-to-fit content width of a float with `width: auto` (§10.3.5),
    /// read by `layoutBlockContainer` instead of filling the line.
    var shrinkToFitContentWidth: [UUID: CGFloat] = [:]
    /// Vertical advance inserted above an in-flow block by `clear` (§9.5.2) or
    /// by float avoidance (§9.5), so `relayoutBlockChildren` reproduces it.
    var clearanceByNode: [UUID: CGFloat] = [:]
    /// Horizontal offset (from the container's content left) of an in-flow
    /// block narrowed beside a float (§9.5).
    var floatAvoidanceX: [UUID: CGFloat] = [:]
    /// Blocks whose last in-flow child is a self-collapsing box with clearance:
    /// that child's margins stay inside them (§8.3.1), so the sibling after
    /// them must not collapse with the margin the static offsets assumed.
    var clearanceCutBottom: Set<UUID> = []

    /// Absolutely positioned boxes whose nearest positioned ancestor has not
    /// been finalized yet. Drained by the first ancestor that establishes a
    /// containing block, or by the initial containing block at the root.
    struct PendingAbsolute {
        let node: HNode
        let style: ResolvedStyle
        /// Where the box would sit in normal flow — used when top/left are auto.
        let staticOrigin: CGPoint
        let depth: Int
    }
    var deferredAbsolutes: [PendingAbsolute] = []
    /// `position: fixed` boxes; laid out against the initial containing block.
    var fixedBoxes: [PendingAbsolute] = []
    /// `position: sticky` boxes; constraint rects are computed after layout.
    var stickyBoxes: [(node: HNode, style: ResolvedStyle)] = []

    /// IDs of nodes whose rects were produced against the viewport (`position: fixed`).
    private(set) var lastFixedNodeIDs: Set<UUID> = []
    /// Per-node sticky constraint rects (`position: sticky`).
    private(set) var lastStickyConstraints: [UUID: LayoutStickyConstraint] = [:]
    /// Per-node inline fragment rects — one rect per line box the node occupies.
    private(set) var lastFragmentRects: [UUID: [CGRect]] = [:]
    /// Per-node inline *border box* fragments (CSS 2.1 §10.6.1 content area plus
    /// padding and border) — what an inline element's background, border and
    /// `getBoundingClientRect()` actually cover, which is NOT the line box.
    private(set) var lastInlinePaintBoxes: [UUID: [CGRect]] = [:]
    /// Line-box union of the inline run each top-level run member belongs to.
    /// `results[id]` used to carry this for every member; it now carries each
    /// inline element's own box, so the renderer (which paints a run as one
    /// label) reads the run frame from here instead.
    private(set) var lastRunFrames: [UUID: CGRect] = [:]
    /// perf fix (incremental layout fallbacks): `LayoutResult.trailingStaticCursors`.
    private(set) var lastTrailingStaticCursors: [UUID: CGFloat] = [:]
    var trailingStaticCursors: [UUID: CGFloat] = [:]

    var fragmentRects: [UUID: [CGRect]] = [:]
    var inlinePaintBoxes: [UUID: [CGRect]] = [:]
    var runFrames: [UUID: CGRect] = [:]
    /// For a top-level atomic member of an inline run (it keeps its own box, not the run frame): the run's top relative
    /// to the member's own top, and the run's height. Relative, so it survives `offsetSubtree`; read by
    /// `relayoutBlockChildren` to move a run whose members are all atomic.
    var atomicRunBox: [UUID: (top: CGFloat, height: CGFloat)] = [:]
    /// CSS 2.2 §9.2.1.1: while one inline run of a split inline box is laid out, the part of each split box it holds —
    /// the inline formatter walks that box with the part's children only.
    var splitInlineParts: [UUID: SplitInlinePart] = [:]
    /// Set while a max-content width is measured from an inline run's text
    /// (`collectAttributedTextForMaxContent`): a block-level box inside an inline
    /// box becomes a line of its own, as wide as its max-content contribution.
    var measuringBlocksInInlineAsLines = false

    @inline(never)
    func noteAtomicRunBoxes(_ nodes: [HNode], atomicIDs: Set<UUID>, runFrame: CGRect) {
        for node in nodes where atomicIDs.contains(node.id) {
            guard let r = results[node.id] else { continue }
            atomicRunBox[node.id] = (runFrame.minY - r.minY, runFrame.height)
        }
    }
    /// CSS 2.2 §10.8.1: for every text node / atomic inline laid out by the IFC, the root baseline of the LAST line box
    /// it is on, measured from the top of its last `fragmentRects` entry (so it moves with `offsetSubtree`). An
    /// inline-block's baseline is read from here.
    var inlineLineBaselines: [UUID: CGFloat] = [:]
    var stickyConstraints: [UUID: LayoutStickyConstraint] = [:]
    var fixedNodeIDs: Set<UUID> = []
    /// CSS 2.2 §17.2.1 anonymous table objects: the structure of each synthetic table box, the cells of each synthetic
    /// row, and the internal boxes an anonymous table is laying out right now (so they lay out as cells, not orphans).
    var anonymousTables: [UUID: AnonymousTableStructure] = [:]
    var anonymousRowCells: [UUID: [HNode]] = [:]
    var anonymousTableMembers: Set<UUID> = []
    /// The members of each anonymous table being laid out / measured.
    var orphanTableMembers: [UUID: [HNode]] = [:]
    /// Synthetic table/row nodes, keyed by kind + first member, so their ids
    /// are stable from one layout pass to the next.
    var anonymousBoxCache: [String: HNode] = [:]
    /// The parent grid's tracks for each subgrid, set by the parent just before it lays the subgrid out.
    var gridSubgridContexts: [UUID: GridSubgridContext] = [:]
    /// Some box is closed-`details` skipped content (`isSkippedContent`).
    var hasSkippedContent = false
    /// Transformed border boxes — see `LayoutResult.visualRects`.
    var visualRects: [UUID: CGRect] = [:]
    private(set) var lastVisualRects: [UUID: CGRect] = [:]

    /// `border-collapse: collapse` — the *used* border of every box in a
    /// collapsing table after CSS 2.1 §17.6.2 conflict resolution, already
    /// halved so that the two boxes sharing a seam paint one border between
    /// them. The renderer substitutes this for the author's `border`.
    var collapsedBorders: [UUID: CSSBorder] = [:]
    private(set) var lastCollapsedBorders: [UUID: CSSBorder] = [:]
    /// The pre-collapse `border`/`padding` of every box this engine rewrote, so
    /// a second `layoutTable` pass over the same table (measure + place) starts
    /// from the author's values instead of halving twice.
    var preCollapseStyles: [UUID: (border: CSSBorder, padding: CSSEdgeInsets)] = [:]
    /// The column records and preferred widths of each table, once per layout pass, and the baseline of each laid-out
    /// table (from its border-box top, §17.5.3).
    var tableSizingCache: [UUID: TableSizing] = [:]
    var tableBaselines: [UUID: CGFloat] = [:]

    // Subtree reuse in full layouts (`CSSLayoutMemo.swift`): the previous full layout's memo, the ids whose
    // subtree changed since it was recorded, and the memo this pass records.
    var memoUse: CSSLayoutMemo?
    /// Geometry reads fix: an incremental engine gets the dirty set as a closure, evaluated the first time a memo entry
    /// is really consulted (`memoReuse`). `CSSLayoutMemo.dirtySubtrees` walks the whole document, and a retail site's
    /// scroll-time flushes (a text change in an out-of-flow `<span>`, then `offsetWidth`) consult none: the walk was
    /// ~70 % of every such relayout. `HYDRADOM_LAYOUT_MEMO_DIRTY_EAGER_LEGACY=1` = computed up front.
    var memoDirty: Set<UUID> {
        get {
            if let s = memoDirtyStorage { return s }
            let s = memoDirtyCompute?() ?? []
            memoDirtyStorage = s
            memoDirtyCompute = nil
            return s
        }
        set { memoDirtyStorage = newValue; memoDirtyCompute = nil }
    }
    private var memoDirtyStorage: Set<UUID>? = []
    private var memoDirtyCompute: (() -> Set<UUID>)?
    func setLazyMemoDirty(_ compute: @escaping () -> Set<UUID>) { memoDirtyStorage = nil; memoDirtyCompute = compute }
    nonisolated static let memoDirtyEagerLegacy = ProcessInfo.processInfo.environment["HYDRADOM_LAYOUT_MEMO_DIRTY_EAGER_LEGACY"] == "1"
    var memoRecord: CSSLayoutMemo?
    var memoClaimSeq: [UUID: Int] = [:]
    var memoClaimCounter = 0
    var memoHits = 0
    var memoMisses = 0
    var memoReusedNodes = 0
    var memoMissWhyStore: [String: Int] = [:]
    private(set) var lastMemo: CSSLayoutMemo?

    /// HTML replaced elements that have intrinsic dimensions even when empty. `<object>` is not listed: it is replaced
    /// only while it shows its resource (`StyleResolver.objectIsReplaced`), otherwise its fallback content is an
    /// ordinary inline.
    static let replacedElements: Set<String> = [
        "img", "video", "canvas", "embed", "iframe",
        "input", "textarea", "select", "svg"
    ]

    /// Replaced tags whose atomic inline baseline is the bottom margin edge
    /// rather than a text baseline (CSS 2.1 §10.8.1). `<textarea>` is a scroll
    /// container in every UA sheet, so it belongs here too.
    static let nonBaselineReplacedTags: Set<String> = [
        "img", "svg", "canvas", "video", "audio", "embed", "object", "iframe",
        "picture", "textarea", "progress", "meter"
    ]

    /// Tags that should be skipped during layout (no visual output).
    /// (`iframe` is not one: it is a 300x150 replaced box, HTML §15.4.1.)
    static let skipTags: Set<String> = [
        "script", "style", "template", "noscript", "head",
        "meta", "link", "title", "base", "datalist"
    ]

    // MARK: - Large-Stack Thread Execution

    /// Stack size for every layout thread (sync/async layout, incremental relayout, the background render pass,
    /// VirtualDOM): 64 MB of virtual memory, of which only what a page's depth touches becomes resident. a search
    /// site's results page (47 levels) overflowed 8 MB in Debug; WebKit's parser nests up to 512 levels and script can
    /// go deeper, and our Release levels cost more than WebKit's `RenderBlock` frames. Past this, layout degrades
    /// instead of crashing (`maxDepth`, `layoutStackReserve`).
    static let layoutStackSize = 64 * 1024 * 1024

    /// The output of one layout pass (`computeLayoutSynchronously`,
    /// `computeLayoutOnLargeStack`, the incremental relayout).
    struct LayoutResult {
        let rects: [UUID: CGRect]
        let maxDepth: Int
        let nodeCount: Int
        /// Nodes positioned against the viewport (`position: fixed`). Their rects
        /// are in document coordinates as if the page were scrolled to the top;
        /// the renderer pins them by adding the scroll view's `contentOffset`
        /// (or by re-parenting the view to a non-scrolling overlay).
        let fixedNodeIDs: Set<UUID>
        /// Sticky boxes and the rect they are allowed to move within.
        let stickyConstraints: [UUID: LayoutStickyConstraint]
        /// One rect per line box for inline nodes that span several lines.
        let fragmentRects: [UUID: [CGRect]]
        /// One *border box* per line box — inline backgrounds/borders/padding.
        let inlinePaintBoxes: [UUID: [CGRect]]
        /// The whole inline run's frame, keyed by every top-level member of it.
        let runFrames: [UUID: CGRect]
        /// Border boxes after `transform` (the element's own and every
        /// ancestor's). CSS Transforms §3: a transform does not affect layout,
        /// but `getBoundingClientRect()` and hit testing report the *transformed*
        /// bounds. Only boxes that are actually transformed appear here.
        let visualRects: [UUID: CGRect]
        /// Used borders of a `border-collapse: collapse` table's boxes.
        let collapsedBorders: [UUID: CSSBorder]
        /// perf fix (incremental layout fallbacks): per block container, the
        /// layout cursor after its last child (from its content-box top) — the
        /// static position an out-of-flow box appended after its in-flow
        /// content gets (`noteTrailingStaticCursor`). Absent when the container
        /// was moved relative to its content after its children were placed.
        let trailingStaticCursors: [UUID: CGFloat]
        /// The subtree-reuse memo a recording full layout made (`CSSLayoutMemo`), for the next one.
        var memo: CSSLayoutMemo? = nil

        init(rects: [UUID: CGRect], maxDepth: Int, nodeCount: Int,
             fixedNodeIDs: Set<UUID> = [],
             stickyConstraints: [UUID: LayoutStickyConstraint] = [:],
             fragmentRects: [UUID: [CGRect]] = [:],
             inlinePaintBoxes: [UUID: [CGRect]] = [:],
             runFrames: [UUID: CGRect] = [:],
             visualRects: [UUID: CGRect] = [:],
             collapsedBorders: [UUID: CSSBorder] = [:],
             trailingStaticCursors: [UUID: CGFloat] = [:]) {
            self.rects = rects
            self.maxDepth = maxDepth
            self.nodeCount = nodeCount
            self.fixedNodeIDs = fixedNodeIDs
            self.stickyConstraints = stickyConstraints
            self.fragmentRects = fragmentRects
            self.inlinePaintBoxes = inlinePaintBoxes
            self.runFrames = runFrames
            self.visualRects = visualRects
            self.collapsedBorders = collapsedBorders
            self.trailingStaticCursors = trailingStaticCursors
        }
    }

    /// Run computeLayout on a dedicated thread with a large stack while the
    /// calling async context suspends — so the caller's actor (the main thread)
    /// runs other work meanwhile.
    ///
    /// **Not for a live document** (perf fix: layout reads immutable inputs, no DOM race): the layout reads the DOM
    /// throughout (`children`/`parent` walks, text data, `attributes` — `src`, `alt`, `width`/`height`, `colspan`,
    /// form-control values, the renderer's `__intrinsicwidth` image stamps …) and the `PseudoElementStore`, none of
    /// which is thread-safe, so a script task or an image decode's `setAttribute` running on the main thread meanwhile
    /// is a data race. The document's refresh and nested documents lay out with `computeLayoutSynchronously` (the main
    /// thread waits); this is kept for `HYDRADOM_LAYOUT_ASYNC=1` (the racy overlap, experiments only).
    func computeLayoutOnLargeStack(
        root: HNode,
        styleMap: [UUID: ResolvedStyle],
        viewport: CSSViewport,
        textMeasurer: TextMeasurer,
        quirksMode: Bool = false,
        limitedQuirksMode: Bool = false
    ) async -> LayoutResult {
        // Create a fresh engine per computation so concurrent calls don't
        // share mutable state (styleMap, results, etc.) across threads.
        await withCheckedContinuation { continuation in
            let thread = Thread {
                let engine = CSSLayoutEngine()
                let layoutT = CFAbsoluteTimeGetCurrent()   // perf sweep: on-thread time, no main-actor hop
                defer { PerfTrace.count("layout.thread", ms: (CFAbsoluteTimeGetCurrent() - layoutT) * 1000) }
                let rects = engine.computeLayout(
                    root: root,
                    styleMap: styleMap,
                    viewport: viewport,
                    textMeasurer: textMeasurer,
                    quirksMode: quirksMode,
                    limitedQuirksMode: limitedQuirksMode
                )
                continuation.resume(returning: LayoutResult(
                    rects: rects,
                    maxDepth: engine.lastMaxDepthReached,
                    nodeCount: engine.lastNodeCount,
                    fixedNodeIDs: engine.lastFixedNodeIDs,
                    stickyConstraints: engine.lastStickyConstraints,
                    fragmentRects: engine.lastFragmentRects,
                    inlinePaintBoxes: engine.lastInlinePaintBoxes,
                    runFrames: engine.lastRunFrames,
                    visualRects: engine.lastVisualRects,
                    collapsedBorders: engine.lastCollapsedBorders,
                    trailingStaticCursors: engine.lastTrailingStaticCursors
                ))
            }
            thread.stackSize = Self.layoutStackSize
            thread.qualityOfService = .userInteractive
            thread.name = "CSSLayoutEngine"
            thread.start()
        }
    }

    /// Blocking variant of `computeLayoutOnLargeStack` for a **forced synchronous
    /// layout** — what the CSSOM calls a layout flush.
    ///
    /// `el.style.height = '10px'; el.offsetHeight` has to observe the new value,
    /// so when JS reads geometry with a pending mutation the caller cannot wait
    /// for the 8 ms mutation debounce; it must block on layout. Layout is pure
    /// computation on its own thread, so blocking the caller here cannot
    /// deadlock on the main actor.
    ///
    /// perf fix (layout reads immutable inputs): this is also how the debounced
    /// refresh and nested documents lay out. The caller (the main thread, the
    /// only thread that runs script or mutates the DOM) is parked for the pass,
    /// so the DOM, the `PseudoElementStore` and the image stamps the layout
    /// thread reads cannot change under it — HTML "update the rendering" never
    /// runs a task in the middle of layout. `traceCounter` names the
    /// `PerfTrace` counter of the on-thread time (`layout.thread` for the refresh).
    nonisolated static func computeLayoutSynchronously(
        root: HNode,
        styleMap: [UUID: ResolvedStyle],
        viewport: CSSViewport,
        textMeasurer: TextMeasurer,
        quirksMode: Bool = false,
        limitedQuirksMode: Bool = false,
        traceCounter: String? = nil,
        threadName: String = "CSSLayoutEngine.sync",
        memo: CSSLayoutMemo? = nil,
        recordMemoFontGeneration: Int? = nil
    ) -> LayoutResult {
        var result = LayoutResult(rects: [:], maxDepth: 0, nodeCount: 0)
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            let layoutT = CFAbsoluteTimeGetCurrent()
            defer { if let traceCounter { PerfTrace.count(traceCounter, ms: (CFAbsoluteTimeGetCurrent() - layoutT) * 1000) } }
            let engine = CSSLayoutEngine()
            let budgetT0 = DispatchTime.now().uptimeNanoseconds
            let rects = engine.computeLayout(root: root, styleMap: styleMap,
                                             viewport: viewport, textMeasurer: textMeasurer,
                                             quirksMode: quirksMode,
                                             limitedQuirksMode: limitedQuirksMode,
                                             memo: memo, recordMemoFontGeneration: recordMemoFontGeneration)
            IncrementalLayoutBudget.noteFullLayout(documentID: root.id, ns: DispatchTime.now().uptimeNanoseconds &- budgetT0)
            result = LayoutResult(
                rects: rects,
                maxDepth: engine.lastMaxDepthReached,
                nodeCount: engine.lastNodeCount,
                fixedNodeIDs: engine.lastFixedNodeIDs,
                stickyConstraints: engine.lastStickyConstraints,
                fragmentRects: engine.lastFragmentRects,
                inlinePaintBoxes: engine.lastInlinePaintBoxes,
                runFrames: engine.lastRunFrames,
                visualRects: engine.lastVisualRects,
                collapsedBorders: engine.lastCollapsedBorders,
                trailingStaticCursors: engine.lastTrailingStaticCursors
            )
            result.memo = engine.lastMemo
            if CSSLayoutMemo.verify, engine.memoReusedNodes > 0 {
                let plain = CSSLayoutEngine()
                let plainRects = plain.computeLayout(root: root, styleMap: styleMap, viewport: viewport,
                                                     textMeasurer: textMeasurer, quirksMode: quirksMode,
                                                     limitedQuirksMode: limitedQuirksMode)
                CSSLayoutMemo.compare(root: root, memo: result, plainRects: plainRects, plain: plain, reused: engine.memoReusedNodes)
            }
            done.signal()
        }
        thread.stackSize = Self.layoutStackSize
        thread.qualityOfService = .userInteractive
        thread.name = threadName
        thread.start()
        done.wait()
        return result
    }

    // MARK: - Public API

    /// Compute layout rects for all visible nodes in the DOM tree.
    ///
    /// Just's tree (`HYDRADOM_JUST_TREE`, 2026-12-23): the whole pass is one read batch over the root's tree
    /// (`HNode.withReadBatch`), so layout's tree reads re-enter one hold of the tree's lock instead of taking it per
    /// call and waiting behind the display-list builder's batches between calls. The builder's batches wait for the
    /// pass instead (layout is on the render's critical path; the builder paints the previous frame).
    /// `HYDRADOM_JUSTTREE_LAYOUT_BATCH_LEGACY=1` = every read locks on its own. DOMNode: a plain call (inlined no-op).
    func computeLayout(
        root: HNode,
        styleMap: [UUID: ResolvedStyle],
        viewport: CSSViewport,
        textMeasurer: TextMeasurer,
        quirksMode: Bool = false,
        limitedQuirksMode: Bool = false,
        memo: CSSLayoutMemo? = nil,
        recordMemoFontGeneration: Int? = nil
    ) -> [UUID: CGRect] {
        if !Self.layoutBatchLegacy {
            let t0 = DispatchTime.now().uptimeNanoseconds
            defer {
                if Self.layoutBatchDebug {
                    print(String(format: "[JustTree] layout batch %.1f ms nodes=%d",
                                 Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1e6, currentNodeCount))
                }
            }
            return root.withReadBatch {
                computeLayoutPass(root: root, styleMap: styleMap, viewport: viewport, textMeasurer: textMeasurer,
                                  quirksMode: quirksMode, limitedQuirksMode: limitedQuirksMode, memo: memo,
                                  recordMemoFontGeneration: recordMemoFontGeneration)
            }
        }
        return computeLayoutPass(root: root, styleMap: styleMap, viewport: viewport, textMeasurer: textMeasurer,
                                 quirksMode: quirksMode, limitedQuirksMode: limitedQuirksMode, memo: memo,
                                 recordMemoFontGeneration: recordMemoFontGeneration)
    }
    /// `HYDRADOM_JUSTTREE_LAYOUT_BATCH_LEGACY=1`: layout's tree reads lock one call at a time (before 2026-12-23).
    nonisolated static let layoutBatchLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_LAYOUT_BATCH_LEGACY"] == "1"
        HydraConsole.banner(on, on ? "[JustTree] layout read batch off: every layout read locks (HYDRADOM_JUSTTREE_LAYOUT_BATCH_LEGACY=1)"
                 : "[JustTree] layout pass runs as one read batch")
        return on
    }()
    /// `HYDRADOM_JUSTTREE_LAYOUT_BATCH_DEBUG=1`: `[JustTree] layout batch <ms> nodes=<boxes>` per pass.
    nonisolated static let layoutBatchDebug = ProcessInfo.processInfo.environment["HYDRADOM_JUSTTREE_LAYOUT_BATCH_DEBUG"] == "1"

    private func computeLayoutPass(
        root: HNode,
        styleMap: [UUID: ResolvedStyle],
        viewport: CSSViewport,
        textMeasurer: TextMeasurer,
        quirksMode: Bool,
        limitedQuirksMode: Bool,
        memo: CSSLayoutMemo?,
        recordMemoFontGeneration: Int?
    ) -> [UUID: CGRect] {
        beginLayoutPass(styleMap: styleMap, viewport: viewport, textMeasurer: textMeasurer,
                        quirksMode: quirksMode, limitedQuirksMode: limitedQuirksMode)
        applyViewportOverflowPropagation(root: root)
        // Subtree reuse (`CSSLayoutMemo.swift`): the caller hands over the previous memo only when it was made for
        // the same viewport, quirks mode and web-font generation.
        memoUse = nil; memoRecord = nil; memoDirty = []; memoClaimSeq = [:]; memoClaimCounter = 0
        memoHits = 0; memoMisses = 0; memoReusedNodes = 0; lastMemo = nil
        let memoStart = CFAbsoluteTimeGetCurrent()
        if CSSLayoutMemo.enabled, let gen = recordMemoFontGeneration {
            memoRecord = CSSLayoutMemo(viewport: CGSize(width: viewport.width, height: viewport.height),
                                       fontGeneration: gen, quirks: quirksMode, limitedQuirks: limitedQuirksMode)
            if let memo, memo.compatible(viewport: CGSize(width: viewport.width, height: viewport.height),
                                         fontGeneration: gen, quirks: quirksMode, limitedQuirks: limitedQuirksMode) {
                memoUse = memo
                memoDirty = memo.dirtySubtrees(root: root, styleMap: styleMap)
            }
        }
        let memoCheckMs = (CFAbsoluteTimeGetCurrent() - memoStart) * 1000

        // Root layout: full viewport width, origin at (0, 0)
        _ = layoutNode(
            root,
            availableWidth: viewport.width,
            parentContentOrigin: CGPoint.zero,
            depth: 0
        )

        // Anything still deferred had no positioned ancestor: the initial
        // containing block (the viewport) is its containing block.
        finalizeViewportPositionedBoxes()
        finalizeStickyConstraints()
        // `outside` list markers, next to their item's first line box now that every box has its final position.
        placeOutsideListMarkers()

        // Sanitize all frames: NaN, Infinity, or absurdly large values
        // crash UIScrollView and cause "CALayer position contains NaN".
        // CGFloat.greatestFiniteMagnitude (~1.8e+308) passes `.isFinite`
        // but is effectively infinite for layout — it originates from
        // resolveMaxWidth/resolveMaxHeight defaults and column flex with
        // no explicit height. Clamp everything to a reasonable max.
        // UA `<button>` content centring, after every sizing path (block,
        // inline-block, flex stretch) has settled.
        centreButtonContents(root)
        // Inline SVG content: the geometry of every shape/`g`/`use` under an
        // `<svg>`, now that each svg box is final (CSSSVGGeometryLayout.swift).
        Self.placeSVGContent(root: root, style: { [boxed = self.styleMap] n in boxed[n.id]?.style },
                             rects: &results, fragmentRects: &fragmentRects,
                             inlinePaintBoxes: &inlinePaintBoxes, runFrames: &runFrames)
        computeVisualRects(root)

        // Sanity pass: non-finite values become 0, finite ones saturate at WebKit's LayoutUnit range
        // (`CSSLayoutEngine.maxLayoutCoordinate`). Until 2026-10-21 anything beyond 100 000 px was *zeroed*: a social
        // site's virtualized feed grows past 100 000 px, html/body/#screen-root became 0 px tall and screen-root's
        // `overflow: hidden` clipped every post — a white page with the video still playing.
        var output = results
        for (id, rect) in output {
            if let fixed = Self.saneLayoutRect(rect) { output[id] = fixed }
        }

        // Store metrics from this pass
        self.lastMaxDepthReached = currentMaxDepth
        self.lastNodeCount = currentNodeCount
        self.lastFixedNodeIDs = fixedNodeIDs
        self.lastStickyConstraints = stickyConstraints
        self.lastFragmentRects = fragmentRects
        self.lastInlinePaintBoxes = inlinePaintBoxes
        self.lastRunFrames = runFrames
        self.lastVisualRects = visualRects
        self.lastCollapsedBorders = collapsedBorders
        self.lastTrailingStaticCursors = trailingStaticCursors
        if let rec = memoRecord {
            let t = CFAbsoluteTimeGetCurrent()
            rec.recordTree(root: root, styleMap: styleMap)
            lastMemo = rec
            if CSSLayoutMemo.debug {
                print(String(format: "[LayoutMemo] %@ hits=%d misses=%d reused=%d dirty=%d entries=%d snapshots=%d check=%.1fms record=%.1fms",
                             memoUse == nil ? "fresh" : "reuse", memoHits, memoMisses, memoReusedNodes, memoDirty.count,
                             rec.entries.count, rec.snapshotNodes, memoCheckMs, (CFAbsoluteTimeGetCurrent() - t) * 1000))
            }
        }
        memoUse = nil
        memoRecord = nil
        memoDirty = []
        memoClaimSeq = [:]

        // Clear references for memory
        self.styleMap = [:]
        self.widthDependentResolved = []
        self.textMeasurer = nil
        self.viewport = nil
        self.results = [:]
        return output
    }

    /// Resets every per-pass field and installs the pass inputs. Shared by `computeLayout` and the incremental relayout
    /// of a subtree (`relayoutIncrementally`, `CSSLayoutInvalidation.swift`), so a field added to the pass is reset for
    /// both.
    ///
    /// `lazyBoxing` (perf fix: flush cost): box each style on first read
    /// (`BoxedStyleMap`) instead of all of them here, and leave the
    /// page-wide fast-path flags (`hasPercentEdges`, `hasWidthDependentValues`,
    /// `hasSkippedContent`) false — the caller sets them for what it lays out
    /// (`pinPassFlags(forSubtree:)`). An incremental relayout of one subtree
    /// then boxes that subtree, not the document.
    func beginLayoutPass(
        styleMap: [UUID: ResolvedStyle],
        viewport: CSSViewport,
        textMeasurer: TextMeasurer,
        quirksMode: Bool,
        limitedQuirksMode: Bool,
        lazyBoxing: Bool = false
    ) {
        self.quirksMode = quirksMode
        self.limitedQuirksMode = limitedQuirksMode
        var percentEdges = false
        var intrinsicSizing = false
        var skipped = false
        if lazyBoxing {
            self.styleMap = BoxedStyleMap(lazy: styleMap, quirkyMarginsUsedAsZero: true)
        } else {
            self.styleMap = BoxedStyleMap(boxed: styleMap.mapValues { s in
                if !s.paddingPercent.isEmpty || !s.marginPercent.isEmpty { percentEdges = true }
                if s.widthSizing != nil || s.minWidthSizing != nil || s.maxWidthSizing != nil {
                    intrinsicSizing = true
                }
                if s.isSkippedContent { skipped = true }
                if s.uaQuirkyMargins != 0 {
                    // HTML §15.3.9 margin collapsing quirks: the UA default margin is used as 0; the computed style
                    // keeps it.
                    var q = s
                    if q.uaQuirkyMargins & 1 != 0 { q.margin.top = 0; q.marginPercent.top = nil; q.marginPercent.topCalc = nil }
                    if q.uaQuirkyMargins & 2 != 0 { q.margin.bottom = 0; q.marginPercent.bottom = nil; q.marginPercent.bottomCalc = nil }
                    return BoxedStyle(q)
                }
                return BoxedStyle(s)
            })
        }
        self.hasSkippedContent = skipped
        self.hasPercentEdges = percentEdges
        self.hasWidthDependentValues = percentEdges || intrinsicSizing
        self.widthDependentResolved = []
        self.textMeasurer = textMeasurer
        self.viewport = viewport
        self.results = [:]
        self.valueParser = CSSValueParser(viewport: viewport)
        self.currentMaxDepth = 0
        self.currentNodeCount = 0
        self.deferredAbsolutes = []
        self.fixedBoxes = []
        self.stickyBoxes = []
        self.trailingStaticCursors = [:]
        self.fragmentRects = [:]
        self.inlinePaintBoxes = [:]
        self.runFrames = [:]
        self.atomicRunBox = [:]
        self.splitInlineParts = [:]
        self.inlineLineBaselines = [:]
        self.stickyConstraints = [:]
        self.fixedNodeIDs = []
        // The initial containing block: percentage heights at the root resolve
        // against the viewport, which is what lets `html { height: 100% }` and
        // then `body { height: 100% }` chain down to the viewport height.
        self.percentHeightBase = viewport.height
        self.floatContexts = [:]
        self.floatLayoutInProgress = []
        self.shrinkToFitContentWidth = [:]
        self.clearanceByNode = [:]
        self.floatAvoidanceX = [:]
        self.clearanceCutBottom = []
        self.anonymousTables = [:]
        self.anonymousRowCells = [:]
        self.anonymousTableMembers = []
        self.orphanTableMembers = [:]
        self.tableSizingCache = [:]
        self.tableBaselines = [:]
        if self.anonymousBoxCache.count > 4096 { self.anonymousBoxCache = [:] }
    }

    // MARK: - Core Layout

    /// Lay out a single node and its descendants.
    /// Returns the outer size (including margin) consumed by this node.
    @discardableResult
    func layoutNode(
        _ node: HNode,
        availableWidth: CGFloat,
        parentContentOrigin: CGPoint,
        depth: Int
    ) -> CGSize {
        // Out of stack (not out of a node count): the box is laid out as one
        // empty block, `[Layout] depth limit` (CSSLayoutDepth.swift).
        guard depth < maxDepth else {
            return layoutBeyondStackLimit(node, availableWidth: availableWidth,
                                          parentContentOrigin: parentContentOrigin, depth: depth)
        }
        currentNodeCount += 1
        if depth > currentMaxDepth { currentMaxDepth = depth }

        switch node.nodeType {
        case .document, .documentFragment:
            return layoutBlockContainer(
                node,
                boxed: nil,
                availableWidth: availableWidth,
                parentContentOrigin: parentContentOrigin,
                depth: depth
            )
        case .element:
            let size: CGSize
            if memoActive {
                if let reused = memoReuse(node, availableWidth: availableWidth, parentContentOrigin: parentContentOrigin, depth: depth) {
                    size = reused
                } else {
                    let probe = memoBeginRecord(node, availableWidth: availableWidth, parentContentOrigin: parentContentOrigin, depth: depth)
                    size = layoutElement(node, availableWidth: availableWidth, parentContentOrigin: parentContentOrigin, depth: depth)
                    if let probe { memoEndRecord(probe, node, size: size) }
                }
            } else {
                size = layoutElement(
                    node,
                    availableWidth: availableWidth,
                    parentContentOrigin: parentContentOrigin,
                    depth: depth
                )
            }
            // A closed `details`' content-slot child is laid out but adds no height to the flow.
            if hasSkippedContent, skippedContentCollapsesHeight(node) {   // content-visibility children keep their flow
                return CGSize(width: size.width, height: 0)
            }
            return size
        case .text:
            return layoutTextNode(
                node,
                availableWidth: availableWidth,
                parentContentOrigin: parentContentOrigin
            )
        case .comment:
            return .zero
        }
    }

    // MARK: - Element Layout

    func layoutElement(
        _ node: HNode,
        availableWidth: CGFloat,
        parentContentOrigin: CGPoint,
        depth: Int
    ) -> CGSize {
        // Single dictionary lookup — 8-byte reference, no 1712-byte struct copy
        let boxed = styleMap[node.id]
        let display = replacedLayoutDisplay(node, boxed?.style.display ?? .block)

        // Skip hidden elements entirely
        guard display != .none else { return .zero }

        // Skip non-content tags
        if let tag = node.tagName {
            if Self.skipTags.contains(tag) { return .zero }
        }

        // display:contents — children participate in parent's flow, this node is transparent
        if display == .contents {
            return .zero
        }

        // Positioned elements (absolute/fixed) are handled by their containing block,
        // not by normal flow. Return zero size for normal flow accounting.
        let position = boxed?.style.position ?? .static
        if position == .absolute || position == .fixed {
            return .zero
        }

        // In-flow box: its containing block is the parent, whose content width
        // is `availableWidth`. Resolve everything that needs it (percentage
        // margin/padding, intrinsic sizing keywords) before any of the layout
        // functions below read the style.
        resolveWidthDependentValues(node, containingWidth: availableWidth, depth: depth)

        // CSS 2.2 §9.5: a float is taken out of the flow. Its containing block
        // is the parent's content box (`parentContentOrigin.x`, `availableWidth`)
        // and it may not be placed above the current flow position
        // (`parentContentOrigin.y`); it consumes no space in the flow, so every
        // caller's cursor stays where it is.
        if layoutFloatIfFloating(node, boxed: boxed, availableWidth: availableWidth,
                                 parentContentOrigin: parentContentOrigin, depth: depth) {
            return .zero
        }

        // Tables get the CSS table layout algorithm (plan §7 item 7).
        if isTableElement(node, display: display) {
            return layoutTableElement(node, boxed: boxed, availableWidth: availableWidth,
                                      parentContentOrigin: parentContentOrigin, depth: depth)
        }

        // This frame is on the recursion path: no `ResolvedStyle` here. Every
        // formatting context but the block container materialises its style in
        // its own out-of-line helper (CSSLayoutDepth.swift).
        switch display {
        case .block, .listItem:
            // An HTML table part (`<tr>`, `<td>`, `<tbody>`… on its UA keyword) is a table-internal box: outside a
            // table box it gets its anonymous table.
            if display == .block, let partDisplay = htmlTablePartDisplay(boxed) {
                return layoutInternalTableBox(node, boxed: boxed, display: partDisplay,
                                              availableWidth: availableWidth,
                                              parentContentOrigin: parentContentOrigin, depth: depth)
            }
            return layoutBlockContainer(
                node, boxed: boxed,
                availableWidth: availableWidth,
                parentContentOrigin: parentContentOrigin,
                depth: depth
            )
        case .flex, .inlineFlex:
            return layoutFlexElement(node, boxed: boxed, inline: display == .inlineFlex,
                                     availableWidth: availableWidth,
                                     parentContentOrigin: parentContentOrigin, depth: depth)
        case .inline:
            return layoutBlockContainer(
                node, boxed: boxed,
                availableWidth: availableWidth,
                parentContentOrigin: parentContentOrigin,
                depth: depth
            )
        case .inlineBlock:
            return layoutInlineBlockElement(node, boxed: boxed, availableWidth: availableWidth,
                                            parentContentOrigin: parentContentOrigin, depth: depth)
        case .grid, .inlineGrid:
            return layoutGridElement(node, boxed: boxed, inline: display == .inlineGrid,
                                     availableWidth: availableWidth,
                                     parentContentOrigin: parentContentOrigin, depth: depth)
        case .table, .inlineTable:
            // Reached only for a non-`<table>` element with `display: table`;
            // `isTableElement` short-circuits real tables above.
            return layoutTableElement(node, boxed: boxed, availableWidth: availableWidth,
                                      parentContentOrigin: parentContentOrigin, depth: depth)
        case .tableRow, .tableRowGroup, .tableCell, .tableCaption,
             .tableColumn, .tableColumnGroup:
            // An internal table box outside any table formatting context: CSS 2.2 §17.2.1 wraps it (and its consecutive
            // table-internal siblings) in anonymous rows and an anonymous table. Otherwise — a cell a table is laying
            // out, or a parent that is not a block container — it is a block.
            return layoutInternalTableBox(node, boxed: boxed, display: display,
                                          availableWidth: availableWidth,
                                          parentContentOrigin: parentContentOrigin, depth: depth)
        case .none, .contents:
            return .zero
        }
    }

    /// CSS Display 3 §2 / HTML §15.4-15.5: a replaced element or a form widget (`input`, `textarea`, `select`, `meter`,
    /// `progress`) has no inner formatting context of its own — `display: flex | grid` keeps only its outer type, so it
    /// is laid out as a block-level (or atomic inline-level) box of the control/replaced kind. a search site's
    /// `textarea.gLFyf { display: flex }` was laid out as an empty flex container: 24 px (its 12 px borders) instead of
    /// WebKit's 48. Computed `display` keeps the specified value (WebKit reports `flex`). `<button>` is not in the
    /// list: its inner display applies (HTML §15.5.2).
    @inline(never)
    func replacedLayoutDisplay(_ node: HNode, _ display: CSSDisplay) -> CSSDisplay {
        switch display {
        case .flex, .grid, .inlineFlex, .inlineGrid:
            guard let tag = node.tagName,
                  Self.replacedElements.contains(tag) || tag == "meter" || tag == "progress" || tag == "audio"
                    || (tag == "object" && StyleResolver.objectIsReplaced(node))
            else { return display }
            return (display == .flex || display == .grid) ? .block : .inlineBlock
        default:
            return display
        }
    }

    /// CSS 2.2 §10.4 for a shrink-to-fit inline-block (`layoutInlineBlock`, kept out of its recursive frame): the
    /// tentative content width clamped by `max-width` then `min-width` (percentages against the containing block, both
    /// converted out of `box-sizing: border-box`), as floats (`CSSFloatLayout`) and abspos boxes do. mw1-mw3.
    @inline(never)
    func inlineBlockMinMaxClampedWidth(_ width: CGFloat, style: ResolvedStyle, box: BoxModel,
                                       containingWidth: CGFloat) -> CGFloat {
        let edges = box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight
        var minW = resolveMinWidth(style: style, availableWidth: containingWidth)
        var maxW = resolveMaxWidth(style: style, availableWidth: containingWidth)
        if style.boxSizing == .borderBox {
            if minW > 0 { minW = max(0, minW - edges) }
            if maxW < .greatestFiniteMagnitude { maxW = max(0, maxW - edges) }
        }
        return clampDimension(width, min: minW, max: maxW)
    }

    // MARK: - Block Container Layout

    /// Lay out a block-level element with block flow children.
    /// The ResolvedStyle is materialized once for box model resolution,
    /// then the recursive child layout uses only primitives (BoxModel, CGFloat).
    /// After all children return, the style is re-read for height/frame finalization.
    func layoutBlockContainer(
        _ node: HNode,
        boxed: BoxedStyle?,
        availableWidth: CGFloat,
        parentContentOrigin: CGPoint,
        depth: Int
    ) -> CGSize {
        // This frame is on the recursion path (one per block level), so it
        // holds references and scalars only: the work before the child loop is
        // `beginBlockContainer`, after it `finishBlockContainer`, and the
        // per-child cases that are not an in-flow block are out of line too
        // (CSSLayoutDepth.swift).
        let block = beginBlockContainer(node, boxed: boxed, availableWidth: availableWidth,
                                        parentContentOrigin: parentContentOrigin, depth: depth)
        let flow = block.flow
        let contentOriginY = block.contentOrigin.y
        var cursorY: CGFloat = 0

        for group in block.groups {
            cursorY += group.collapseOffset

            switch group.group {
            case .block(let child):
                let childBoxed = styleMap[child.id]
                // Absolutely/fixed positioned children are queued with their
                // static position; `display: contents` children lay out their
                // children as ours.
                if blockChildLeavesFlow(child, childBoxed: childBoxed, block: block,
                                        cursorY: &cursorY, depth: depth) {
                    continue
                }

                // `clear` (§9.5.2) and float avoidance by BFC roots (§9.5).
                // Floats themselves are placed by `layoutElement`.
                flowBeforeBlockChild(child, childBoxed: childBoxed, flow: flow,
                                     contentOrigin: block.contentOrigin,
                                     contentWidth: block.contentWidth, cursorY: &cursorY)
                // §8.3.1: margins do not collapse through clearance — if a box in
                // the child's leading chain got clearance, the helper moves the
                // cursor, rolls the floats back and asks for one more layout.
                var childSize: CGSize
                repeat {
                    childSize = layoutNode(
                        child,
                        availableWidth: flow.childWidth,
                        parentContentOrigin: CGPoint(x: flow.childX, y: contentOriginY + cursorY),
                        depth: depth + 1
                    )
                } while flowAfterBlockChild(child, childBoxed: childBoxed, flow: flow, cursorY: &cursorY)
                cursorY += childSize.height
                flowCommitBlockChild(child, childBoxed: childBoxed, flow: flow)

            case .inlineRun(let nodes):
                cursorY += layoutBlockInlineRunGroup(nodes, block: block, cursorY: cursorY, depth: depth)
            }
        }

        // After all recursive children have returned: out-of-flow children,
        // §8.3.1 last-child margin, floats, then the frame (`finalizeBlockFrame`).
        return finishBlockContainer(block, cursorY: cursorY, availableWidth: availableWidth,
                                    parentContentOrigin: parentContentOrigin, depth: depth)
    }

    // MARK: - Quirks-mode sizing

    /// Quirks Mode §3.5 percentage height calculation quirk (quirks mode only):
    /// a percentage height looks past an ancestor whose `height` is `auto` to
    /// the next one up — ultimately the initial containing block — unless that
    /// ancestor is a table cell or absolutely positioned (step 2/4 of the
    /// standard's algorithm). So an auto-height block container hands its own
    /// percentage base (the outer one) down to its children instead of `nil`.
    func quirksPercentHeightPassesThrough(_ style: ResolvedStyle) -> Bool {
        guard quirksMode else { return false }
        if style.position == .absolute || style.position == .fixed { return false }
        if style.computedDisplay == "table-cell" { return false }
        return style.height == nil && style.heightPercent == nil
            && style.heightCalcExpr == nil && style.heightSizing == nil
    }

    /// Quirks Mode §3.6 "the html element fills the viewport" and §3.7 "the body
    /// element fills the html element" (quirks mode only): an `auto`-height
    /// document element's border box is at least the viewport height minus its
    /// margins; an `auto`-height, in-flow, non-floated `body` (the first body
    /// child of the document element) is at least the html element's content
    /// box height minus its own margins. Returns that minimum as a *content*
    /// height, or nil when the quirk does not apply.
    func quirksFillContentHeight(_ node: HNode, style: ResolvedStyle, box: BoxModel) -> CGFloat? {
        guard quirksMode, let tag = node.tagName,
              style.height == nil, style.heightPercent == nil, style.heightCalcExpr == nil,
              style.heightSizing == nil else { return nil }
        let verticalEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        if tag == "html", node.parent?.nodeType == .document {
            return max(0, viewport.height - box.marginTop - box.marginBottom - verticalEdge)
        }
        guard tag == "body", let html = node.parent, html.tagName == "html",
              html.parent?.nodeType == .document,
              html.flatTreeChildren.first(where: { $0.tagName == "body" }) == node,
              style.position != .absolute, style.position != .fixed, style.cssFloat == .none,
              let hs = styleMap[html.id]?.style else { return nil }
        let htmlEdge = hs.padding.top + hs.padding.bottom
            + (hs.border.topWidth ?? hs.border.width) + (hs.border.bottomWidth ?? hs.border.width)
        let htmlContent: CGFloat
        if let h = hs.height {
            htmlContent = hs.boxSizing == .borderBox ? max(0, h - htmlEdge) : h
        } else if hs.heightPercent != nil || hs.heightCalcExpr != nil || hs.heightSizing != nil {
            return nil
        } else {
            htmlContent = max(0, viewport.height - hs.margin.top - hs.margin.bottom - htmlEdge)
        }
        return max(0, htmlContent - box.marginTop - box.marginBottom - verticalEdge)
    }

    /// Finalize the block container's frame after children have been laid out.
    /// Separated so the ResolvedStyle materialization for height/centering
    /// doesn't share a stack frame with the recursive child layout.
    func finalizeBlockFrame(
        node: HNode, boxed: BoxedStyle?, box: BoxModel,
        cursorY: CGFloat, contentWidth: CGFloat,
        availableWidth: CGFloat, parentContentOrigin: CGPoint,
        absoluteChildren: [(HNode, ResolvedStyle, CGPoint)],
        absQueueMark: Int,
        depth: Int
    ) -> CGSize {
        let style = boxed?.style ?? ResolvedStyle()
        // size containment (Containment 2 §3.1) sizes the box as if it had no contents: an auto height is 0.
        let cursorY = style.containsSize ? 0 : cursorY

        // Resolve final height
        let verticalEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        let contentHeight: CGFloat
        if usesReplacedSizing(node) {
            // CSS 2.2 §10.6.2: the same model that gave the width.
            contentHeight = replacedBlockContentSize(node, boxed: boxed, availableWidth: availableWidth).height
        } else if let explicitH = resolveHeightAgainstCB(style: style) {
            var h: CGFloat
            if style.boxSizing == .borderBox {
                h = max(0, explicitH - verticalEdge)
            } else {
                h = explicitH
            }
            // NOTE: the explicit height used to be scaled by `contentWidth /
            // declaredWidth` whenever the declared width had been shrunk, to keep
            // a "responsive fallback" ratio. A declared width is no longer shrunk
            // to its container at all (CSS 2.1 §10.3.3), so the only thing that
            // can still shrink it is `max-width` — and `max-width` does not touch
            // the height of a *non-replaced* box (§10.4 only ties the two together
            // for replaced elements, which `replacedIntrinsicSize` handles).
            // CSSLayoutTest 367 measured 60x1.7 against WebKit's 60x8.
            contentHeight = h
        } else if let ar = style.aspectRatio, ar > 0 {
            // Sizing 4 §5.1-§5.2: the ratio (of the `box-sizing` box) with `min-height: auto` letting content grow it.
            contentHeight = max(cursorY, aspectRatioContentHeight(style: style, box: box,
                                                                  contentWidth: contentWidth))
        } else if cursorY == 0,
                  let tag = node.tagName,
                  isEmptyReplacedElement(node) {
            // Form controls: the control kind's intrinsic content height (`Layout/CSSFormControlSizing.swift`; the
            // UA/theme `min-height` is applied by the clamp below).
            if let control = formControlIntrinsicContentHeight(node, style: style, box: box) {
                _ = tag
                contentHeight = control
            } else {
                // Intrinsic size from __intrinsicWidth/Height, the width/height
                // attributes or aspect-ratio; 0 when nothing is known yet.
                contentHeight = replacedIntrinsicSize(node, style: style, containerWidth: contentWidth).height
            }
        } else {
            // CSS 2.2 §10.6.3: an empty block's auto height is 0 whatever its background — images never size a box (a
            // 16:9 "fallback" here made a search site's empty sprite-preload div 217 px tall).
            contentHeight = cursorY
        }

        // Clamp by min/max height (convert from border-box to content-box when needed)
        var minH = resolveMinHeightAgainstCB(style: style)
        var maxH = resolveMaxHeightAgainstCB(style: style)
        if style.boxSizing == .borderBox {
            if minH > 0 { minH = max(0, minH - verticalEdge) }
            if maxH < CGFloat.greatestFiniteMagnitude { maxH = max(0, maxH - verticalEdge) }
        }
        let clampedContentHeight = clampDimension(
            max(contentHeight, quirksFillContentHeight(node, style: style, box: box) ?? 0),
            min: minH,
            max: maxH
        )

        // Compute this element's full frame
        let totalWidth = box.marginLeft + box.borderLeft + box.paddingLeft +
                          contentWidth +
                          box.paddingRight + box.borderRight + box.marginRight
        let totalHeight = box.marginTop + box.borderTop + box.paddingTop +
                           clampedContentHeight +
                           box.paddingBottom + box.borderBottom + box.marginBottom

        let borderBoxFrame = CGRect(
            x: parentContentOrigin.x + box.marginLeft,
            y: parentContentOrigin.y + box.marginTop,
            width: box.borderLeft + box.paddingLeft + contentWidth + box.paddingRight + box.borderRight,
            height: box.borderTop + box.paddingTop + clampedContentHeight + box.paddingBottom + box.borderBottom
        )

        // Adjust for margin:auto centering — and for `text-align: -webkit-center` on the containing block, which WebKit
        // applies to a narrower block child with non-auto margins too (`<center>`, `caption`,
        // `RenderBox::computeInlineDirectionMargins`).
        var finalFrame = borderBoxFrame
        // §10.3.3 auto / over-constrained inline margins (one auto margin
        // absorbs everything; rtl ignores margin-left): `blockInlineAxisOffset`.
        if let marginX = blockInlineAxisOffset(node, style: style, box: box,
                                               borderBoxWidth: finalFrame.width,
                                               contentWidth: contentWidth,
                                               availableWidth: availableWidth) {
            let newX = parentContentOrigin.x + marginX
            let dx = newX - finalFrame.origin.x
            finalFrame.origin.x = newX
            if abs(dx) > 0.1 {
                // `flowChildren`: the generated boxes move with the element.
                for child in PseudoElementStore.shared.flowChildren(of: node) {
                    offsetSubtree(child, dx: dx, dy: 0)
                }
                // Static positions were taken before the move.
                dropTrailingStaticCursor(node)
            }
        }

        results[node.id] = finalFrame

        // position:relative: visually offset without affecting normal flow
        applyRelativeOffset(node: node, style: style, availableWidth: availableWidth)
        // The static positions stay where the unshifted box put them.
        if results[node.id] != finalFrame { dropTrailingStaticCursor(node) }

        // Layout absolutely positioned children (use results[node.id] which may
        // have been shifted by relative offset)
        let actualFrame = results[node.id] ?? finalFrame
        // CSS 2.1 §10.1: the containing block of an absolutely positioned box is the *padding* box of its nearest
        // positioned ancestor — not the content box. Using the content box made `top:0` land below the padding and
        // `height:100%` resolve to the content height (a product site's hero `.tile-link` / `.tile-image- wrapper` were
        // 39px low and 82px short).
        let containingOrigin = CGPoint(
            x: actualFrame.origin.x + box.borderLeft,
            y: actualFrame.origin.y + box.borderTop
        )
        let containingSize = CGSize(
            width: box.paddingLeft + contentWidth + box.paddingRight,
            height: box.paddingTop + clampedContentHeight + box.paddingBottom
        )

        noteStickyBox(node, style: style)

        placeAbsoluteChildren(
            absoluteChildren,
            containerStyle: style,
            containingOrigin: containingOrigin,
            containingSize: containingSize,
            containerFrame: actualFrame,
            queueMark: absQueueMark,
            containerNode: node,
            depth: depth + 1
        )

        return CGSize(width: totalWidth, height: totalHeight)
    }

    // MARK: - Flex Container Layout

    /// CSS Flexbox 1 §9. One function per phase in `Layout/CSSFlexLayout.swift`,
    /// sharing a `FlexLayoutState`; this entry point only sequences them.
    func layoutFlexContainer(
        _ node: HNode,
        style: ResolvedStyle,
        availableWidth: CGFloat,
        parentContentOrigin: CGPoint,
        depth: Int
    ) -> CGSize {
        // Consume the stretch hint immediately: it belongs to *this* container only. Leaving it set let every nested
        // `height: auto` flex container inherit the outer definite cross size (a product site's flyout menu list came
        // out 8 210 px tall, one 724 px row per item).
        let crossOverride = stretchedCrossOverride
        stretchedCrossOverride = nil
        var s = makeFlexLayoutState(node, style: style, availableWidth: availableWidth,
                                    parentContentOrigin: parentContentOrigin, depth: depth,
                                    crossOverride: crossOverride)
        flexCollectItems(&s, style: style)            // 1  §4, §9.1
        flexDetermineBaseSizes(&s, style: style)      // 2  §9.2
        flexCollectLines(&s, style: style)            // 3  §9.3
        flexResolveFlexibleLengths(&s)                // 4  §9.7
        flexDetermineCrossSizes(&s, style: style)     // 5  §9.4 steps 7-8
        flexAlignContent(&s, style: style)            // 8  §9.4 steps 15-16 (line cross sizes/positions)
        flexAlignMainAxis(&s, style: style)           // 6  §9.5
        flexAlignCrossAxis(&s, style: style)          // 7  §9.6
        flexPlaceItems(&s, style: style)              // 9  frames, mirroring, relative offsets
        return flexFinishContainer(&s, style: style)  // 9  container size, abspos children
    }

    // MARK: - Inline-Block Layout

    func layoutInlineBlock(
        _ node: HNode,
        style: ResolvedStyle,
        availableWidth: CGFloat,
        parentContentOrigin: CGPoint,
        depth: Int
    ) -> CGSize {
        // Inline-block: width is intrinsic (shrink-to-fit) unless explicit
        let box = resolveBoxModel(style: style, availableWidth: availableWidth)
        let absQueueMark = deferredAbsolutes.count

        let resolvedWidth: CGFloat
        let replacedSize = usesReplacedSizing(node)
            ? replacedBlockContentSize(node, style: style, availableWidth: availableWidth) : nil
        if let replacedSize {
            // Inline replaced box (img, video, canvas, iframe, embed, svg…): CSS 2.2 §10.3.2 / §10.6.2.
            resolvedWidth = replacedSize.width
        } else if resolveWidth(style: style, availableWidth: availableWidth) != nil {
            // `box.contentWidth` is the same explicit width already clamped by
            // `min-width`/`max-width` and converted out of `box-sizing`. Using the
            // raw value here ignored `max-width` on every inline-block, which is
            // the rule that keeps `<img width="40">` inside its column.
            resolvedWidth = box.contentWidth
        } else if let control = formControlUsedContentWidth(node, style: style, box: box,
                                                            availableWidth: availableWidth) {
            // A control is never shrunk to its line.
            resolvedWidth = control
        } else if isEmptyReplacedElement(node) {
            let intrinsic = replacedIntrinsicSize(node, style: style, containerWidth: box.contentWidth)
            resolvedWidth = max(0, min(intrinsic.width, box.contentWidth))
        } else if node.tagName == "marquee" {
            // WebKit `RenderBox::sizesLogicalWidthToFitContent`: a marquee is an
            // inline-block that sizes like a block (fills the line; m03).
            resolvedWidth = box.contentWidth
        } else {
            // Shrink-to-fit (CSS 2.1 §10.3.5) is
            // `min(max(preferred-minimum, available), preferred)`. The
            // `max(preferred-minimum, …)` half was missing, so an inline-block
            // holding an unbreakable token was clamped to its container and wrapped
            // mid-token instead of overflowing — which made
            // `overflow-wrap: break-word` (min-content unchanged, must overflow)
            // indistinguishable from `anywhere` (min-content = widest cluster, must
            // fit). Cases 404-406.
            let paddingH = box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight
            let preferredMinimum = max(0, measureMinContentWidth(
                node, style: style, depth: depth, ignoringSpecifiedWidth: true) - paddingH)
            // The *preferred* width is the max-content width, measured with no
            // soft wrap at all — `measureIntrinsicSize` is constrained by
            // `availableWidth` and so returns the already-wrapped width, which
            // made `min(preferred, available)` collapse to the wrapped width and
            // a box could never be told to fill its line (404/406 were 39 px
            // against WebKit's 40).
            let preferred = max(preferredMinimum, max(0, measureMaxContentWidth(
                node, style: style, depth: depth, ignoringSpecifiedWidth: true) - paddingH))
            // CSS 2.1 §10.3.5 verbatim:
            //   shrink-to-fit = min(max(preferred minimum, available), preferred) then §10.4: the tentative width is
            //   clamped by max-width / min-width (a search site's "Sign in" pill: `min-width: 75px` on a 67 px label).
            resolvedWidth = inlineBlockMinMaxClampedWidth(
                min(max(preferredMinimum, box.contentWidth), preferred),
                style: style, box: box, containingWidth: availableWidth)
        }

        // Use the original box model for frame construction — resolving again
        // with a different availableWidth would give different percentage paddings.
        let contentOrigin = CGPoint(
            x: parentContentOrigin.x + box.marginLeft + box.borderLeft + box.paddingLeft,
            y: parentContentOrigin.y + box.marginTop + box.borderTop + box.paddingTop
        )

        let groups = replacedSkipsChildren(node) ? [] : mergeFloatsIntoInlineRuns(
            groupChildren(PseudoElementStore.shared.flowChildren(of: node), styleMap: styleMap))
        var cursorY: CGFloat = 0
        let savedPercentBase = percentHeightBase
        percentHeightBase = definiteContentHeight(style: style, box: box, contentWidth: resolvedWidth)
        // An inline-block is a BFC root (CSS 2.2 §9.4.1): its floats are its
        // own and its auto height contains them (§10.6.7).
        let previousFloatContext = beginFloatContext(node)
        for group in groups {
            switch group.group {
            case .block(let child):
                let childSize = layoutNode(child, availableWidth: resolvedWidth, parentContentOrigin: CGPoint(x: contentOrigin.x, y: contentOrigin.y + cursorY), depth: depth + 1)
                cursorY += childSize.height
            case .inlineRun(let nodes):
                let runSize = layoutInlineRun(nodes, availableWidth: resolvedWidth, origin: CGPoint(x: contentOrigin.x, y: contentOrigin.y + cursorY), parentNode: node, depth: depth)
                cursorY += runSize.height
            }
        }
        percentHeightBase = savedPercentBase
        cursorY = endFloatContext(node, previous: previousFloatContext,
                                  contentTop: contentOrigin.y, contentHeight: cursorY)

        let resolvedH = resolveHeightAgainstCB(style: style)
        let inlineVerticalEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        let contentHeight: CGFloat
        if let replacedSize {
            contentHeight = replacedSize.height
        } else if let resolvedH {
            if style.boxSizing == .borderBox {
                contentHeight = max(0, resolvedH - inlineVerticalEdge)
            } else {
                contentHeight = resolvedH
            }
        } else if let ar = style.aspectRatio, ar > 0 {
            contentHeight = max(cursorY, aspectRatioContentHeight(style: style, box: box,
                                                                  contentWidth: resolvedWidth))
        } else if cursorY == 0,
                  let tag = node.tagName,
                  isEmptyReplacedElement(node) {
            // Form controls: the control kind's intrinsic content height (`Layout/CSSFormControlSizing.swift`).
            if let control = formControlIntrinsicContentHeight(node, style: style, box: box) {
                _ = tag
                contentHeight = control
            } else {
                contentHeight = replacedIntrinsicSize(node, style: style, containerWidth: resolvedWidth).height
            }
        } else {
            // CSS 2.2 §10.6.3 (as in finalizeBlockFrame): no background-image height fallback.
            contentHeight = cursorY
        }
        var inlineMinH = resolveMinHeightAgainstCB(style: style)
        var inlineMaxH = resolveMaxHeightAgainstCB(style: style)
        if style.boxSizing == .borderBox {
            if inlineMinH > 0 { inlineMinH = max(0, inlineMinH - inlineVerticalEdge) }
            if inlineMaxH < CGFloat.greatestFiniteMagnitude { inlineMaxH = max(0, inlineMaxH - inlineVerticalEdge) }
        }
        let clampedHeight = clampDimension(contentHeight, min: inlineMinH, max: inlineMaxH)

        let frame = CGRect(
            x: parentContentOrigin.x + box.marginLeft,
            y: parentContentOrigin.y + box.marginTop,
            width: box.borderLeft + box.paddingLeft + resolvedWidth + box.paddingRight + box.borderRight,
            height: box.borderTop + box.paddingTop + clampedHeight + box.paddingBottom + box.borderBottom
        )
        results[node.id] = frame

        // position:relative: visually offset without affecting normal flow
        applyRelativeOffset(node: node, style: style, availableWidth: availableWidth)
        noteStickyBox(node, style: style)
        // Its out-of-flow children.
        placeInlineBlockOutOfFlow(node, style: style, box: box, queueMark: absQueueMark, depth: depth)

        return CGSize(
            width: box.marginLeft + frame.width + box.marginRight,
            height: box.marginTop + frame.height + box.marginBottom
        )
    }

    // MARK: - Text Node Layout

    func layoutTextNode(
        _ node: HNode,
        availableWidth: CGFloat,
        parentContentOrigin: CGPoint
    ) -> CGSize {
        guard let text = node.textContent else { return .zero }
        // Read individual fields via the 8-byte boxed reference — no 1712-byte copy
        let parentBoxed = node.parent.flatMap { styleMap[$0.id] }
        let ws = parentBoxed?.style.whiteSpace ?? .normal
        let tt = parentBoxed?.style.textTransform ?? .none
        let normalized = normalizeStandaloneWhitespace(text, whiteSpace: ws)
        let trimmed = applyTextTransform(normalized, transform: tt)
        guard !trimmed.isEmpty else { return .zero }

        let effectiveMaxWidth = (ws == .nowrap || ws == .pre) ? CGFloat.greatestFiniteMagnitude : availableWidth
        let size = textMeasurer.measureText(trimmed, boxedStyle: parentBoxed, maxWidth: effectiveMaxWidth)
        let frame = CGRect(origin: parentContentOrigin, size: size)
        results[node.id] = frame
        return size
    }

    // MARK: - Inline Run Layout

    /// Layout a sequence of inline nodes (text, <span>, <a>, etc.) as a single measured block.
    func layoutInlineRun(
        _ nodes: [HNode],
        availableWidth: CGFloat,
        origin: CGPoint,
        parentNode: HNode,
        depth: Int = 1
    ) -> CGSize {
        guard !nodes.isEmpty else { return .zero }
        guard depth < maxDepth else { return .zero }

        // CSS 2.1 §9.2.1.1: an inline box that contains a block-level box is
        // *split* — anonymous inline boxes are created around the block and the
        // block becomes their sibling in the enclosing block formatting context.
        // Until now such a block either vanished (case 316: an `<a>` wrapping a
        // `<div>` reported a 14x8 inline box where WebKit reports 92x19) or was
        // smuggled onto the line as an atomic box when it happened to be
        // definitely sized.
        if let segments = splitBlockInInline(nodes) {
            return layoutSplitInlineSegments(segments, runNodes: nodes,
                                             availableWidth: availableWidth,
                                             origin: origin, parentNode: parentNode, depth: depth)
        }

        // Respect white-space:nowrap — use unlimited width so text doesn't wrap
        let parentWS = styleMap[parentNode.id]?.style.whiteSpace ?? .normal
        let effectiveWidth = (parentWS == .nowrap || parentWS == .pre) ? CGFloat.greatestFiniteMagnitude : availableWidth

        // A run that contains any inline element (a, span, img, inline-block…)
        // goes through the full inline formatting context, which builds real
        // line boxes with CTTypesetter and emits per-line fragment rects.
        // Line boxes beside a float are shortened (CSS 2.2 §9.5), which only
        // the inline formatting context knows how to do.
        let floatsBeside: Bool = {
            guard availableWidth.isFinite, availableWidth < 1e7 else { return false }
            let ctx = floatContext(forContainer: parentNode)
            return !ctx.isEmpty && ctx.hasFloats(below: origin.y, left: origin.x,
                                                 right: origin.x + availableWidth)
        }()
        // Text 3 §6-§7 / Writing Modes 3 §2: a plain-text run that uses
        // `text-indent`, `justify`, `text-align-last` or bidi needs line boxes too.
        if inlineRunNeedsIFC(nodes) || floatsBeside || pureTextRunNeedsIFC(nodes, parentNode: parentNode) {
            return layoutInlineFormattingContext(
                nodes,
                availableWidth: availableWidth,
                origin: origin,
                parentNode: parentNode,
                depth: depth
            )
        }

        // `nowrap`/`pre` only unbound the *breaking* width: the line box is
        // still the containing block's, and `text-align` places the text in it.
        return layoutPureTextInlineRun(nodes, availableWidth: effectiveWidth, origin: origin,
                                       parentNode: parentNode, depth: depth,
                                       lineBoxWidth: availableWidth)
    }

    /// A box that establishes a new block formatting context: margins of its
    /// in-flow children never collapse through its edges (CSS 2.1 §9.4.1,
    /// CSS Flexbox §4 "a flex item establishes an independent formatting
    /// context").
    ///
    /// This is what put a product site's 28 `nav` items 3 px lower than WebKit's after the Wave-11
    /// collapsed-through-margin fix: `li.nav` is a flex item, so the top margin of its first block child is *its*
    /// margin, not one that escapes upward. CSSLayoutTest 339 measured the item at 24x10 against WebKit's 24x14.
    func establishesBlockFormattingContext(_ node: HNode, style: ResolvedStyle) -> Bool {
        establishesBFC(node, style: style, styleMap: styleMap)
    }

    // MARK: - Block-in-inline splitting (CSS 2.1 §9.2.1.1)

    /// One part of a split inline box: the children it holds in one inline run — its content before the first block,
    /// between two blocks, after the last — and whether it is the box's first / last part, the only ones that carry its
    /// start / end margin, border and padding (`box-decoration-break: slice`). The inline formatter walks the box with
    /// these children only (`splitInlineParts`), so every part is a real inline box on its line, an empty one included:
    /// WebKit's `<span><div/></span>` + `next` reports the span over the block *and* the `next` line (402x28), a
    /// bordered empty part gets a line of its own, a 30 px span's part sets its line's height.
    struct SplitInlinePart {
        var children: [HNode] = []
        var first: Bool
        var last: Bool = false
    }

    enum InlineSplitSegment {
        /// Inline-level content that keeps sharing line boxes; `parts` holds the
        /// part of every split box among (or nested in) the members.
        case inlineRun([HNode], parts: [UUID: SplitInlinePart])
        /// A block-level box pulled out of its inline ancestors (`owners`,
        /// outermost first); each owner's rects grow over the anonymous block,
        /// which is what WebKit's continuation chain makes
        /// `getBoundingClientRect()` / `getClientRects()` return.
        case blockBox(HNode, owners: [UUID])
    }

    /// Cuts a run into inline runs and block segments, nested split boxes too.
    struct InlineSplitBuilder {
        var segments: [InlineSplitSegment] = []
        var members: [HNode] = []
        var parts: [UUID: SplitInlinePart] = [:]
        /// The split boxes open at this point, outermost first.
        var open: [HNode] = []

        mutating func append(_ node: HNode) {
            if let owner = open.last { parts[owner.id]?.children.append(node) } else { members.append(node) }
        }
        mutating func openBox(_ node: HNode) {
            append(node)
            parts[node.id] = SplitInlinePart(first: true)
            open.append(node)
        }
        mutating func closeBox() {
            guard let node = open.popLast() else { return }
            parts[node.id]?.last = true
        }
        /// A block inside the open boxes: the run so far ends, and every open
        /// box continues as a new part in the next run.
        mutating func block(_ block: HNode) {
            segments.append(.inlineRun(members, parts: parts))
            segments.append(.blockBox(block, owners: open.map(\.id)))
            members = []
            parts = [:]
            var outer: HNode?
            for box in open {
                if let outer { parts[outer.id]?.children.append(box) } else { members.append(box) }
                parts[box.id] = SplitInlinePart(first: false)
                outer = box
            }
        }
        mutating func finish() -> [InlineSplitSegment] {
            if !members.isEmpty { segments.append(.inlineRun(members, parts: parts)) }
            return segments
        }
    }

    /// A block-level, in-flow box: the kind that forces an inline box to split.
    func isSplittingBlockLevel(_ style: ResolvedStyle, _ node: HNode) -> Bool {
        switch style.display {
        case .block, .listItem, .flex, .grid, .table: break
        default: return false
        }
        if style.position == .absolute || style.position == .fixed { return false }
        if style.cssFloat != .none { return false }
        if let tag = node.tagName, CSSLayoutEngine.skipTags.contains(tag) { return false }
        if node.tagName == "br" { return false }   // always a line break
        return true
    }

    /// `HYDRADOM_SPLIT_INLINE_CONTENTS_LEGACY=1`: a block reached through a `display: contents` child of an inline box
    /// (a shadow host's `<slot>`, `<span><div style="display:contents"><div>`) does not split the box (old): the
    /// block was laid out as inline content, shrink-wrapped or zero wide (a custom element wrapping a grid page
    /// column was 300 px or 0 px wide in a 420 px block; WebKit: 420). CSS Display 3 §2.5: the contents box's
    /// children take its place in the box tree, so the block is a child of the inline box and splits it.
    /// `HYDRADOM_SPLIT_INLINE_CONTENTS_DEBUG=1` logs each such split.
    nonisolated static let splitInlineContentsLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SPLIT_INLINE_CONTENTS_LEGACY"] == "1"
        if on { print("[Layout] display:contents children do not split inline boxes (HYDRADOM_SPLIT_INLINE_CONTENTS_LEGACY=1)") }
        return on
    }()
    nonisolated static let splitInlineContentsDebug = ProcessInfo.processInfo.environment["HYDRADOM_SPLIT_INLINE_CONTENTS_DEBUG"] == "1"

    /// Whether `node`'s own children (through nested inline boxes and `display: contents` children) hold a
    /// block-level box.
    func inlineBoxContainsBlock(_ node: HNode, depth: Int = 0) -> Bool {
        guard depth < 8 else { return false }
        for child in node.flatTreeChildren where child.nodeType == .element {
            guard let s = styleMap[child.id]?.style, s.display != .none else { continue }
            if isSplittingBlockLevel(s, child) { return true }
            if s.display == .inline || (s.display == .contents && !Self.splitInlineContentsLegacy),
               inlineBoxContainsBlock(child, depth: depth + 1) { return true }
        }
        return false
    }

    /// An inline box that holds a block-level box, and is not already one part
    /// of such a box in the run being laid out.
    func isSplitInlineBox(_ node: HNode) -> Bool {
        guard node.nodeType == .element, splitInlineParts[node.id] == nil,
              let s = styleMap[node.id]?.style, s.display == .inline,
              !(node.tagName.map { CSSLayoutEngine.skipTags.contains($0) } ?? false) else { return false }
        return inlineBoxContainsBlock(node)
    }

    /// The segments of a run whose members include split inline boxes, or
    /// `nil` when the run needs no splitting at all (the overwhelmingly common
    /// case, so this costs one style lookup per element).
    func splitBlockInInline(_ nodes: [HNode]) -> [InlineSplitSegment]? {
        guard nodes.contains(where: { isSplitInlineBox($0) }) else { return nil }
        var builder = InlineSplitBuilder()
        for node in nodes {
            if isSplitInlineBox(node) {
                addSplitInlineBox(node, to: &builder, depth: 0)
            } else {
                builder.append(node)
            }
        }
        let segments = builder.finish()
        return segments.isEmpty ? nil : segments
    }

    /// `node`'s children in order (its `::before`/`::after` are its first/last
    /// inline children, CSS 2.2 §12.1): a block-level child is a block
    /// segment, a nested split inline box is split in turn.
    func addSplitInlineBox(_ node: HNode, to builder: inout InlineSplitBuilder, depth: Int) {
        builder.openBox(node)
        addSplitChildren(of: node, to: &builder, depth: depth)
        builder.closeBox()
    }

    /// The children of a split box, a `display: contents` child that holds a block standing for its own children
    /// (it has no box: no part of its own).
    private func addSplitChildren(of node: HNode, to builder: inout InlineSplitBuilder, depth: Int) {
        for child in PseudoElementStore.shared.flowChildren(of: node) {
            if child.nodeType == .element, let cs = styleMap[child.id]?.style, cs.display != .none,
               isSplittingBlockLevel(cs, child) {
                builder.block(child)
            } else if depth < 8, isSplitInlineBox(child) {
                addSplitInlineBox(child, to: &builder, depth: depth + 1)
            } else if depth < 8, !Self.splitInlineContentsLegacy, child.nodeType == .element,
                      styleMap[child.id]?.style.display == .contents, inlineBoxContainsBlock(child) {
                if Self.splitInlineContentsDebug {
                    print("[Layout] split <\(node.tagName ?? "?")> through display:contents <\(child.tagName ?? "?")>")
                }
                addSplitChildren(of: child, to: &builder, depth: depth + 1)
            } else {
                builder.append(child)
            }
        }
    }

    func layoutSplitInlineSegments(
        _ segments: [InlineSplitSegment],
        runNodes: [HNode],
        availableWidth: CGFloat,
        origin: CGPoint,
        parentNode: HNode,
        depth: Int
    ) -> CGSize {
        let bandWidth = (availableWidth.isFinite && availableWidth < 1e7) ? availableWidth : 0
        var cursorY: CGFloat = 0
        var maxWidth: CGFloat = 0
        // Every split box's border boxes in order — each part's fragments and
        // the anonymous block around each of its blocks (CSSOM View §6.1).
        var boxRects: [UUID: [CGRect]] = [:]
        var firstPartCount: [UUID: Int] = [:]

        // CSS 2.1 §9.2.1.1 + §8.3.1: the anonymous blocks the split produces are
        // ordinary block-level boxes in the *parent's* block formatting context,
        // so their vertical margins collapse with each other and — when nothing
        // separates them from the parent's content edge — out through the parent
        // instead of adding to its height. Before this, case 316's container was
        // 19 px (10 + the arrow's 3 px + 6 px margins) where WebKit has 10.
        let parentStyle = styleMap[parentNode.id]?.style ?? ResolvedStyle()
        let parentBorder = parentStyle.border
        let parentIsBlockFlow = parentStyle.display == .block || parentStyle.display == .listItem
        // The document (a split `html { display: inline }`) is the initial containing block: nothing escapes it (the
        // comment-only run before `body` used to stop that by accident).
        let marginsEscape = parentIsBlockFlow && parentNode.nodeType != .document
            && !establishesBFC(parentNode, style: parentStyle, styleMap: styleMap)
        let noTopBarrier = marginsEscape
            && parentStyle.padding.top == 0
            && (parentBorder.topWidth ?? parentBorder.width) == 0
        let noBottomBarrier = marginsEscape
            && parentStyle.padding.bottom == 0
            && (parentBorder.bottomWidth ?? parentBorder.width) == 0
            && parentStyle.height == nil && parentStyle.heightPercent == nil
            && parentStyle.heightCalcExpr == nil
        // The bottom margin left hanging by the previous block segment; `nil`
        // after an inline run, whose line boxes never collapse with a margin.
        var pendingBottomMargin: CGFloat?
        // Whether a line box came before (CSS 2.2 §9.4.2: a run that makes no
        // line box — only empty parts or collapsible space — is treated as not
        // existing, so margins keep adjoining across it).
        var sawLine = false

        for segment in segments {
            switch segment {
            case .inlineRun(let members, let parts):
                let size = layoutSplitInlineRun(members, parts: parts, availableWidth: availableWidth,
                                                origin: CGPoint(x: origin.x, y: origin.y + cursorY),
                                                parentNode: parentNode, depth: depth + 1, into: &boxRects)
                maxWidth = max(maxWidth, size.width)
                guard size.height > 0 else { continue }
                cursorY += size.height
                pendingBottomMargin = nil
                sawLine = true
            case .blockBox(let block, let owners):
                let blockStyle = styleMap[block.id]?.style ?? ResolvedStyle()
                let topMargin = collapsedThroughTopMargin(block, style: blockStyle, styleMap: styleMap)
                if let prev = pendingBottomMargin {
                    // Two adjoining block margins: the gap is the collapsed
                    // value, not the sum.
                    cursorY += collapseMarginPair(prev, topMargin) - prev - topMargin
                } else if !sawLine, noTopBarrier {
                    cursorY -= topMargin
                }
                let size = layoutNode(block, availableWidth: availableWidth,
                                      parentContentOrigin: CGPoint(x: origin.x, y: origin.y + cursorY),
                                      depth: depth + 1)
                let band = CGRect(x: origin.x, y: origin.y + cursorY,
                                  width: max(bandWidth, size.width), height: size.height)
                for owner in owners {
                    if firstPartCount[owner] == nil { firstPartCount[owner] = boxRects[owner]?.count ?? 0 }
                    boxRects[owner, default: []].append(band)
                }
                cursorY += size.height
                maxWidth = max(maxWidth, size.width)
                pendingBottomMargin =
                    collapsedThroughBottomMargin(block, style: blockStyle, styleMap: styleMap)
            }
        }

        // The last block segment's bottom margin escapes the same way.
        if let trailing = pendingBottomMargin, noBottomBarrier {
            cursorY -= trailing
        }

        publishSplitInlineBoxes(boxRects, firstPartCount: firstPartCount)
        return CGSize(width: maxWidth, height: cursorY)
    }

    /// One inline run of a split: the split boxes' parts are in force while it
    /// is laid out, and each box's fragments of it are collected. A part on no
    /// line box (the run made none) is one 0x0 rect at the run's origin, as in
    /// WebKit (`<span><div/></span>` alone: 0x0 before and after the block).
    @inline(never)
    func layoutSplitInlineRun(_ members: [HNode], parts: [UUID: SplitInlinePart],
                              availableWidth: CGFloat, origin: CGPoint, parentNode: HNode,
                              depth: Int, into boxRects: inout [UUID: [CGRect]]) -> CGSize {
        let saved = splitInlineParts
        for (id, part) in parts { splitInlineParts[id] = part }
        let size = layoutInlineRun(members, availableWidth: availableWidth, origin: origin,
                                   parentNode: parentNode, depth: depth)
        splitInlineParts = saved
        for id in parts.keys {
            let boxes = inlinePaintBoxes.removeValue(forKey: id) ?? []
            if size.height > 0, !boxes.isEmpty {
                boxRects[id, default: []].append(contentsOf: boxes)
            } else {
                boxRects[id, default: []].append(CGRect(origin: origin, size: .zero))
            }
        }
        return size
    }

    /// A split box reports the union of its rects (CSSOM View §6.1: those
    /// whose width or height is not zero) and keeps one tap target over all of
    /// it (WebKit hit-tests the whole continuation chain as the `<a>`); the
    /// rects themselves go to `SplitInlineClientRects` for `getClientRects()`
    /// and `offset*`. It has no paint boxes of its own (as before the parts).
    @inline(never)
    func publishSplitInlineBoxes(_ boxRects: [UUID: [CGRect]], firstPartCount: [UUID: Int]) {
        for (id, list) in boxRects {
            var union: CGRect?
            for r in list where r.width != 0 || r.height != 0 {
                union = union.map { $0.union(r) } ?? r
            }
            guard let box = union ?? list.first else { continue }
            results[id] = box
            fragmentRects[id] = [box]
            runFrames[id] = box
            inlinePaintBoxes.removeValue(forKey: id)
            SplitInlineClientRects.record(id, box: box, rects: list,
                                          firstPartCount: firstPartCount[id] ?? list.count)
        }
    }

    /// Lays out a pure-text inline run (no inline-block elements) as a single measured block.
    ///
    /// This is a fast path for text that is **one line per paragraph**: every
    /// paragraph (forced breaks included) fits the line unwrapped, so there is
    /// no line breaking to get wrong. A run that has to wrap goes through
    /// `layoutInlineFormattingContext` (given `parentNode`), whose breaker is
    /// the CSS one — `breakAllowed` (UAX #14 + `word-break`), emergency breaks
    /// only when `overflow-wrap`/`word-break` license them, `break-spaces`, the
    /// LayoutUnit fit of `CoreTextMeasurer.lineFitWidth` — where this path had
    /// only CoreText's own suggestion (`lineCount`), which differs from it on
    /// exactly-full lines and on words wider than the line. The fit test is
    /// the raw width, without the LayoutUnit slack, because the pure-text
    /// painter re-breaks the run at the raw width: a run that fits only
    /// within the slack takes the formatter, and the two can never disagree.
    func layoutPureTextInlineRun(
        _ nodes: [HNode],
        availableWidth: CGFloat,
        origin: CGPoint,
        parentNode: HNode? = nil,
        depth: Int = 1,
        lineBoxWidth: CGFloat? = nil
    ) -> CGSize {
        let attributed = NSMutableAttributedString()
        collectAttributedTextForMeasurement(nodes: nodes, into: attributed)

        guard attributed.length > 0 else { return .zero }

        if let parentNode, availableWidth.isFinite, availableWidth < 1e7,
           textMeasurer.maxContentWidth(attributed: attributed).width > availableWidth {
            return layoutInlineFormattingContext(nodes, availableWidth: availableWidth, origin: origin,
                                                 parentNode: parentNode, depth: depth)
        }

        let size = textMeasurer.measureAttributedText(attributed, maxWidth: availableWidth)

        // Assign a rect to each inline node using the full run rect.
        // The width uses availableWidth (not measured text width) so that
        // text-align: center/right can work — the UILabel needs the full
        // line box width for alignment to be visible.
        // When availableWidth is infinite or the nowrap sentinel (greatestFiniteMagnitude),
        // use measured width instead — the enormous width breaks UIKit rendering.
        // A non-wrapping run measured unbounded still has its line box
        // (`lineBoxWidth`, the containing block's width): the painter aligns in it.
        let boxWidth = lineBoxWidth ?? availableWidth
        let useAvailableWidth = boxWidth.isFinite && boxWidth < 1e7
        let runWidth = useAvailableWidth ? max(size.width, boxWidth) : size.width
        let runFrame = CGRect(origin: origin, size: CGSize(width: runWidth, height: size.height))

        for node in nodes {
            results[node.id] = runFrame
            runFrames[node.id] = runFrame
        }

        return size
    }

    /// Build attributed text for measurement, mirroring UIKitNodeRenderer.collectAttributedText
    func collectAttributedTextForMeasurement(nodes: [HNode], into result: NSMutableAttributedString,
                                             afterAtomic: Bool = false, keepTrailingSpace: Bool = false) {
        // One collapser for the whole run: white space collapses *across* text
        // nodes (CSS Text §4.1), so `</b>\n<i>` contributes one space, not two,
        // and the run's leading/trailing space is removed.
        var collapser = InlineWhitespaceCollapser()
        // A piece of a run that follows an atomic inline on the line: its leading space is not at the
        // start of a line box (`maxContentWidthOfInlineRun`).
        if afterAtomic { collapser.atomic() }
        for node in nodes {
            collectSingleNodeText(node, into: result, collapser: &collapser)
        }
        // The caller hangs or keeps the trailing space itself (`trailingWhitespace` of the measure).
        if keepTrailingSpace { return }
        // Preserved (`pre-wrap`/`pre`/`break-spaces`) spaces are not collapsible: they stay.
        var trailing = 0
        let tail = result.string as NSString
        while trailing < tail.length {
            let idx = tail.length - 1 - trailing
            let ch = tail.character(at: idx)
            guard ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D || ch == 0x0B || ch == 0x0C
                    || ch == 0x2028 || ch == 0x2029,
                  result.attribute(CoreTextMeasurer.preservedSpaceAttribute, at: idx, effectiveRange: nil) == nil
            else { break }
            trailing += 1
        }
        if trailing > 0, result.length >= trailing {
            result.deleteCharacters(in: NSRange(location: result.length - trailing, length: trailing))
        }
    }

    static let textSkipTags: Set<String> = ["style", "script", "noscript", "template", "datalist"]

    func collectSingleNodeText(_ node: HNode, into result: NSMutableAttributedString) {
        var collapser = InlineWhitespaceCollapser()
        collectSingleNodeText(node, into: result, collapser: &collapser)
    }

    func collectSingleNodeText(_ node: HNode, into result: NSMutableAttributedString,
                               collapser: inout InlineWhitespaceCollapser) {
        // Iterative traversal using an explicit work stack to avoid
        // recursive stack overflow on deeply nested DOM trees.
        // A `nil` node is the closing edge (right padding + border + margin) of
        // an inline box whose children are on the stack above it.
        var work: [(node: HNode?, edge: CGFloat)] = [(node, 0)]
        let measurer = textMeasurer as? CoreTextMeasurer
        let skipTags = Self.textSkipTags

        while let (entry, closingEdge) = work.popLast() {
            guard let current = entry else {
                result.append(Self.inlineEdgeSpacer(closingEdge))
                continue
            }
            switch current.nodeType {
            case .text:
                guard let text = current.textContent else { continue }
                let boxed = current.parent.flatMap { styleMap[$0.id] }
                let ws = boxed?.style.whiteSpace ?? .normal
                let tt = boxed?.style.textTransform ?? .none
                let normalized = normalizeWhitespace(text, whiteSpace: ws)
                let collapsed = collapser.process(normalized, whiteSpace: ws)
                let transformed = applyTextTransform(collapsed, transform: tt)
                guard !transformed.isEmpty else { continue }
                // Use boxed path (8 bytes) instead of ResolvedStyle copy (1712 bytes)
                let attrs = measurer?.layoutAttributes(forBoxed: boxed) ?? [:]
                // one shaping run per text node, as the IFC.
                Self.appendShapingBreak(result, attributes: attrs)
                result.append(NSAttributedString(string: transformed, attributes: attrs))

            case .element:
                guard let tag = current.tagName else { continue }
                if skipTags.contains(tag) { continue }
                if tag == "br" {
                    result.append(NSAttributedString(string: "\n"))
                    collapser.hardBreak()
                    continue
                }
                // HTML §4.5.29 `<wbr>`: a zero-width break opportunity.
                if tag == "wbr" {
                    result.append(NSAttributedString(string: "\u{200B}"))
                    continue
                }
                // (`aria-hidden` is accessibility only — WAI-ARIA 1.2 §6.6: no rendering effect. Skipping it here
                // measured a search site's `aria-hidden` favicon wrapper as 0 px wide, so its flex item collapsed.)
                let boxed = styleMap[current.id]
                if let s = boxed?.style {
                    guard s.display != .none else { continue }
                    // visibility: hidden still occupies space per CSS spec — include the text in measurement (the
                    // renderer hides it visually). Stop at inline-block children — they are laid out separately by the
                    // segmented inline layout path and would an atomic inline or replaced box *inside* an inline box
                    // (`span > a > img`) is on the line too — its outer max-content width as one unbreakable box.
                    if current != node, let atom = nestedAtomicMeasurementBox(current, boxed) {
                        result.append(atom)
                        collapser.atomic()
                        continue
                    }
                    if measuringBlocksInInlineAsLines, current != node,
                       let line = blockInInlineMeasurementLine(current, boxed) {
                        result.append(line)
                        collapser.hardBreak()
                        continue
                    }
                    if s.display.isAtomicInlineLevel { continue }
                }
                // Ruby 1 §2: a column is max(base, annotation).
                if tag == "ruby", isRubyContainer(current) {
                    appendRubyTextForMeasurement(current, into: result, collapser: &collapser)
                    continue
                }
                // CSS 2.2 §10.3.9 / Sizing 3 §5.2: an inline box's horizontal padding, border and margins take room on
                // the line, so they count in the intrinsic widths too — the same spacers the inline formatting context
                // puts on its lines. Its `::before`/`::after` are its first/last children (§12.1).
                let edges = inlineBoxHorizontalEdges(boxed)
                if edges.lead != 0 { result.append(Self.inlineEdgeSpacer(edges.lead, edge: Self.inlineEdgeStart)) }
                if edges.trail != 0 { work.append((nil, edges.trail)) }
                // Push children in reverse so they're processed left-to-right
                for child in PseudoElementStore.shared.flowChildren(of: current).reversed() {
                    work.append((child, 0))
                }

            case .comment, .document, .documentFragment:
                break
            }
        }
    }

    /// The measurement text's stand-in for an atomic inline-level or replaced box met inside an inline box: U+FFFC (a
    /// break opportunity on both sides, like the inline formatting context's own placeholder) as wide as the box's
    /// outer max-content width; nil for anything else.
    @inline(never)
    func nestedAtomicMeasurementBox(_ node: HNode, _ boxed: BoxedStyle?) -> NSAttributedString? {
        guard let boxed, isInFlowAtomicForMeasurement(node, boxed) else { return nil }
        return Self.inlineAtomicSpacer(max(0, nestedAtomicOuterMaxContent(node, boxed)))
    }

    /// CSS 2.2 §9.2.1.1: a block-level box inside an inline box splits it, so the block sits on no line of the run —
    /// its lines before and after are separate, and the block counts with its own outer max-content width (WebKit's
    /// preferred widths take the max of the block and the inline lines). The measurement text gets a forced break, a
    /// U+FFFC that wide, another break. Without it the run's text walk went *into* the block: a social site's profile
    /// tab (`a > div{display:flex} > … > span{width:24px} > img{width:100%}`) measured the 150 px picture instead of
    /// the 24 px span, so its flex item was 150 px wide and `space-evenly` spaced the bottom nav unevenly.
    /// `HYDRADOM_BLOCK_IN_INLINE_MAXCONTENT_LEGACY=1` = walk into the block (old).
    nonisolated static let blockInInlineMaxContentLegacy =
        ProcessInfo.processInfo.environment["HYDRADOM_BLOCK_IN_INLINE_MAXCONTENT_LEGACY"] == "1"

    @inline(never)
    func blockInInlineMeasurementLine(_ node: HNode, _ boxed: BoxedStyle?) -> NSAttributedString? {
        guard let boxed, isSplittingBlockLevel(boxed.style, node) else { return nil }
        let w = measureMaxContentWidth(node, style: boxed.style, depth: 1)
            + intrinsicMarginContribution(node, boxed.style)
        let line = NSMutableAttributedString(string: "\n")
        line.append(Self.inlineAtomicSpacer(max(0, w)))
        line.append(NSAttributedString(string: "\n"))
        return line
    }

    /// `collectAttributedTextForMeasurement` for a max-content width: block-level
    /// boxes inside the run's inline boxes are lines of their own
    /// (`blockInInlineMeasurementLine`).
    func collectAttributedTextForMaxContent(nodes: [HNode], into result: NSMutableAttributedString,
                                            afterAtomic: Bool = false, keepTrailingSpace: Bool = false) {
        let saved = measuringBlocksInInlineAsLines
        measuringBlocksInInlineAsLines = !Self.blockInInlineMaxContentLegacy
        collectAttributedTextForMeasurement(nodes: nodes, into: result, afterAtomic: afterAtomic,
                                            keepTrailingSpace: keepTrailingSpace)
        measuringBlocksInInlineAsLines = saved
    }

    /// An in-flow atomic inline-level or replaced box (a leaf predicate: its
    /// style reads stay out of the measuring recursion's frames).
    @inline(never)
    private func isInFlowAtomicForMeasurement(_ node: HNode, _ boxed: BoxedStyle) -> Bool {
        guard let tag = node.tagName else { return false }
        let st = boxed.style
        guard st.display.isAtomicInlineLevel || usesReplacedSizing(node) || Self.replacedElements.contains(tag)
        else { return false }
        return st.position != .absolute && st.position != .fixed && !st.isFloatingBox
    }

    /// Out of line: the `ResolvedStyle` copy lives only while measuring.
    @inline(never)
    private func nestedAtomicOuterMaxContent(_ node: HNode, _ boxed: BoxedStyle) -> CGFloat {
        measureMaxContentWidth(node, style: boxed.style, depth: 1) + boxed.style.margin.left + boxed.style.margin.right
    }

    /// A white-space-only text child of a flex container: not an item (Flexbox §4).
    @inline(never)
    func isInterItemWhiteSpace(_ child: HNode) -> Bool {
        guard child.nodeType == .text, let t = child.textContent else { return false }
        return isHTMLWhitespaceOnly(t)
    }

    /// A non-replaced inline box's start (margin + border + padding) and end
    /// edges; (0, 0) for anything else. Out of line (the style copy).
    @inline(never)
    func inlineBoxHorizontalEdges(_ boxed: BoxedStyle?) -> (lead: CGFloat, trail: CGFloat) {
        guard let boxed, boxed.style.display == .inline else { return (0, 0) }
        let b = resolveBoxModel(boxed: boxed, availableWidth: 0)
        return (b.marginLeft + b.borderLeft + b.paddingLeft, b.paddingRight + b.borderRight + b.marginRight)
    }

    /// Measures an attributed string's width, correctly handling whitespace-only strings.
    /// CTFramesetterSuggestFrameSizeWithConstraints returns 0 width for trailing whitespace,
    /// so for whitespace-only text we use CTLine which includes trailing whitespace width.
    func measureInlineTextWidth(_ attr: NSAttributedString) -> CGSize {
        let trimmed = attr.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // Whitespace-only: use CTLine to get accurate width including trailing WS
            let line = CTLineCreateWithAttributedString(attr)
            let width = CTLineGetOffsetForStringIndex(line, attr.length, nil)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            return CGSize(width: ceil(width), height: ceil(ascent + descent))
        }
        return textMeasurer.measureAttributedText(attr, maxWidth: CGFloat.greatestFiniteMagnitude)
    }

    /// Returns true when every node in the inline run is a whitespace-only text node.
    /// Per CSS spec, anonymous inline boxes that contain only collapsible whitespace
    /// between block-level siblings are removed from the formatting context.
    func isWhitespaceOnlyInlineRun(_ nodes: [HNode]) -> Bool {
        for node in nodes {
            guard node.nodeType == .text, let text = node.textContent else { return false }
            // Read whiteSpace via boxed reference (8 bytes) — no 1712-byte copy
            let ws = node.parent.flatMap { styleMap[$0.id]?.style.whiteSpace } ?? .normal
            if ws == .pre || ws == .preWrap || ws == .breakSpaces { return false }
            if !isHTMLWhitespaceOnly(text) { return false }
        }
        return true
    }

    // MARK: - Positioned Elements

    /// Layout an absolutely or fixed positioned child relative to its containing block.
    func layoutPositionedChild(
        _ child: HNode,
        style: ResolvedStyle,
        containingOrigin: CGPoint,
        containingSize: CGSize,
        containerFrame: CGRect,
        staticOrigin: CGPoint? = nil,
        depth: Int
    ) {
        let childBox = resolveBoxModel(style: style, availableWidth: containingSize.width)
        // Percentages inside a positioned box resolve against its containing block.
        let savedPercentBase = percentHeightBase
        percentHeightBase = containingSize.height
        defer { percentHeightBase = savedPercentBase }

        // §10.3.7 / §10.3.8: the used horizontal position and width — auto margins, rtl over-constrained, min/max
        // re-solve, replaced elements that insets do not stretch.
        let replacedSize = absoluteReplacedContentSize(child, style: style, box: childBox,
                                                       containingSize: containingSize)
        let horizontal = absoluteHorizontalPlacement(
            child, style: style, box: childBox, containingOrigin: containingOrigin,
            containingSize: containingSize, staticOrigin: staticOrigin,
            replacedWidth: replacedSize?.width, depth: depth)
        let childWidth = horizontal.size

        // The children's percentage heights resolve against this box's own definite height (a specified `height`, or
        // `top` + `bottom`), not its containing block's (not the wrapper's CB).
        percentHeightBase = absoluteDefiniteContentHeight(style: style, box: childBox,
                                                          containingSize: containingSize)

        // Layout children to determine height, collecting nested absolute children
        let tempContentOrigin = CGPoint(x: 0, y: 0)
        let innerWidth = childWidth
        var contentHeight: CGFloat = 0
        var nestedAbsoluteChildren: [(HNode, ResolvedStyle, CGPoint)] = []
        let absQueueMark = deferredAbsolutes.count

        // Also check ALL direct children for absolute/fixed positioning
        // (groupChildren may not include all element types).
        // Flatten display:contents to find nested absolute children.
        func collectAbsoluteChildren(from nodes: [HNode]) {
            for directChild in nodes where directChild.nodeType == .element {
                let dcStyle = styleMap[directChild.id]?.style ?? ResolvedStyle()
                if dcStyle.display == .none { continue }
                if dcStyle.display == .contents {
                    collectAbsoluteChildren(from: directChild.flatTreeChildren)
                    continue
                }
                if dcStyle.position == .absolute || dcStyle.position == .fixed {
                    nestedAbsoluteChildren.append((directChild, dcStyle, .zero))
                }
            }
        }
        collectAbsoluteChildren(from: child.flatTreeChildren)

        // An out-of-flow box keeps its own inner display type. This path used to run the *block* algorithm over every
        // positioned element's children, so a `position: absolute; display: flex` container never grew a `flex: 1` item
        // and never applied `align-items: stretch` — a product site's `.nav` (absolute + flex, full-viewport height
        // when the menu is open) left `ul.nav` at its 15 px content height and the open flyout rendered as an empty
        // screen.
        let posIsFlex = style.display == .flex || style.display == .inlineFlex
        let posIsGrid = style.display == .grid || style.display == .inlineGrid
        if posIsFlex || posIsGrid {
            // Feed the containers the *outer* width we already resolved from
            // left/right/width so an `auto`-width box fills exactly that.
            let outerWidth = childWidth + childBox.marginLeft + childBox.marginRight
                + childBox.borderLeft + childBox.paddingLeft
                + childBox.paddingRight + childBox.borderRight
            // CSS Sizing 3 §4.1 / Position 3 §5.1: `height: auto` with both `top` and `bottom` is a *definite* height
            // (the CB's minus the insets) — the container's items flex into it, as the stretch hint gives a stretched
            // item. A modal's `flex: 1; overflow: auto` body (`position: fixed; top: 40px; bottom: 40px`) took its
            // whole content height and spilled out of the box instead of scrolling.
            if !Self.absposInsetHeightLegacy, resolveHeight(style: style, availableHeight: containingSize.height) == nil,
               let insetHeight = absoluteDefiniteContentHeight(style: style, box: childBox, containingSize: containingSize) {
                stretchedCrossOverride = insetHeight
            }
            let containerSize = posIsFlex
                ? layoutFlexContainer(child, style: style, availableWidth: outerWidth,
                                      parentContentOrigin: tempContentOrigin, depth: depth)
                : layoutGridContainer(child, style: style, availableWidth: outerWidth,
                                      parentContentOrigin: tempContentOrigin, depth: depth)
            contentHeight = max(0, containerSize.height
                - childBox.marginTop - childBox.marginBottom
                - childBox.borderTop - childBox.paddingTop
                - childBox.paddingBottom - childBox.borderBottom)
        } else {
        let groups = mergeFloatsIntoInlineRuns(
            groupChildrenWithOffsets(PseudoElementStore.shared.flowChildren(of: child),
                                     styleMap: styleMap, parentStyle: style))
        // An absolutely positioned box is a BFC root (CSS 2.2 §9.4.1).
        let previousFloatContext = beginFloatContext(child)
        for group in groups {
            contentHeight += group.collapseOffset
            switch group.group {
            case .block(let grandchild):
                let gcStyle = styleMap[grandchild.id]?.style ?? ResolvedStyle()
                let gcPos = gcStyle.position
                if gcPos == .absolute || gcPos == .fixed {
                    continue // already collected above
                }
                let gcSize = layoutNode(grandchild, availableWidth: innerWidth, parentContentOrigin: CGPoint(x: tempContentOrigin.x, y: tempContentOrigin.y + contentHeight), depth: depth + 1)
                contentHeight += gcSize.height
            case .inlineRun(let nodes):
                let runSize = layoutInlineRun(nodes, availableWidth: innerWidth, origin: CGPoint(x: tempContentOrigin.x, y: tempContentOrigin.y + contentHeight), parentNode: child, depth: depth)
                contentHeight += runSize.height
            }
        }
        contentHeight -= lastChildBottomCollapse(groups, styleMap: styleMap, parentStyle: style)
        contentHeight = endFloatContext(child, previous: previousFloatContext,
                                        contentTop: tempContentOrigin.y, contentHeight: contentHeight)
        }
        // A form control keeps its own intrinsic content height out of flow too (§10.6.4 `height: auto`).
        if isSizedFormControl(child),
           let control = formControlIntrinsicContentHeight(child, style: style, box: childBox) {
            contentHeight = control
        }
        // The ones the inline formatting context met on a line are queued already, with their static position.
        nestedAbsoluteChildren.removeAll { isQueuedOutOfFlow($0.0, since: absQueueMark) }

        // §10.6.4 / §10.6.5: the used vertical position and height (auto
        // margins — equal even when negative —, min/max re-solve, replaced).
        let vertical = absoluteVerticalPlacement(
            style: style, box: childBox, containingOrigin: containingOrigin,
            containingSize: containingSize, staticOrigin: staticOrigin,
            contentHeight: replacedSize?.height ?? contentHeight,
            replaced: replacedSize != nil)
        let clampedHeight = vertical.size
        let x = containingOrigin.x + horizontal.offset
        let y = containingOrigin.y + vertical.offset

        let frame = CGRect(
            x: x,
            y: y,
            width: childBox.borderLeft + childBox.paddingLeft + childWidth + childBox.paddingRight + childBox.borderRight,
            height: childBox.borderTop + childBox.paddingTop + clampedHeight + childBox.paddingBottom + childBox.borderBottom
        )
        results[child.id] = frame

        // Layout nested absolutely positioned children relative to this positioned element
        // Containing block = padding box; the static-position fallback stays at the
        // content-box origin (that is where normal flow would have put the child).
        let nestedContentOrigin = CGPoint(
            x: frame.origin.x + childBox.borderLeft + childBox.paddingLeft,
            y: frame.origin.y + childBox.borderTop + childBox.paddingTop
        )
        let nestedContainingOrigin = CGPoint(
            x: frame.origin.x + childBox.borderLeft,
            y: frame.origin.y + childBox.borderTop
        )
        let nestedContainingSize = CGSize(
            width: childBox.paddingLeft + childWidth + childBox.paddingRight,
            height: childBox.paddingTop + clampedHeight + childBox.paddingBottom
        )
        // The block path laid the children out at a content origin of (0, 0): the out-of-flow boxes its inline
        // formatting contexts queued carry static positions in those provisional coordinates — move them to this box's
        // content box before they are placed.
        if !(posIsFlex || posIsGrid), nestedContentOrigin != tempContentOrigin {
            shiftQueuedStaticOrigins(inside: child, since: absQueueMark,
                                     dx: nestedContentOrigin.x - tempContentOrigin.x,
                                     dy: nestedContentOrigin.y - tempContentOrigin.y)
        }
        let nested = nestedAbsoluteChildren.map {
            ($0.0, $0.1, nestedContentOrigin)
        }
        placeAbsoluteChildren(
            nested,
            containerStyle: style,
            containingOrigin: nestedContainingOrigin,
            containingSize: nestedContainingSize,
            containerFrame: frame,
            queueMark: absQueueMark,
            containerNode: child,
            depth: depth + 1
        )

        // Re-layout children with correct absolute positions. The block path above laid the children out at a content
        // origin of (0, 0) itself — not at this box's margin + border + padding — so that is where the inline runs are
        // moved from.
        relayoutChildrenWithNewOrigin(child, frame: frame, depth: depth + 1,
                                      childrenLaidOutAtZero: !(posIsFlex || posIsGrid))
    }

    // MARK: - Re-layout Children

    /// After initial layout with temporary origins, update child rects to reflect the final parent position.
    /// `shiftOutOfFlow` is set by the flex phase-4 placement, where the item and everything under it was laid out at
    /// origin (0, 0) and the item's own out-of-flow children were positioned against that provisional frame. The
    /// positioned-element path (`layoutPositionedChild`) already places its nested abspos children at final
    /// coordinates, so it must NOT shift them again. `HYDRADOM_GRID_ORIGIN_SHIFT_LEGACY=1`: a grid moved to a new origin is
    /// always laid out again (A/B for a news site perf fix).
    static let gridOriginShiftLegacy =
        ProcessInfo.processInfo.environment["HYDRADOM_GRID_ORIGIN_SHIFT_LEGACY"] == "1"

    func relayoutChildrenWithNewOrigin(_ node: HNode, frame: CGRect, depth: Int,
                                       shiftOutOfFlow: Bool = false, childrenLaidOutAtZero: Bool = false,
                                       previousFrame: CGRect? = nil) {
        if Self.rnLayoutDebug { print("[LD] relayoutNewOrigin \(dbgName(node)) frame=\(frame) depth=\(depth) guard=\(depth < maxDepth)") }
        guard depth < maxDepth else { return }
        let style = styleMap[node.id]?.style ?? ResolvedStyle()
        let box = resolveBoxModel(style: style, availableWidth: frame.width)

        let contentOrigin = CGPoint(
            x: frame.origin.x + box.borderLeft + box.paddingLeft,
            y: frame.origin.y + box.borderTop + box.paddingTop
        )
        let contentWidth = frame.width - box.borderLeft - box.paddingLeft - box.paddingRight - box.borderRight

        // Determine display mode
        let isFlex = style.display == .flex || style.display == .inlineFlex
        let isGrid = style.display == .grid || style.display == .inlineGrid

        if isFlex {
            relayoutFlexChildren(node, contentOrigin: contentOrigin, contentWidth: contentWidth, style: style, depth: depth)
        } else if isGrid {
            // A grid places its own items: lay it out again at the new origin instead of re-flowing the items as
            // blocks, which stacked a flex item grid's second column under its first. a news site perf fix: a grid
            // whose border box is exactly the one it was laid out at (`previousFrame`, flex phase 5) has the same
            // tracks and item areas at any origin — move its subtree like the block path does (`shiftOutOfFlow`)
            // instead of re-running §12 track sizing with every item's intrinsic measurement (46 % of a news site's 1.9
            // s full layouts). A/B: `HYDRADOM_GRID_ORIGIN_SHIFT_LEGACY=1`.
            if !Self.gridOriginShiftLegacy, shiftOutOfFlow, let prev = previousFrame,
               abs(prev.width - frame.width) < 0.01, abs(prev.height - frame.height) < 0.01 {
                let dx = frame.minX - prev.minX, dy = frame.minY - prev.minY
                if abs(dx) > 0.001 || abs(dy) > 0.001 {
                    for child in PseudoElementStore.shared.flowChildren(of: node) { offsetSubtree(child, dx: dx, dy: dy) }
                }
                results[node.id] = frame
            } else {
                gridRelayoutAtNewOrigin(node, frame: frame, depth: depth)
            }
        } else {
            relayoutBlockChildren(node, contentOrigin: contentOrigin, contentWidth: contentWidth,
                                  depth: depth, shiftOutOfFlow: shiftOutOfFlow,
                                  childrenLaidOutAtZero: childrenLaidOutAtZero,
                                  previousFrame: previousFrame)
        }
    }

    func relayoutBlockChildren(_ node: HNode, contentOrigin: CGPoint, contentWidth: CGFloat, depth: Int,
                               shiftOutOfFlow: Bool = false, childrenLaidOutAtZero: Bool = false,
                               previousFrame: CGRect? = nil) {
        // Bug #52: the first pass uses groupChildrenWithOffsets (which folds in
        // parent/first-child collapsing); using plain computeMarginCollapseOffsets
        // here produced a different cursor and double-counted the top margin.
        let parentStyleForGroups = styleMap[node.id]?.style
        // The same margin-escape rule as the first pass (`layoutBlockContainer`'s `isDocumentEdgeBox`): a flex/grid
        // item, table cell or other BFC root keeps its first child's top margin inside (CSS 2.2 §8.3.1, Flexbox §3, 4
        // px high).
        let groups = mergeFloatsIntoInlineRuns(
            groupChildrenWithOffsets(PseudoElementStore.shared.flowChildren(of: node),
                                     styleMap: styleMap, parentStyle: parentStyleForGroups,
                                     marginsCanEscape: blockChildMarginsCanEscape(node)))
        let collapseOffsets = groups.map { $0.collapseOffset }
        var cursorY: CGFloat = 0

        // Compute the old content origin from Phase 3 (parentContentOrigin was .zero).
        // This is needed for inline runs to compute a correct horizontal offset that
        // preserves text-align centering offsets applied during layout.
        let nodeStyle = styleMap[node.id]?.style ?? ResolvedStyle()
        let nodeBox = resolveBoxModel(style: nodeStyle, availableWidth: contentWidth)
        // `previousFrame` (a flex item's phase-5 frame) is where the box really
        // was: its used `auto` margins are not in `nodeBox`.
        let oldContentOriginX = childrenLaidOutAtZero ? 0
            : previousFrame.map { $0.minX + nodeBox.borderLeft + nodeBox.paddingLeft }
                ?? nodeBox.marginLeft + nodeBox.borderLeft + nodeBox.paddingLeft
        let oldContentOriginY = childrenLaidOutAtZero ? 0
            : previousFrame.map { $0.minY + nodeBox.borderTop + nodeBox.paddingTop }
                ?? nodeBox.marginTop + nodeBox.borderTop + nodeBox.paddingTop
        // Out-of-flow descendants were positioned against this box's phase-3 frame,
        // which was laid out at origin (0, 0); they take no part in the in-flow
        // cursor below, but they still have to travel with the box. Skipping them
        // entirely left every abspos child of a flex item at the document origin.
        let outOfFlowShift = CGPoint(x: contentOrigin.x - oldContentOriginX,
                                     y: contentOrigin.y - oldContentOriginY)
        // A float was placed against the flow at the point it was met (CSS 2.2
        // §9.5.1); it moves with the in-flow box laid out just before it.
        var lastFlowShiftY = outOfFlowShift.y

        for (i, group) in groups.enumerated() {
            cursorY += collapseOffsets[i]

            switch group.group {
            case .block(let child):
                let childStyle = styleMap[child.id]?.style ?? ResolvedStyle()
                if childStyle.position == .absolute || childStyle.position == .fixed {
                    if shiftOutOfFlow, abs(outOfFlowShift.x) > 0.1 || abs(outOfFlowShift.y) > 0.1 {
                        offsetSubtree(child, dx: outOfFlowShift.x, dy: outOfFlowShift.y)
                    }
                    continue
                }
                if childStyle.display == .none { continue }
                if isFloatingNode(child) {
                    if abs(outOfFlowShift.x) > 0.1 || abs(lastFlowShiftY) > 0.1 {
                        offsetSubtree(child, dx: outOfFlowShift.x, dy: lastFlowShiftY)
                    }
                    continue
                }

                // display:contents children have no results entry — offset their
                // visible descendants directly (mirrors layoutBlockContainer behavior).
                if childStyle.display == .contents {
                    for grandchild in child.flatTreeChildren {
                        let gcStyle = styleMap[grandchild.id]?.style ?? ResolvedStyle()
                        if gcStyle.display == .none { continue }
                        if gcStyle.position == .absolute || gcStyle.position == .fixed { continue }
                        if let gcRect = results[grandchild.id] {
                            let gcMargin = gcStyle.margin
                            cursorY += gcMargin.top
                            let newOrigin = CGPoint(x: contentOrigin.x, y: contentOrigin.y + cursorY)
                            let dx = newOrigin.x - gcRect.origin.x
                            let dy = newOrigin.y - gcRect.origin.y
                            if abs(dx) > 0.1 || abs(dy) > 0.1 {
                                offsetSubtree(grandchild, dx: dx, dy: dy)
                            }
                            cursorY += results[grandchild.id]?.height ?? gcRect.height
                            cursorY += gcMargin.bottom
                        }
                    }
                    continue
                }

                // An orphan run of table parts moves as its anonymous table.
                if let dy = replayOrphanTableRun(child, contentOrigin: contentOrigin,
                                                 oldContentOriginX: oldContentOriginX,
                                                 cursorY: &cursorY, shiftOutOfFlow: shiftOutOfFlow) {
                    if dy != 0 { lastFlowShiftY = dy }
                    continue
                }
                if let oldRect = results[child.id] {
                    let childMargin = childStyle.margin
                    // Clearance / float avoidance (§9.5, §9.5.2) inserted above
                    // the margin during layout.
                    cursorY += clearanceByNode[child.id] ?? 0
                    // Top margin (collapse offsets already handle overlap)
                    cursorY += childMargin.top
                    // The child keeps its used horizontal offset in the content box (its `margin-left`, negative or
                    // `auto`, CSS 2.2 §10.3.3): this is a move, not a re-layout. It used to land at the content edge,
                    // dropping the margin.
                    var newX = contentOrigin.x + (oldRect.origin.x - oldContentOriginX)
                    if let avoidX = floatAvoidanceX[child.id] { newX = contentOrigin.x + avoidX + childMargin.left }
                    let newOrigin = CGPoint(x: newX, y: contentOrigin.y + cursorY)
                    let offset = CGPoint(x: newOrigin.x - oldRect.origin.x, y: newOrigin.y - oldRect.origin.y)
                    lastFlowShiftY = offset.y
                    if abs(offset.x) > 0.1 || abs(offset.y) > 0.1 {
                        if shiftOutOfFlow {
                            offsetSubtree(child, dx: offset.x, dy: offset.y)
                        } else {
                            // The positioned path placed the out-of-flow boxes whose containing block is `node` (or
                            // above) at final coordinates already: moving them again put a product site's hero `img`
                            // (abspos in a static `picture`) one wrapper-offset too low. The same rule as the
                            // inline-run branch.
                            offsetSubtreeKeepingOutsideOutOfFlow(child, dx: offset.x, dy: offset.y,
                                                                 absCB: false, fixedCB: false)
                        }
                    }
                    cursorY += results[child.id]?.height ?? oldRect.height
                    cursorY += childMargin.bottom
                }

            case .inlineRun(let nodes):
                // Find any node with a rect to get the old Y position and run height.
                var oldRunY: CGFloat?
                var runHeight: CGFloat = 0
                for n in nodes {
                    // A float in the run is not on its lines, and an out-of-flow member has its own box, already
                    // placed.
                    if isFloatingNode(n) || isOutOfFlowElement(n) { continue }
                    // The run's own frame, where the member has one: an inline
                    // element's `results` is its own box and an atomic's its
                    // margin box on the line, neither of them the run top.
                    if let run = runFrames[n.id] {
                        if oldRunY == nil { oldRunY = run.minY }
                        if run.height > runHeight { runHeight = run.height }
                    } else if let r = results[n.id], let a = atomicRunBox[n.id] {
                        if oldRunY == nil { oldRunY = r.minY + a.top }
                        if a.height > runHeight { runHeight = a.height }
                    } else if let r = results[n.id] {
                        if oldRunY == nil { oldRunY = r.origin.y }
                        if r.height > runHeight { runHeight = r.height }
                    }
                }
                if let oldRunY = oldRunY {
                    // Use the old content origin for dx, NOT the first node's rect.
                    // This preserves text-align centering offsets applied by layoutInlineRun.
                    let dx = contentOrigin.x - oldContentOriginX
                    let dy = (contentOrigin.y + cursorY) - oldRunY
                    lastFlowShiftY = dy
                    if abs(dx) > 0.1 || abs(dy) > 0.1 {
                        // Use offsetSubtree so inline-block descendants are also shifted.
                        relayoutShiftRunMembers(nodes, dx: dx, dy: dy, outOfFlowShift: outOfFlowShift,
                                                shiftOutOfFlow: shiftOutOfFlow)
                    }
                    cursorY += runHeight
                } else {
                    // A run of floats / out-of-flow boxes only (no line boxes of its own). The out-of-flow members
                    // travel with the box like the `.block` branch's: an abspos `<a>` (inline-level before
                    // blockification) as the first child of the 2nd+ flex item stayed where the item's phase-5 layout
                    // put it — on the first item (watch home cards' ×).
                    for n in nodes where n.nodeType == .element {
                        if isFloatingNode(n) {
                            if abs(outOfFlowShift.x) > 0.1 || abs(lastFlowShiftY) > 0.1 {
                                offsetSubtree(n, dx: outOfFlowShift.x, dy: lastFlowShiftY)
                            }
                        } else if shiftOutOfFlow, isOutOfFlowElement(n),
                                  abs(outOfFlowShift.x) > 0.1 || abs(outOfFlowShift.y) > 0.1 {
                            offsetSubtree(n, dx: outOfFlowShift.x, dy: outOfFlowShift.y)
                        }
                    }
                }
            }
        }
    }

    /// The height of a one-line box holding `nodes`' atomic inlines, with the
    /// container's strut (CSS 2.2 §10.8.1): a baseline-aligned replaced box
    /// stands on the strut's baseline, so the line is at least its height plus
    /// the strut's descent, and never less than the strut. 0 in the quirks
    /// modes, where a line without text has no strut (Quirks §3.3).
    @inline(never)
    func measuredLineWithStrut(_ nodes: [HNode], container style: ResolvedStyle,
                               availableWidth: CGFloat, depth: Int) -> CGFloat {
        guard !lineHeightQuirk, let measurer = textMeasurer as? CoreTextMeasurer else { return 0 }
        let size = style.fontSize ?? 16
        guard size > 0 else { return 0 }
        let font = measurer.buildFont(style: style, size: size)
        let lh = style.lineHeight ?? CoreTextMeasurer.normalLineHeight(font)
        let ext = Self.inlineBoxExtent(ascent: FontMetrics.contentAscent(font as CTFont),
                                       descent: FontMetrics.contentDescent(font as CTFont), lineHeight: lh)
        var line = ext.0 + ext.1
        for n in nodes where n.nodeType == .element && usesReplacedSizing(n) {
            guard let ns = styleMap[n.id]?.style, ns.verticalAlign == .baseline else { continue }
            let h = measureIntrinsicSize(n, style: ns, availableWidth: availableWidth, depth: depth + 1).height
            line = max(line, max(ext.0, h) + ext.1)
        }
        return line
    }

    /// `measureIntrinsicSize`'s height of an inline run whose atomic inline-level or replaced box is nested inside
    /// inline boxes (`span > a > img`, a reference article infobox/portal icons): the height estimate only sees atomic
    /// boxes that are direct members of the run, so such a box counted 0. CSS 2.2 §10.6.3: the height of a block's
    /// inline content is the stack of its line boxes (§10.8), which only the inline formatting context builds — so lay
    /// the run out at the measured width, as WebKit does (its intrinsic heights come from a real layout). false — keep
    /// the estimate — when there is no nested atomic box, or when the run holds a float, an out-of-flow box or a
    /// block-level box inside an inline (those touch float contexts / the positioned queue / splitting). The run's
    /// descendants get rects at the origin; the real layout that follows every measurement overwrites them.
    @inline(never)
    func measureInlineRunByLayout(_ nodes: [HNode], container node: HNode, innerWidth: CGFloat, depth: Int,
                                  height: inout CGFloat, width: inout CGFloat) -> Bool {
        guard innerWidth.isFinite, innerWidth < 1e7, depth + 1 < maxDepth,
              textMeasurer is CoreTextMeasurer, inlineRunHasNestedAtomic(nodes) else { return false }
        let queued = deferredAbsolutes.count
        let size = layoutInlineFormattingContext(nodes, availableWidth: innerWidth, origin: .zero,
                                                 parentNode: node, depth: depth + 1)
        if deferredAbsolutes.count > queued { deferredAbsolutes.removeSubrange(queued...) }
        height += size.height
        width = max(width, size.width)
        return true
    }

    /// True when an atomic inline-level or replaced box sits inside an inline
    /// box of the run and nothing in it is a float, an out-of-flow box or a
    /// block-level box (`measureInlineRunByLayout`). Iterative, styles read
    /// through the boxed reference (no `ResolvedStyle` copy per level).
    @inline(never)
    func inlineRunHasNestedAtomic(_ nodes: [HNode]) -> Bool {
        var nested = false
        var stack: [(HNode, Bool)] = nodes.reversed().map { ($0, false) }
        while let (n, insideInlineBox) = stack.popLast() {
            guard n.nodeType == .element, let tag = n.tagName, !Self.skipTags.contains(tag),
                  let boxed = styleMap[n.id] else { continue }
            let display = boxed.style.display
            if display == .none { continue }
            let position = boxed.style.position
            if position == .absolute || position == .fixed || boxed.style.isFloatingBox { return false }
            if display.isAtomicInlineLevel || usesReplacedSizing(n) || Self.replacedElements.contains(tag) {
                if insideInlineBox { nested = true }
                continue
            }
            guard display == .inline || display == .contents else { return false }
            for child in PseudoElementStore.shared.flowChildren(of: n).reversed() { stack.append((child, true)) }
        }
        return nested
    }

    /// A block box whose floats belong to an ancestor's formatting context:
    /// in-flow `block`/`list-item` that is not a BFC root (§9.4.1).
    func measuresAsPlainBlock(_ node: HNode, _ style: ResolvedStyle) -> Bool {
        guard node.nodeType == .element, style.display == .block || style.display == .listItem else { return false }
        if node.tagName == "html" || node.tagName == "td" || node.tagName == "th" { return false }
        return !establishesBlockFormattingContext(node, style: style)
    }

    /// False where the children's margins never collapse through `node`'s
    /// edges: the root, table cells and every block formatting context root,
    /// flex/grid items included (CSS 2.2 §8.3.1) — the rule
    /// `layoutBlockContainer` applies as `isDocumentEdgeBox`.
    @inline(never)
    func blockChildMarginsCanEscape(_ node: HNode) -> Bool {
        if node.nodeType == .document || node.nodeType == .documentFragment { return false }
        if node.tagName == "html" || node.tagName == "td" || node.tagName == "th" { return false }
        guard let style = styleMap[node.id]?.style else { return true }
        if style.display == .tableCell { return false }
        return !establishesBlockFormattingContext(node, style: style)
    }

    func relayoutFlexChildren(_ node: HNode, contentOrigin: CGPoint, contentWidth: CGFloat, style: ResolvedStyle, depth: Int) {
        // Flex children were initially laid out with parentContentOrigin: .zero in Phase 3.
        // The old content origin was (margin + border + padding) relative to .zero.
        // We need to offset children from that old origin to the new contentOrigin.
        let box = resolveBoxModel(style: style, availableWidth: contentWidth)
        let oldContentOrigin = CGPoint(x: box.marginLeft + box.borderLeft + box.paddingLeft,
                                        y: box.marginTop + box.borderTop + box.paddingTop)
        let dx = contentOrigin.x - oldContentOrigin.x
        let dy = contentOrigin.y - oldContentOrigin.y
        if Self.rnLayoutDebug { print("[LD] relayoutFlexChildren \(dbgName(node)) co=\(contentOrigin) old=\(oldContentOrigin) d=(\(dx),\(dy))") }

        guard abs(dx) > 0.1 || abs(dy) > 0.1 else { return }

        // Generated boxes too (`flowChildren`): a `::before` flex item of a nested flex container stayed at its phase-3
        // origin near (0, 0) — a search site's related-search loupes all piled up in the page corner.
        for child in PseudoElementStore.shared.flowChildren(of: node) {
            offsetSubtree(child, dx: dx, dy: dy)
        }
    }

    /// Apply position:relative offsets to a node and its children.
    /// CSS spec: relative positioning shifts the box visually but the space
    /// it occupies in normal flow stays at its original position.
    func applyRelativeOffset(
        node: HNode,
        style: ResolvedStyle,
        availableWidth: CGFloat
    ) {
        guard style.position == .relative else { return }
        // A flex item is placed by its container's phase 4, which applies the
        // offset afterwards (`applyFlexItemRelativeOffsets`).
        if isFlexItem(node) { return }
        let offset = relativeOffset(style: style, availableWidth: availableWidth,
                                    rtl: containingBlockIsRTL(of: node))
        let dx = offset.width
        let dy = offset.height
        guard abs(dx) > 0.1 || abs(dy) > 0.1 else { return }
        if var frame = results[node.id] {
            frame.origin.x += dx
            frame.origin.y += dy
            results[node.id] = frame
        }
        for child in PseudoElementStore.shared.flowChildren(of: node) {
            offsetSubtree(child, dx: dx, dy: dy)
        }
    }

    /// CSS 2.2 §9.4.3: the offset `position: relative` moves a box by
    /// (zero for any other `position`). Shared by `applyRelativeOffset` and
    /// the inline formatting context, which places atomic inlines after it.
    ///
    /// Over-constrained `left` + `right`: `left` wins when the containing block is ltr, `right` when it is `rtl`. A
    /// percentage `top`/`bottom` against a containing block whose height is not definite (`percentHeightBase == nil`:
    /// it depends on content) behaves as `auto` (§9.3.2, Position 3 §3.1) — it used to resolve against the viewport
    /// height. `rtl` is the containing block's direction.
    func relativeOffset(style: ResolvedStyle, availableWidth: CGFloat, rtl: Bool = false) -> CGSize {
        guard style.position == .relative else { return .zero }
        var dx: CGFloat = 0
        var dy: CGFloat = 0
        let left = style.usedInset(.left, base: availableWidth)
        let right = style.usedInset(.right, base: availableWidth)
        if let left, let right {
            dx = rtl ? -right : left
        } else if let left {
            dx = left
        } else if let right {
            dx = -right
        }
        let vBase: CGFloat? = percentHeightBase
        if let top = style.usedInset(.top, base: vBase) {
            dy = top
        } else if let bottom = style.usedInset(.bottom, base: vBase) {
            dy = -bottom
        }
        guard abs(dx) > 0.1 || abs(dy) > 0.1 else { return .zero }
        return CGSize(width: dx, height: dy)
    }

    /// Recursively offset all rects in a subtree.
    func offsetSubtree(_ node: HNode, dx: CGFloat, dy: CGFloat) {
        if var rect = results[node.id] {
            rect.origin.x += dx
            rect.origin.y += dy
            results[node.id] = rect
        }
        // The inline fragment geometry is in the same coordinate space as
        // `results`, so it has to travel with it. Without this every inline run
        // inside a box that is positioned after its content was laid out (flex
        // phase 4, table cells, margin collapse re-origin) kept stale fragment
        // rects, and the per-fragment paint/tap targets landed at the old spot.
        if var frags = fragmentRects[node.id] {
            for i in frags.indices { frags[i] = frags[i].offsetBy(dx: dx, dy: dy) }
            fragmentRects[node.id] = frags
        }
        if var boxes = inlinePaintBoxes[node.id] {
            for i in boxes.indices { boxes[i] = boxes[i].offsetBy(dx: dx, dy: dy) }
            inlinePaintBoxes[node.id] = boxes
        }
        if let run = runFrames[node.id] {
            runFrames[node.id] = run.offsetBy(dx: dx, dy: dy)
        }
        for child in PseudoElementStore.shared.flowChildren(of: node) {
            offsetSubtree(child, dx: dx, dy: dy)
        }
    }

    // MARK: - Intrinsic Size Measurement

    /// Intrinsic *content* width of a form control, or nil when the element is not
    /// a sized control.
    ///
    /// A text `<input>` is `size` (default 20) average character widths wide and a
    /// `<textarea>` is `cols` (default 20) wide — not `auto`, which is what made
    /// every unstyled control stretch to the full container width (402 px against
    /// WebKit's 154 px). The per-character advance is measured in the control's own
    /// resolved font so this tracks whatever the UA control font ends up being.
    /// A form control's own line box: `line-height` when the author set one,
    /// otherwise the *normal* line height of its font.
    func controlLineHeight(_ style: ResolvedStyle) -> CGFloat {
        if let lh = style.lineHeight { return lh }
        #if canImport(UIKit)
        if let measurer = textMeasurer as? CoreTextMeasurer {
            return CoreTextMeasurer.normalLineHeight(measurer.buildFont(
                fontFamily: style.fontFamily, fontWeight: style.fontWeight,
                fontStyle: style.fontStyle, size: max(0.01, style.fontSize ?? 16)))
        }
        #endif
        return (style.fontSize ?? 16) * 1.4
    }

    /// The inner text block of a `<input type=text>` carries 1 px of padding on
    /// each side in WebKit's UA sheet, and `preferredContentLogicalWidth` adds
    /// it to the `size`-derived width.
    static let textControlInnerPadding: CGFloat = 2

    /// Widest rendering of a date/time field's value, which is what WebKit
    /// sizes the control from.
    static func dateFieldTemplate(_ type: String) -> String {
        switch type {
        case "month": return "MM/YYYY"
        case "week": return "WW/YYYY"
        case "time": return "HH:MM AM"
        case "datetime-local": return "MM/DD/YYYY HH:MM AM"
        default: return "MM/DD/YYYY"
        }
    }

    /// Form-control types that WebKit gives the `RenderMenuList` minimum border
    /// box height to (15 px here), because they are popup-backed rather than
    /// plain text fields.
    static let popupBackedInputTypes: Set<String> = ["date", "month", "week", "time", "datetime-local"]

    func controlIntrinsicContentWidth(_ node: HNode, style: ResolvedStyle, box: BoxModel) -> CGFloat? {
        // One model for every control kind, `formControlIntrinsicContentSize` (`Layout/CSSFormControlSizing.swift`).
        formControlIntrinsicContentSize(node, style: style, box: box)?.width
    }

    /// Measure a node's intrinsic size without committing layout rects.
    /// Used for flex-basis:auto and inline-block width determination.
    func measureIntrinsicSize(
        _ node: HNode,
        style: ResolvedStyle,
        availableWidth: CGFloat,
        depth: Int,
        skipTableSizing: Bool = false
    ) -> CGSize {
        // Depth guard to prevent stack overflow on deeply nested pages
        guard depth < maxDepth else { return .zero }

        // Text nodes: measure text content directly using parent's inherited style
        if node.nodeType == .text {
            guard let text = node.textContent else { return .zero }
            let parentBoxed = node.parent.flatMap { styleMap[$0.id] }
            let ws = parentBoxed?.style.whiteSpace ?? .normal
            let tt = parentBoxed?.style.textTransform ?? .none
            let normalized = normalizeStandaloneWhitespace(text, whiteSpace: ws)
            let trimmed = applyTextTransform(normalized, transform: tt)
            guard !trimmed.isEmpty else { return .zero }
            let effectiveMaxWidth = (ws == .nowrap || ws == .pre) ? CGFloat.greatestFiniteMagnitude : availableWidth
            return textMeasurer.measureText(trimmed, boxedStyle: parentBoxed, maxWidth: effectiveMaxWidth)
        }

        // Replaced image/media/frame/svg boxes: their used size.
        if node.nodeType == .element, usesReplacedSizing(node) {
            return replacedMeasuredOuterSize(node, style: style, availableWidth: availableWidth)
        }

        // If there's explicit width/height, use those
        let w = resolveWidth(style: style, availableWidth: availableWidth)
        let h = resolveHeightAgainstCB(style: style)

        if let w, let h {
            let box = resolveBoxModel(style: style, availableWidth: availableWidth)
            // For border-box, w/h already include padding+border — only add margin.
            // For content-box, add the full box model.
            if style.boxSizing == .borderBox {
                return CGSize(
                    width: w + box.marginLeft + box.marginRight,
                    height: h + box.marginTop + box.marginBottom
                )
            }
            return CGSize(
                width: w + box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight + box.marginLeft + box.marginRight,
                height: h + box.paddingTop + box.paddingBottom + box.borderTop + box.borderBottom + box.marginTop + box.marginBottom
            )
        }

        // aspect-ratio: derive missing dimension from the known one
        if let ar = style.aspectRatio, ar > 0 {
            let box = resolveBoxModel(style: style, availableWidth: availableWidth)
            let effectiveW = w ?? (h.map { $0 * ar }) ?? availableWidth
            let effectiveH = h ?? (effectiveW / ar)
            return CGSize(
                width: effectiveW + box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight + box.marginLeft + box.marginRight,
                height: effectiveH + box.paddingTop + box.paddingBottom + box.borderTop + box.borderBottom + box.marginTop + box.marginBottom
            )
        }

        // Tables size their columns; the generic "widest child" rule would give a nested table the width of its widest
        // cell instead of its whole the used width `layoutTable` gives it and the height of its rows at those column
        // widths.
        if !skipTableSizing, isTableElement(node, display: style.display) {
            let tw = tableIntrinsicWidth(node, style: style,
                                         availableWidth: availableWidth, depth: depth)
            if tw > 0, let th = tableIntrinsicHeight(node, availableWidth: availableWidth, depth: depth) {
                return CGSize(width: tw, height: th)
            }
        }
        // §17.2.1: a table-internal box outside a table box measures as its anonymous table (the first of a run; later
        // ones 0).
        if !skipTableSizing, let orphan = orphanTableMeasuredSize(node, availableWidth: availableWidth, depth: depth) {
            return orphan
        }

        // SVG elements: use HTML width/height attributes as intrinsic size.
        // SVGs have children (<path>, <g>, etc.) so they don't match children.isEmpty.
        if node.tagName == "svg" {
            let box = resolveBoxModel(style: style, availableWidth: availableWidth)
            let svgW = w ?? node.attributes["width"].flatMap { Double($0) }.map { CGFloat($0) }
            let svgH = h ?? node.attributes["height"].flatMap { Double($0) }.map { CGFloat($0) }
            let fallbackW = svgW ?? min(300, availableWidth)
            let fallbackH = svgH ?? (fallbackW / 2)
            return CGSize(
                width: fallbackW + box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight + box.marginLeft + box.marginRight,
                height: fallbackH + box.paddingTop + box.paddingBottom + box.borderTop + box.borderBottom + box.marginTop + box.marginBottom
            )
        }

        // A control's own intrinsic size, whatever DOM children it has (`<option>`s and a textarea's text are data).
        if isSizedFormControl(node), let size = formControlMeasuredSize(node, style: style, w: w, h: h,
                                                                       availableWidth: availableWidth) {
            return size
        }

        // Replaced elements (img, video, canvas, etc.) with no children need
        // a fallback intrinsic size — otherwise they measure as 0×0.
        if let tag = node.tagName, Self.replacedElements.contains(tag),
           node.flatTreeChildren.isEmpty || (tag == "textarea" && !Self.textareaChildrenLegacy) {   // text = default value
            let box = resolveBoxModel(style: style, availableWidth: availableWidth)
            // CSS 2.1 §10.3.2: a replaced element with one specified dimension and an intrinsic ratio derives the other
            // one from it. Without this the `min(300, availableWidth)` fallback below won — so a page's two hero
            // graphics (`position:absolute; height:120px` and `right:0; height:150px`, no width) were both laid out 300
            // px wide, which is what put the court graphic over the centre of the header and the jersey on top of "No
            // Games Today".
            let ratio = replacedIntrinsicRatio(node, style: style)
            let fallbackW = w
                ?? (h.flatMap { hh in ratio.map { hh * $0 } })
                ?? controlIntrinsicContentWidth(node, style: style, box: box)
                ?? replacedStampedIntrinsicSize(node).map { min($0.width, availableWidth) }
                ?? min(300, availableWidth)
            let fallbackH: CGFloat
            if let h {
                fallbackH = h
            } else if let ratio, ratio > 0, tag != "input", tag != "select", tag != "textarea" {
                fallbackH = fallbackW / ratio
            } else if tag == "input" || tag == "select" {
                let inputType = (node.attributes["type"] ?? "").lowercased()
                if inputType == "checkbox" || inputType == "radio" {
                    fallbackH = max(0, 16 - box.borderTop - box.paddingTop - box.paddingBottom - box.borderBottom)
                } else {
                    // Form controls: font-based intrinsic height
                    let fontSize = style.fontSize ?? 16
                    fallbackH = style.lineHeight ?? (fontSize * 1.4)
                }
            } else if tag == "textarea" {
                let fontSize = style.fontSize ?? 16
                fallbackH = (style.lineHeight ?? (fontSize * 1.4))
                    * CGFloat(max(1, Int(node.attributes["rows"] ?? "") ?? 2))
            } else {
                fallbackH = fallbackW / 2
            }
            return CGSize(
                width: fallbackW + box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight + box.marginLeft + box.marginRight,
                height: fallbackH + box.paddingTop + box.paddingBottom + box.borderTop + box.borderBottom + box.marginTop + box.marginBottom
            )
        }

        // (An empty box with a background image/gradient is measured like any other empty box: backgrounds never
        // contribute to intrinsic sizes — CSS 2.2 §10.3.5/§10.6.3)

        // Measure children to determine intrinsic size
        let box = resolveBoxModel(style: style, availableWidth: availableWidth)
        let innerWidth = w ?? box.contentWidth

        // Check if this node is a flex container — use flex-aware intrinsic sizing
        let isFlex = style.display == .flex || style.display == .inlineFlex
        let isGrid = style.display == .grid || style.display == .inlineGrid
        let isFlexRow = isFlex && (style.flexDirection == .row || style.flexDirection == .rowReverse)

        var totalHeight: CGFloat = 0
        var maxChildWidth: CGFloat = 0

        if isGrid {
            // Grid 2 §12 over the real items.
            maxChildWidth = w ?? innerWidth
            totalHeight = h ?? gridIntrinsicContentHeight(node, style: style, contentWidth: innerWidth,
                                                          depth: depth)
        } else if isFlex {
            // Flex intrinsic sizing: measure each flex child individually
            // Flatten display:contents children (same as main flex layout path)
            var flatFlexChildren: [HNode] = []
            func flattenFlex(_ nodes: [HNode]) {
                for child in nodes {
                    let cs = styleMap[child.id]?.style ?? ResolvedStyle()
                    if cs.display == .contents {
                        flattenFlex(child.flatTreeChildren)
                    } else {
                        flatFlexChildren.append(child)
                    }
                }
            }
            let orderedChildren = orderedFlexChildren(of: node, styleMap: styleMap, reversed: false)
            flattenFlex(orderedChildren)
            let mainGap = isFlexRow ? (style.columnGap ?? style.gap) : (style.rowGap ?? style.gap)
            var totalMainSize: CGFloat = 0
            var maxCrossSize: CGFloat = 0
            var childCount = 0
            let flexItems = flatFlexChildren.filter { child in
                if child.nodeType == .comment { return false }
                if child.nodeType == .text, let text = child.textContent, isHTMLWhitespaceOnly(text) { return false }
                guard let cs = styleMap[child.id]?.style else { return true }
                return cs.display != .none && cs.position != .absolute && cs.position != .fixed
            }
            // A single-line row: each item measured at its flexed width (§9.7).
            let flexedWidths: (used: [CGFloat], hypothetical: [CGFloat])? = isFlexRow && style.flexWrap == .nowrap
                && innerWidth.isFinite && innerWidth < 1e7 && !flexItems.isEmpty
                ? flexMeasuredRowOuterWidths(flexItems, container: style, innerWidth: innerWidth, depth: depth)
                : nil

            for (itemIndex, child) in flexItems.enumerated() {
                let childStyle = styleMap[child.id]?.style ?? ResolvedStyle()
                let childIntrinsic: CGSize
                if let flexedWidths {
                    // Measured at the used width; the width it contributes is
                    // the hypothetical one when it grew (§9.9.1).
                    let h = flexRowItemHeightAtUsedWidth(child, outerWidth: flexedWidths.used[itemIndex],
                                                         containerWidth: innerWidth, depth: depth + 1)
                    childIntrinsic = CGSize(width: min(flexedWidths.used[itemIndex],
                                                       flexedWidths.hypothetical[itemIndex]), height: h)
                } else {
                    childIntrinsic = measureIntrinsicSize(child, style: childStyle, availableWidth: innerWidth, depth: depth + 1)
                }

                if isFlexRow {
                    totalMainSize += childIntrinsic.width + (childCount > 0 ? mainGap : 0)
                    if childIntrinsic.height > maxCrossSize { maxCrossSize = childIntrinsic.height }
                } else {
                    totalMainSize += childIntrinsic.height + (childCount > 0 ? mainGap : 0)
                    if childIntrinsic.width > maxCrossSize { maxCrossSize = childIntrinsic.width }
                }
                childCount += 1
            }

            if isFlexRow {
                maxChildWidth = w ?? totalMainSize
                totalHeight = h ?? maxCrossSize
            } else {
                maxChildWidth = w ?? maxCrossSize
                totalHeight = h ?? totalMainSize
            }
        } else {
            // Block/inline intrinsic sizing
            let groups = groupChildren(PseudoElementStore.shared.flowChildren(of: node), styleMap: styleMap)
            // CSS 2.2 §9.5: floats are out of flow — they add nothing to the in-flow height; the lowest float margin
            // edge (from the top of this content box) only counts for a BFC root, §10.6.7.
            var floatBottom: CGFloat = 0
            // Top of the inline run just measured: a float after it is placed
            // beside its last line (§9.5.1; `mergeFloatsIntoInlineRuns`).
            var previousRunTop: CGFloat?

            for group in groups {
                switch group.group {
                case .block(let child):
                    let childStyle = styleMap[child.id]?.style ?? ResolvedStyle()
                    if childStyle.display == .none || childStyle.position == .absolute || childStyle.position == .fixed { continue }
                    if isFloatingNode(child) {
                        let fi = measureIntrinsicSize(child, style: childStyle, availableWidth: innerWidth, depth: depth + 1)
                        let top = previousRunTop.map { max($0, totalHeight - (style.lineHeight ?? totalHeight - $0)) }
                            ?? totalHeight
                        floatBottom = max(floatBottom, top + fi.height)
                        if fi.width > maxChildWidth { maxChildWidth = fi.width }
                        continue
                    }
                    previousRunTop = nil
                    measuredFloatOverhang = 0
                    let childIntrinsic = measureIntrinsicSize(child, style: childStyle, availableWidth: innerWidth, depth: depth + 1)
                    if measuredFloatOverhang > 0, measuresAsPlainBlock(child, childStyle) {
                        floatBottom = max(floatBottom, totalHeight + childIntrinsic.height + measuredFloatOverhang)
                    }
                    totalHeight += childIntrinsic.height
                    if childIntrinsic.width > maxChildWidth { maxChildWidth = childIntrinsic.width }
                case .inlineRun(let allNodes):
                    previousRunTop = totalHeight
                    // Out-of-flow boxes take no part in the inline formatting
                    // context, so they must not contribute to the intrinsic size
                    // of their container (CSS 2.1 §9.3.1). A float in the run
                    // sits at the top of its line (§9.5.1).
                    let nodes = allNodes.filter { n in
                        guard n.nodeType == .element else { return true }
                        let ns = styleMap[n.id]?.style ?? ResolvedStyle()
                        if isFloatingNode(n), ns.display != .none {
                            let fi = measureIntrinsicSize(n, style: ns, availableWidth: innerWidth, depth: depth + 1)
                            floatBottom = max(floatBottom, totalHeight + fi.height)
                            return false
                        }
                        return ns.display != .none && ns.position != .absolute && ns.position != .fixed
                    }
                    if nodes.isEmpty { continue }
                    // a run whose atomic inline or replaced box sits inside inline boxes is measured by its real line
                    // boxes at this width (WebKit lays it out).
                    if measureInlineRunByLayout(nodes, container: node, innerWidth: innerWidth, depth: depth,
                                                height: &totalHeight, width: &maxChildWidth) {
                        continue
                    }
                    // A run of nothing but collapsible white space generates no line box at all. `layoutBlockContainer`
                    // already skips these (`isWhitespaceOnlyInlineRun`); intrinsic measurement did not, so every
                    // newline between two block children added a full line box of phantom height. On a product site's
                    // footer (a column flex container whose items are sized from this measurement) that was ~112 px per
                    // column.
                    if isWhitespaceOnlyInlineRun(nodes) { continue }
                    // Check for inline-block children — their intrinsic sizes
                    // must be included so the container is wide enough to hold them
                    // side-by-side (mirroring the segmented layout in layoutInlineRun).
                    var hasIB = false
                    for n in nodes where n.nodeType == .element {
                        let ns = styleMap[n.id]?.style ?? ResolvedStyle()
                        if ns.display.isAtomicInlineLevel { hasIB = true; break }
                    }
                    if hasIB {
                        // Measure like the segmented inline layout: sum inline-block
                        // intrinsic widths AND text segment widths horizontally.
                        // Note: CTFramesetter returns 0 width for whitespace-only strings,
                        // so we use NSString.size(withAttributes:) for whitespace-only text
                        // which correctly includes trailing whitespace width.
                        var runWidth: CGFloat = 0
                        var runHeight: CGFloat = 0
                        var currentTextNodes: [HNode] = []
                        for n in nodes {
                            if n.nodeType == .element {
                                let ns = styleMap[n.id]?.style ?? ResolvedStyle()
                                if ns.display.isAtomicInlineLevel {
                                    // Flush accumulated text nodes
                                    if !currentTextNodes.isEmpty {
                                        let attr = NSMutableAttributedString()
                                        collectAttributedTextForMeasurement(nodes: currentTextNodes, into: attr)
                                        if attr.length > 0 {
                                            let sz = measureInlineTextWidth(attr)
                                            runWidth += sz.width
                                            if sz.height > runHeight { runHeight = sz.height }
                                        }
                                        currentTextNodes = []
                                    }
                                    let childIntrinsic = measureIntrinsicSize(n, style: ns, availableWidth: innerWidth, depth: depth + 1)
                                    runWidth += childIntrinsic.width
                                    if childIntrinsic.height > runHeight { runHeight = childIntrinsic.height }
                                } else {
                                    currentTextNodes.append(n)
                                }
                            } else {
                                currentTextNodes.append(n)
                            }
                        }
                        // Flush trailing text nodes
                        if !currentTextNodes.isEmpty {
                            let attr = NSMutableAttributedString()
                            collectAttributedTextForMeasurement(nodes: currentTextNodes, into: attr)
                            if attr.length > 0 {
                                let sz = measureInlineTextWidth(attr)
                                runWidth += sz.width
                                if sz.height > runHeight { runHeight = sz.height }
                            }
                        }
                        // CSS 2.2 §10.8.1: the line box starts with the block's strut, and a replaced box sits on its
                        // baseline.
                        runHeight = max(runHeight, measuredLineWithStrut(nodes, container: style,
                                                                         availableWidth: innerWidth, depth: depth))
                        totalHeight += runHeight
                        if runWidth > maxChildWidth { maxChildWidth = runWidth }
                    } else {
                        let attributed = NSMutableAttributedString()
                        collectAttributedTextForMeasurement(nodes: nodes, into: attributed)
                        if attributed.length > 0 {
                            let size = textMeasurer.measureAttributedText(attributed, maxWidth: innerWidth)
                            totalHeight += size.height
                            if size.width > maxChildWidth { maxChildWidth = size.width }
                        }
                    }
                }
            }

            maxChildWidth = w ?? maxChildWidth
            if floatBottom > totalHeight {
                if measuresAsPlainBlock(node, style) {
                    measuredFloatOverhang = floatBottom - totalHeight
                        - (box.paddingBottom + box.borderBottom + box.marginBottom)
                } else {
                    totalHeight = floatBottom   // a BFC root contains its floats (§10.6.7)
                }
            } else {
                measuredFloatOverhang = 0
            }
            totalHeight = h ?? totalHeight
        }

        let contentW = maxChildWidth
        let contentH = totalHeight

        return CGSize(
            width: contentW + box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight + box.marginLeft + box.marginRight,
            height: contentH + box.paddingTop + box.paddingBottom + box.borderTop + box.borderBottom + box.marginTop + box.marginBottom
        )
    }

    // MARK: - Min-Content Width (for flex min-width: auto)

    /// Measures the minimum content width of a node — the narrowest it can be
    /// without overflowing. For text, this is the width of the longest word.
    /// Per CSS spec, flex items use this as `min-width: auto`.
    /// `ignoringSpecifiedWidth` skips the "an explicit width *is* the min-content
    /// width" shortcut for `node` itself, which is what CSS Flexbox §4.5 needs: the
    /// automatic minimum size of a flex item is the *smaller* of its specified size
    /// suggestion and its content size suggestion. Returning the specified width
    /// alone made `width: 14px` items refuse to shrink below 14 px
    /// (CSSLayoutTest t36/t70).
    func measureMinContentWidth(
        _ node: HNode,
        style: ResolvedStyle,
        depth: Int,
        ignoringSpecifiedWidth: Bool = false
    ) -> CGFloat {
        guard depth < maxDepth else { return 0 }

        // Text nodes: use PretextMeasurer to find the widest word (min-content width).
        // Unlike CoreText with maxWidth:1 (which breaks within words), pretext segments
        // text into words and returns the widest individual word measurement.
        if node.nodeType == .text {
            guard let text = node.textContent else { return 0 }
            let parentBoxed = node.parent.flatMap { styleMap[$0.id] }
            let ws = parentBoxed?.style.whiteSpace ?? .normal
            let tt = parentBoxed?.style.textTransform ?? .none
            let normalized = normalizeWhitespace(text, whiteSpace: ws)
            let trimmed = applyTextTransform(normalized, transform: tt)
            guard !trimmed.isEmpty else { return 0 }
            // For nowrap, min-content is the full text width (no breaks allowed), unrounded like every intrinsic width.
            if ws == .nowrap || ws == .pre {
                return textMeasurer.maxContentWidth(trimmed, boxedStyle: parentBoxed)
            }
            // Use PretextMeasurer: segments text into words, measures each,
            // returns the width of the widest single word.
            let font = (textMeasurer as? CoreTextMeasurer)?.buildFont(
                fontFamily: parentBoxed?.style.fontFamily,
                fontWeight: parentBoxed?.style.fontWeight,
                fontStyle: parentBoxed?.style.fontStyle,
                size: parentBoxed?.style.fontSize ?? 16
            ) ?? UIFont.systemFont(ofSize: parentBoxed?.style.fontSize ?? 16)
            // CSS Text §5.5 / CSS Sizing §4.1. `overflow-wrap: anywhere` and
            // `word-break: break-all` (and the deprecated `word-break: break-word`,
            // which is defined as `overflow-wrap: anywhere`) put a soft wrap
            // opportunity between every typographic character unit, so min-content
            // collapses to the widest grapheme cluster. `overflow-wrap: break-word`
            // is explicitly excluded: it licenses the break at *layout* time only
            // and leaves intrinsic sizes word-based.
            let ow = parentBoxed?.style.overflowWrap ?? .normal
            let wb = parentBoxed?.style.wordBreak ?? .normal
            let breakAnywhere = ow == .anywhere || wb == .breakAll || wb == .breakWord
            return PretextMeasurer.minContentWidth(
                text: trimmed,
                font: font,
                letterSpacing: parentBoxed?.style.letterSpacing ?? 0,
                whiteSpace: ws,
                breakAnywhere: breakAnywhere
            )
        }

        // Replaced boxes: Sizing 3 §5.2 contributions (c03: an img's min-content is its natural width, the flex content
        // size suggestion).
        if node.nodeType == .element, usesReplacedSizing(node) {
            return replacedContentContribution(node, style: style, minContent: true,
                                               ignoringSpecifiedWidth: ignoringSpecifiedWidth)
        }

        // A table's min-content contribution is its columns' (§17.5.2.2), not the widest cell or its percentage width
        // against 0.
        if isTableElement(node, display: style.display),
           let table = tableIntrinsicContributions(node, depth: depth) {
            return table.min
        }
        // §17.2.1: see `measureMaxContentWidth`.
        if let orphan = orphanTableContribution(node, depth: depth) { return orphan.min }

        // Explicit width: that IS the min content width — but the min-content
        // *contribution* is the outer (border-box) width, the same
        // `+ padding + border` the container path adds at the bottom of this
        // function. Returning the bare content width made a
        // `<td style="width:20px; padding:2px">` contribute 20 where every other
        // box contributes 24 (cases 210-214/318).
        if !ignoringSpecifiedWidth, !widthIsCyclicPercentage(style),
           let w = resolveWidth(style: style, availableWidth: 0) {
            let box = resolveBoxModel(style: style, availableWidth: 0)
            let edge = box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight
            return clampIntrinsicContribution(style.boxSizing == .borderBox ? w : w + edge,
                                              style: style, edge: edge)
        }

        // A form control's min-content contribution is its intrinsic width (WebKit: a text field does not shrink below
        // it in a flex/grid row, u50/u51).
        if isSizedFormControl(node) {
            let box = resolveBoxModel(style: style, availableWidth: 0)
            if let cw = formControlUsedContentWidth(node, style: style, box: box, availableWidth: 0) {
                return cw + box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight
            }
        }

        // Replaced elements: use intrinsic width attribute or fallback
        if let tag = node.tagName, Self.replacedElements.contains(tag) {
            if let wAttr = node.attributes["width"], let w = Double(wAttr) {
                return CGFloat(w)
            }
            return 0
        }

        // Ruby 1 §2: the widest unbreakable column.
        if isRubyContainer(node) {
            return rubyMinContentWidth(node, depth: depth)
        }

        // Nothing in the box can wrap (`white-space: nowrap`/`pre` all the way
        // down): min-content is max-content (`nowrapSubtreeMinContentIsMaxContent`).
        if style.textIndent == 0, nowrapSubtreeMinContentIsMaxContent(node, style: style) {
            return measureMaxContentWidth(node, style: style, depth: depth,
                                          ignoringSpecifiedWidth: ignoringSpecifiedWidth)
        }

        // Container: recurse into children to find the widest min-content child
        let box = resolveBoxModel(style: style, availableWidth: 0)
        let isFlex = style.display == .flex || style.display == .inlineFlex
        let isFlexRow = isFlex && (style.flexDirection == .row || style.flexDirection == .rowReverse)

        var maxChildMinWidth: CGFloat = 0

        if style.display == .grid || style.display == .inlineGrid {
            // Grid 2 §5.2 / §12: the column tracks sized under a min-content constraint, plus the gaps.
            maxChildMinWidth = gridIntrinsicContentWidth(node, style: style, depth: depth, maxContent: false)
        } else if isFlexRow {
            // Row flex: sum of children's min-content widths + gaps
            let gap = style.columnGap ?? style.gap
            var total: CGFloat = 0
            var count = 0
            for child in PseudoElementStore.shared.flowChildren(of: node) {
                let cs = styleMap[child.id]?.style ?? ResolvedStyle()
                if cs.display == .none || cs.position == .absolute || cs.position == .fixed { continue }
                if child.nodeType == .comment { continue }
                if let t = child.tagName, Self.skipTags.contains(t) { continue }
                // white space between items is not an item, so it takes no gap (the footer icons' `gap: 16px` was
                // counted 4 times for 2 items: min-content 162, not 114).
                if isInterItemWhiteSpace(child) { continue }
                let childMin = measureMinContentWidth(child, style: cs, depth: depth + 1)
                    + intrinsicMarginContribution(child, cs)
                total += childMin + (count > 0 ? gap : 0)
                count += 1
            }
            maxChildMinWidth = total
        } else if style.textIndent != 0,
                  [.block, .inlineBlock, .listItem, .tableCell, .tableCaption].contains(style.display) {
            // (Block containers only: an inline box inherits `text-indent` but
            // its lines are its container's, which counts the indent once.)
            // Text 3 §7.1: the indented lines carry `text-indent` into the
            // min-content width too (a percentage is 0 against the intrinsic base).
            maxChildMinWidth = indentedMinContentWidthOfChildren(
                node, indent: style.textIndent, hanging: style.textIndentHanging,
                eachLine: style.textIndentEachLine, depth: depth)
        } else {
            // Block / column flex: widest child's min-content width. A block
            // container's inline runs that hold inline elements are measured as
            // one string (`inlineRunsMinContentAsText`: an unbreakable segment
            // runs across element edges); their members are skipped below.
            var coveredByRuns: Set<UUID> = []
            if [.block, .inlineBlock, .listItem, .tableCell, .tableCaption, .inline].contains(style.display),
               let runs = inlineRunsMinContentAsText(node, depth: depth) {
                maxChildMinWidth = runs.width
                coveredByRuns = runs.covered
            }
            for child in node.flatTreeChildren {
                if !coveredByRuns.isEmpty, coveredByRuns.contains(child.id) { continue }
                let cs = styleMap[child.id]?.style ?? ResolvedStyle()
                if cs.display == .none || cs.position == .absolute || cs.position == .fixed { continue }
                if child.nodeType == .comment { continue }
                if let t = child.tagName, Self.skipTags.contains(t) { continue }
                // The min-content *contribution* is the margin box.
                let childMin = measureMinContentWidth(child, style: cs, depth: depth + 1)
                    + intrinsicMarginContribution(child, cs)
                if childMin > maxChildMinWidth { maxChildMinWidth = childMin }
            }
        }

        let minEdge = box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight
        let minOuter = maxChildMinWidth + minEdge
        return ignoringSpecifiedWidth ? minOuter
            : clampIntrinsicContribution(minOuter, style: style, edge: minEdge)
    }

    /// Sizing 3 §5.2 / CSS 2.2 §10.3.5: a box's min-/max-content contribution is its size clamped by `min-width` /
    /// `max-width`. `outer` and the result are border-box widths. Only fixed lengths clamp: a percentage against the
    /// intrinsic (zero) base is treated as `none`/`auto`, like WebKit's preferred widths. CSS Sizing 3 §5.2.1: a
    /// non-replaced box's `width` holding a percentage (`100%`, `calc(100% - 10px)`) is cyclic while its containing
    /// block is being sized from its content, so for its *intrinsic contributions* it is treated as the initial value
    /// `auto` — its content's size — not as a percentage of zero (WebKit's preferred widths only take a fixed `width`).
    /// a search site's sign-in: a float holding a `width:100%` header shrank to its padding and the button overflowed
    /// it. (Replaced boxes go through `replacedContentContribution` before this.)
    func widthIsCyclicPercentage(_ style: ResolvedStyle) -> Bool {
        if style.widthPercent != nil { return true }
        if let expr = style.widthCalcExpr, expr.contains("%") { return true }
        return false
    }

    func clampIntrinsicContribution(_ outer: CGFloat, style: ResolvedStyle, edge: CGFloat) -> CGFloat {
        var v = outer
        if style.maxWidthPercent == nil, style.maxWidthCalcExpr == nil, let mx = style.maxWidth {
            v = min(v, style.boxSizing == .borderBox ? max(mx, edge) : mx + edge)
        }
        if style.minWidthPercent == nil, style.minWidthCalcExpr == nil, let mn = style.minWidth {
            v = max(v, style.boxSizing == .borderBox ? max(mn, edge) : mn + edge)
        }
        return v
    }

    /// An element child's horizontal margins as they count in its parent's
    /// intrinsic widths (`auto` counts 0; text has none).
    func intrinsicMarginContribution(_ child: HNode, _ cs: ResolvedStyle) -> CGFloat {
        guard child.nodeType == .element else { return 0 }
        return (cs.marginAutoLeft ? 0 : cs.margin.left) + (cs.marginAutoRight ? 0 : cs.margin.right)
    }

    // MARK: - Max-Content Width (CSS Sizing §5.1)

    /// Measures the **max-content** width of a node: the width it would take on
    /// an infinitely wide line, i.e. with no soft wrap opportunity taken at all.
    ///
    /// This is the "preferred width" of CSS 2.1 §10.3.5 shrink-to-fit, the
    /// content size suggestion of CSS Flexbox §9.2.3 E, and the max-content
    /// contribution a grid `auto` track grows toward (CSS Grid §12.5).
    /// `measureIntrinsicSize` cannot serve as any of them: it is always
    /// constrained by `availableWidth`, so it returns the *already wrapped*
    /// width and a box can never be told to fill its line
    /// (CSSLayoutTest 404/406/407 came out 39 px against WebKit's 40/40/44).
    ///
    /// It is deliberately **not** `measureIntrinsicSize(availableWidth: .max)`:
    /// that resolves every percentage width/padding/margin against a huge base.
    /// Percentages resolve against a **zero** base here, exactly as
    /// `measureMinContentWidth` does, which is what intrinsic sizing asks for.
    ///
    /// Returns the **outer** width (content + padding + border) and, like
    /// `measureMinContentWidth`, excludes the node's own margins.
    /// `HYDRADOM_FLOAT_INTRINSIC_LEGACY=1`: floats in an inline formatting context
    /// contribute to the max-content width as their own row (old rule, A/B).
    nonisolated static let floatIntrinsicLegacy = ProcessInfo.processInfo.environment["HYDRADOM_FLOAT_INTRINSIC_LEGACY"] == "1"

    func measureMaxContentWidth(
        _ node: HNode,
        style: ResolvedStyle,
        depth: Int,
        ignoringSpecifiedWidth: Bool = false
    ) -> CGFloat {
        guard depth < maxDepth else { return 0 }

        // Text: the whole string on one line (forced breaks still break).
        if node.nodeType == .text {
            guard let text = node.textContent else { return 0 }
            let parentBoxed = node.parent.flatMap { styleMap[$0.id] }
            let ws = parentBoxed?.style.whiteSpace ?? .normal
            let tt = parentBoxed?.style.textTransform ?? .none
            let normalized = normalizeWhitespace(text, whiteSpace: ws)
            let trimmed = applyTextTransform(normalized, transform: tt)
            guard !trimmed.isEmpty else { return 0 }
            return textMeasurer.maxContentWidth(trimmed, boxedStyle: parentBoxed)
        }
        guard node.nodeType == .element else { return 0 }

        // Replaced boxes: a percentage width acts as `auto` (Sizing 3 §5.2.1),
        // so a float around `<img style="width:100%">` is the natural width (c04).
        if usesReplacedSizing(node) {
            return replacedContentContribution(node, style: style, minContent: false,
                                               ignoringSpecifiedWidth: ignoringSpecifiedWidth)
        }

        // A table's max-content contribution is the sum of its columns plus spacing, borders and padding, whatever its
        // percentage width.
        if isTableElement(node, display: style.display),
           let table = tableIntrinsicContributions(node, depth: depth) {
            return table.max
        }
        // §17.2.1: a table-internal box outside a table box contributes its anonymous table's width (the first of a
        // run).
        if let orphan = orphanTableContribution(node, depth: depth) { return orphan.max }

        // A declared width IS the max-content contribution (CSS Sizing §5.2.1):
        // outer, so the caller can compare it with a container's content width.
        // A percentage one is cyclic here and counts as `auto` (below).
        if !ignoringSpecifiedWidth, !widthIsCyclicPercentage(style),
           let w = resolveWidth(style: style, availableWidth: 0) {
            let box = resolveBoxModel(style: style, availableWidth: 0)
            let edge = box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight
            return clampIntrinsicContribution(style.boxSizing == .borderBox ? w : w + edge,
                                              style: style, edge: edge)
        }

        let box = resolveBoxModel(style: style, availableWidth: 0)
        let edge = box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight

        // Form controls: intrinsic width with min/max-width, whatever DOM children they hold.
        if let control = formControlUsedContentWidth(node, style: style, box: box, availableWidth: 0) {
            return control + edge
        }

        // Replaced content: its intrinsic width (CSS 2.1 §10.3.2's 300 px when
        // there is none at all).
        if let tag = node.tagName, Self.replacedElements.contains(tag),
           node.flatTreeChildren.isEmpty || (tag == "textarea" && !Self.textareaChildrenLegacy) {   // text = default value
            if let wAttr = node.attributes["width"], let w = Double(wAttr) { return CGFloat(w) + edge }
            if let control = controlIntrinsicContentWidth(node, style: style, box: box) { return control + edge }
            if let stamped = replacedStampedIntrinsicSize(node) { return stamped.width + edge }
            if let ratio = replacedIntrinsicRatio(node, style: style), ratio > 0,
               let h = resolveHeightAgainstCB(style: style) {
                return h * ratio + edge
            }
            return 300 + edge
        }
        if node.tagName == "svg" {
            let svgW = node.attributes["width"].flatMap { Double($0) }.map { CGFloat($0) } ?? 300
            return svgW + edge
        }

        let isFlex = style.display == .flex || style.display == .inlineFlex
        let isFlexRow = isFlex && (style.flexDirection == .row || style.flexDirection == .rowReverse)

        func excluded(_ child: HNode, _ cs: ResolvedStyle) -> Bool {
            if cs.display == .none || cs.position == .absolute || cs.position == .fixed { return true }
            if child.nodeType == .comment { return true }
            if let t = child.tagName, Self.skipTags.contains(t) { return true }
            return false
        }

        var content: CGFloat = 0

        if isFlexRow {
            // A row flex container's max-content size is the sum of its items'
            // outer max-content contributions plus the gaps (CSS Flexbox §9.9.1).
            let gap = style.columnGap ?? style.gap
            var count = 0
            for child in orderedFlexChildren(of: node, styleMap: styleMap, reversed: false) {
                let cs = styleMap[child.id]?.style ?? ResolvedStyle()
                if excluded(child, cs) { continue }
                if child.nodeType == .text, let t = child.textContent, isHTMLWhitespaceOnly(t) { continue }
                content += measureMaxContentWidth(child, style: cs, depth: depth + 1)
                    + cs.margin.left + cs.margin.right + (count > 0 ? gap : 0)
                count += 1
            }
        } else if isFlex {
            for child in orderedFlexChildren(of: node, styleMap: styleMap, reversed: false) {
                let cs = styleMap[child.id]?.style ?? ResolvedStyle()
                if excluded(child, cs) { continue }
                let w = measureMaxContentWidth(child, style: cs, depth: depth + 1)
                    + cs.margin.left + cs.margin.right
                if w > content { content = w }
            }
        } else if style.display == .grid || style.display == .inlineGrid {
            // Grid 2 §5.2 / §12: the column tracks sized under a max-content constraint, plus the gaps
            // (`gridIntrinsicContentWidth`, Layout/CSSGridItems.swift).
            content = gridIntrinsicContentWidth(node, style: style, depth: depth, maxContent: true)
        } else {
            // Block Text 3 §7.1: the first formatted line carries `text-indent` in the intrinsic width too (WebKit's
            // `computeInlinePreferredLogicalWidths`); a percentage resolves against the zero base like every intrinsic
            // percentage.
            var firstFormattedLine = true
            // CSS 2.2 §9.5 / WebKit `computeBlockPreferredLogicalWidths`: consecutive floats sit side by side, so their
            // widths add up until an in-flow box (or a `clear` on that side) ends the row.
            var floatLeftRow: CGFloat = 0
            var floatRightRow: CGFloat = 0
            let groups = groupChildren(PseudoElementStore.shared.flowChildren(of: node), styleMap: styleMap)
            // A container whose in-flow children are all inline-level is one inline formatting context: its floats sit
            // on the line with the inline content, so their widths add to that line's (WebKit
            // `computeInlinePreferredLogicalWidths`: a float adds its max width to `inlineMax`; a float clearing the
            // previous float's side ends the line). a search site's results header: an abspos box holding an
            // inline-block and a `float: right` button shrank to the inline-block alone and pushed the button onto a
            // second line.
            let inlineFormattingContext = !Self.floatIntrinsicLegacy && groups.contains { g in
                if case .inlineRun = g.group { return true }
                return false
            } && !groups.contains { g in
                guard case .block(let child) = g.group else { return false }
                let cs = styleMap[child.id]?.style ?? ResolvedStyle()
                return !excluded(child, cs) && !cs.isFloatingBox
            }
            if inlineFormattingContext {
                var line: CGFloat = 0
                var prevFloat: CSSFloat? = nil
                for group in groups {
                    switch group.group {
                    case .block(let child):
                        let cs = styleMap[child.id]?.style ?? ResolvedStyle()
                        if excluded(child, cs) { continue }
                        if let prev = prevFloat,
                           (prev == .left && (cs.clear == .left || cs.clear == .both))
                            || (prev == .right && (cs.clear == .right || cs.clear == .both)) {
                            content = max(content, line)
                            line = 0
                        }
                        prevFloat = cs.cssFloat
                        line += measureMaxContentWidth(child, style: cs, depth: depth + 1)
                            + cs.margin.left + cs.margin.right
                    case .inlineRun(let allNodes):
                        let nodes = allNodes.filter { n in
                            guard n.nodeType == .element else { return true }
                            let ns = styleMap[n.id]?.style ?? ResolvedStyle()
                            return ns.display != .none && ns.position != .absolute && ns.position != .fixed
                        }
                        if nodes.isEmpty || isWhitespaceOnlyInlineRun(nodes) { continue }
                        line += indentedMaxContentWidthOfInlineRun(
                            nodes, indent: style.textIndent, hanging: style.textIndentHanging,
                            eachLine: style.textIndentEachLine, firstFormattedLine: firstFormattedLine, depth: depth)
                        firstFormattedLine = false
                    }
                }
                content = max(content, line)
            }
            for group in (inlineFormattingContext ? [] : groups) {
                switch group.group {
                case .block(let child):
                    let cs = styleMap[child.id]?.style ?? ResolvedStyle()
                    if excluded(child, cs) { continue }
                    let w = measureMaxContentWidth(child, style: cs, depth: depth + 1)
                        + cs.margin.left + cs.margin.right
                    if cs.isFloatingBox {
                        if cs.clear == .left || cs.clear == .both {
                            content = max(content, floatLeftRow + floatRightRow)
                            floatLeftRow = 0
                        }
                        if cs.clear == .right || cs.clear == .both {
                            content = max(content, floatLeftRow + floatRightRow)
                            floatRightRow = 0
                        }
                        if cs.cssFloat == .right { floatRightRow += w } else { floatLeftRow += w }
                        continue
                    }
                    content = max(content, floatLeftRow + floatRightRow)
                    floatLeftRow = 0
                    floatRightRow = 0
                    if w > content { content = w }
                    firstFormattedLine = false
                case .inlineRun(let allNodes):
                    // Out-of-flow boxes take no part in the inline formatting
                    // context (CSS 2.1 §9.3.1).
                    let nodes = allNodes.filter { n in
                        guard n.nodeType == .element else { return true }
                        let ns = styleMap[n.id]?.style ?? ResolvedStyle()
                        return ns.display != .none && ns.position != .absolute && ns.position != .fixed
                    }
                    if nodes.isEmpty || isWhitespaceOnlyInlineRun(nodes) { continue }
                    // Per paragraph, `hanging`/`each-line` included (pure-text path parity).
                    let w = indentedMaxContentWidthOfInlineRun(
                        nodes, indent: style.textIndent, hanging: style.textIndentHanging,
                        eachLine: style.textIndentEachLine, firstFormattedLine: firstFormattedLine, depth: depth)
                    firstFormattedLine = false
                    content = max(content, floatLeftRow + floatRightRow)
                    floatLeftRow = 0
                    floatRightRow = 0
                    if w > content { content = w }
                }
            }
            content = max(content, floatLeftRow + floatRightRow)
        }

        return ignoringSpecifiedWidth ? content + edge
            : clampIntrinsicContribution(content + edge, style: style, edge: edge)
    }

    /// True for the inline-level boxes that are laid out as one unbreakable
    /// atom on a line, so their max-content contribution is measured as a box
    /// rather than collected into the run's attributed string.
    func isAtomicInlineForMeasurement(_ node: HNode, style: ResolvedStyle) -> Bool {
        switch style.display {
        case .inlineBlock, .inlineFlex, .inlineGrid, .inlineTable: return true
        default: break
        }
        if let tag = node.tagName, Self.replacedElements.contains(tag) { return true }
        return false
    }

    /// The width an inline run occupies on a single infinitely wide line:
    /// text measured unwrapped, atomic inlines contributing their own
    /// max-content box, laid side by side.
    nonisolated static let maxContentAtomicSpaceLegacy =
        ProcessInfo.processInfo.environment["HYDRADOM_MAXCONTENT_ATOMIC_SPACE_LEGACY"] == "1"

    func maxContentWidthOfInlineRun(_ nodes: [HNode], depth: Int) -> CGFloat {
        var total: CGFloat = 0
        // Collapsible whitespace at the end of the run hangs (CSS Text §4.1.3),
        // but whitespace *between* two pieces of the run counts — so the last
        // measured segment's trailing space is held back and only added when
        // something else follows it.
        var heldTrailingWhitespace: CGFloat = 0
        var pending: [HNode] = []
        // CSS Text §4.1.1: a space between a piece of text and an atomic inline is not at a line edge, so it counts (a
        // third-party widget's `Privacy<span> - </span>Terms` links between inline-blocks measured 5 px short and
        // wrapped). A/B `HYDRADOM_MAXCONTENT_ATOMIC_SPACE_LEGACY=1`.
        let spacesNextToAtomics = !Self.maxContentAtomicSpaceLegacy
        var afterAtomic = false
        func flush() {
            guard !pending.isEmpty else { return }
            let attr = NSMutableAttributedString()
            collectAttributedTextForMaxContent(nodes: pending, into: attr, afterAtomic: spacesNextToAtomics && afterAtomic,
                                               keepTrailingSpace: spacesNextToAtomics)
            if attr.length > 0 {
                // Unrounded: this is an *intrinsic* width (CSS Sizing 3 §4.1).
                let measured = textMeasurer.maxContentWidth(attributed: attr)
                total += heldTrailingWhitespace + measured.width
                heldTrailingWhitespace = measured.trailingWhitespace
            }
            pending.removeAll(keepingCapacity: true)
        }
        for n in nodes {
            if n.nodeType == .element {
                let ns = styleMap[n.id]?.style ?? ResolvedStyle()
                if isAtomicInlineForMeasurement(n, style: ns) {
                    flush()
                    total += heldTrailingWhitespace
                    heldTrailingWhitespace = 0
                    total += measureMaxContentWidth(n, style: ns, depth: depth + 1)
                        + ns.margin.left + ns.margin.right
                    afterAtomic = true
                    continue
                }
            }
            pending.append(n)
        }
        flush()
        return total
    }

    // MARK: - Width-Dependent Used Values

    /// Resolve every used value that needs the containing block's **width**:
    ///
    ///  * percentage `margin` and `padding` — CSS 2.2 §8.3/§8.4 resolve *all
    ///    four* sides against the containing block's width, so `padding: 10% 5%`
    ///    in a 200 px parent is `20px 10px`, not `10px 5px`;
    ///  * the CSS Sizing 3 §5.1 intrinsic keywords (`min-content`,
    ///    `max-content`, `fit-content`, `fit-content(<length-percentage>)`) on
    ///    `width` / `min-width` / `max-width`.
    ///
    /// The result is written back into the *boxed* style (which lives only for
    /// this layout pass) so every later reader — margin collapsing, flex and
    /// grid item sizing, the renderer's box model — sees a plain length.
    /// Idempotent: it always recomputes from the stored percentage/keyword, so
    /// calling it again with a different containing width just re-resolves.
    func resolveWidthDependentValues(_ node: HNode, containingWidth: CGFloat, depth: Int,
                                     claim: Bool = true) {
        guard hasWidthDependentValues, let boxed = styleMap[node.id] else { return }
        // First caller wins: a container resolves its children against its own
        // content width — the real containing block — before it lays them out,
        // and that beats the `availableWidth` the box is later laid out with
        // (for a flex or grid item those are two different numbers).
        if claim {
            guard widthDependentResolved.insert(node.id).inserted else { return }
            memoNoteClaim(node.id)
        } else if widthDependentResolved.contains(node.id) {
            return
        }
        let base = max(0, containingWidth)

        let pp = boxed.style.paddingPercent
        if !pp.isEmpty {
            // A plain percentage or a `calc()` that still holds one (Values 4 §10.1).
            let r = pp.resolved(against: base)
            if let v = r.top { boxed.style.padding.top = max(0, v) }
            if let v = r.right { boxed.style.padding.right = max(0, v) }
            if let v = r.bottom { boxed.style.padding.bottom = max(0, v) }
            if let v = r.left { boxed.style.padding.left = max(0, v) }
        }
        let mp = boxed.style.marginPercent
        if !mp.isEmpty {
            let r = mp.resolved(against: base)
            if let v = r.top { boxed.style.margin.top = v }
            if let v = r.right { boxed.style.margin.right = v }
            if let v = r.bottom { boxed.style.margin.bottom = v }
            if let v = r.left { boxed.style.margin.left = v }
        }

        if boxed.style.widthSizing != nil || boxed.style.minWidthSizing != nil
            || boxed.style.maxWidthSizing != nil {
            resolveIntrinsicSizing(node, boxed: boxed, containingWidth: base, depth: depth)
        }
    }

    /// The same for a list of children, before the parent reads their margins
    /// (margin collapsing and flex/grid item sizing both do).
    func resolveWidthDependentValues(ofChildren children: [HNode],
                                     containingWidth: CGFloat, depth: Int) {
        guard hasWidthDependentValues else { return }
        for child in children where child.nodeType == .element {
            // An absolutely/fixed positioned child's containing block is not this parent: `placeAbsoluteChildren`
            // resolves it against the positioned ancestor's padding box (CSS 2.2 §10.1.4 / §8.3).
            if let pos = styleMap[child.id]?.style.position, pos == .absolute || pos == .fixed {
                continue
            }
            resolveWidthDependentValues(child, containingWidth: containingWidth, depth: depth)
            preresolveCollapseChain(child, containingWidth: containingWidth, depth: depth)
        }
    }

    /// Margin collapsing looks *through* a child into its first and last in-flow
    /// descendants (§8.3.1) long before those descendants are laid out, so a
    /// percentage margin down that chain has to be a number by then too.
    /// Resolve it against the child's own content width — without claiming it,
    /// so the descendant's real parent still refines it when it lays out.
    ///
    /// Iterative (search results page stack overflow, 2026-09-28): it used to recurse once per level on top of the
    /// layout recursion (67 KB per level in Debug) and visited an only child twice (`[first, last]` with first ===
    /// last), 2^n times down a chain of n only children. The walk is the same pre-order — a box before its edges, first
    /// edge before last — with each node visited once per call.
    private func preresolveCollapseChain(_ node: HNode, containingWidth: CGFloat, depth: Int) {
        guard hasPercentEdges else { return }
        // (box, its containing width, depth, resolve it first?) — the root was
        // resolved by the caller. Last edge pushed before first: popped after.
        var pending: [(node: HNode, width: CGFloat, depth: Int, resolve: Bool)] =
            [(node, containingWidth, depth, false)]
        while let item = pending.popLast() {
            if item.resolve {
                resolveWidthDependentValues(item.node, containingWidth: item.width, depth: item.depth,
                                            claim: false)
            }
            guard item.depth < maxDepth,
                  let edges = collapseChainEdges(of: item.node, containingWidth: item.width) else { continue }
            if edges.last != edges.first {
                pending.append((edges.last, edges.contentWidth, item.depth + 1, true))
            }
            pending.append((edges.first, edges.contentWidth, item.depth + 1, true))
        }
    }

    /// One step of `preresolveCollapseChain`: a block box's content width and
    /// its first and last in-flow element children, or nil when it is not a
    /// block box or has none. Out of line: it materialises the style.
    @inline(never)
    private func collapseChainEdges(of node: HNode, containingWidth: CGFloat)
        -> (first: HNode, last: HNode, contentWidth: CGFloat)? {
        let style = styleMap[node.id]?.style ?? ResolvedStyle()
        guard style.display == .block || style.display == .listItem else { return nil }
        var first: HNode?
        var last: HNode?
        for child in node.flatTreeChildren where child.nodeType == .element {
            let cb = styleMap[child.id]
            if cb?.style.display == CSSDisplay.none || cb?.style.position == .absolute
                || cb?.style.position == .fixed {
                continue
            }
            if first == nil { first = child }
            last = child
        }
        guard let first, let last else { return nil }
        let contentWidth = resolveBoxModel(style: style, availableWidth: containingWidth).contentWidth
        return (first, last, contentWidth)
    }

    /// CSS Sizing 3 §4-5. `min-content` / `max-content` come straight from the
    /// intrinsic measurements; `fit-content` is
    /// `min(max(min-content, stretch-fit available), max-content)`.
    private func resolveIntrinsicSizing(_ node: HNode, boxed: BoxedStyle,
                                        containingWidth: CGFloat, depth: Int) {
        let style = boxed.style
        let box = resolveBoxModel(style: style, availableWidth: containingWidth)
        // `measureMin/MaxContentWidth` return *outer* (border-box) widths.
        let edge = box.paddingLeft + box.paddingRight + box.borderLeft + box.borderRight

        var minCache: CGFloat?
        var maxCache: CGFloat?
        func minContent() -> CGFloat {
            if minCache == nil {
                minCache = max(0, measureMinContentWidth(node, style: style, depth: depth,
                                                         ignoringSpecifiedWidth: true) - edge)
            }
            return minCache!
        }
        func maxContent() -> CGFloat {
            if maxCache == nil {
                maxCache = max(0, measureMaxContentWidth(node, style: style, depth: depth,
                                                         ignoringSpecifiedWidth: true) - edge)
            }
            return maxCache!
        }

        // The stretch-fit size: what `width: auto` would have produced.
        let available = max(0, containingWidth - box.marginLeft - box.marginRight - edge)

        func used(_ sizing: CSSIntrinsicSize) -> CGFloat {
            switch sizing {
            case .minContent:
                return minContent()
            case .maxContent:
                return maxContent()
            case .fitContent:
                return Swift.min(Swift.max(minContent(), available), maxContent())
            }
        }
        // Store it the way `box-sizing` will take it back out.
        func specified(_ contentWidth: CGFloat) -> CGFloat {
            style.boxSizing == .borderBox ? contentWidth + edge : contentWidth
        }

        if let sizing = style.widthSizing { boxed.style.width = specified(used(sizing)) }
        if let sizing = style.minWidthSizing { boxed.style.minWidth = specified(used(sizing)) }
        if let sizing = style.maxWidthSizing { boxed.style.maxWidth = specified(used(sizing)) }
    }

    // MARK: - Box Model Resolution

    struct BoxModel {
        var marginTop: CGFloat
        var marginRight: CGFloat
        var marginBottom: CGFloat
        var marginLeft: CGFloat
        var borderTop: CGFloat
        var borderRight: CGFloat
        var borderBottom: CGFloat
        var borderLeft: CGFloat
        var paddingTop: CGFloat
        var paddingRight: CGFloat
        var paddingBottom: CGFloat
        var paddingLeft: CGFloat
        var contentWidth: CGFloat
        /// True when `width` (or its percentage / `calc()` form) was declared.
        /// CSS 2.1 §10.3.3: a declared width is *not* clamped by the containing
        /// block — it overflows. Only `max-width` clamps it.
        var hasDeclaredWidth: Bool = false
        /// Used `min-width` in content-box terms. It is a floor on the used
        /// width even when the box is wider than its containing block, so the
        /// shrink-to-fit clamp below must not cut through it (CSSLayoutTest 366).
        var minContentWidth: CGFloat = 0
    }

    /// Resolve box model from a BoxedStyle reference, reading individual fields
    /// to avoid materializing the full 1712-byte ResolvedStyle on the stack.
    func resolveBoxModel(boxed: BoxedStyle?, availableWidth: CGFloat) -> BoxModel {
        guard let s = boxed?.style else {
            return resolveBoxModel(style: ResolvedStyle(), availableWidth: availableWidth)
        }

        // Percentage margins/paddings are already used values here:
        // `resolveWidthDependentValues` resolved them against the containing
        // block's *width* (§8.3/§8.4) — which is not always the `availableWidth`
        // a box is laid out with (a flex item's is its own main size).
        let marginTop = s.margin.top
        let marginRight = s.margin.right
        let marginBottom = s.margin.bottom
        let marginLeft = s.margin.left

        let borderTop = s.border.topWidth ?? s.border.width
        let borderRight = s.border.rightWidth ?? s.border.width
        let borderBottom = s.border.bottomWidth ?? s.border.width
        let borderLeft = s.border.leftWidth ?? s.border.width

        let paddingTop = s.padding.top
        let paddingRight = s.padding.right
        let paddingBottom = s.padding.bottom
        let paddingLeft = s.padding.left

        let horizontalEdge = borderLeft + paddingLeft + paddingRight + borderRight

        // Resolve width
        let resolvedExplicitWidth: CGFloat?
        if let pct = s.widthPercent {
            resolvedExplicitWidth = availableWidth * pct
        } else if let expr = s.widthCalcExpr {
            resolvedExplicitWidth = valueParser.evaluateCalcWithPercentage(expr, percentageBase: availableWidth)
        } else {
            resolvedExplicitWidth = s.width
        }

        var contentWidth: CGFloat
        if let w = resolvedExplicitWidth {
            if s.boxSizing == .borderBox {
                contentWidth = max(0, w - horizontalEdge)
            } else {
                contentWidth = w
            }
        } else {
            contentWidth = max(0, availableWidth - marginLeft - marginRight - horizontalEdge)
        }

        // Apply min/max width (inline resolveMinWidth/resolveMaxWidth to avoid passing ResolvedStyle)
        var minW: CGFloat
        if let pct = s.minWidthPercent { minW = availableWidth * pct }
        else if let expr = s.minWidthCalcExpr { minW = valueParser.evaluateCalcWithPercentage(expr, percentageBase: availableWidth) ?? 0 }
        else { minW = s.minWidth ?? 0 }
        var maxW: CGFloat
        if let pct = s.maxWidthPercent { maxW = availableWidth * pct }
        else if let expr = s.maxWidthCalcExpr { maxW = valueParser.evaluateCalcWithPercentage(expr, percentageBase: availableWidth) ?? CGFloat.greatestFiniteMagnitude }
        else { maxW = s.maxWidth ?? CGFloat.greatestFiniteMagnitude }
        if s.boxSizing == .borderBox {
            if minW > 0 { minW = max(0, minW - horizontalEdge) }
            if maxW < CGFloat.greatestFiniteMagnitude { maxW = max(0, maxW - horizontalEdge) }
        }
        contentWidth = clampDimension(contentWidth, min: minW, max: maxW)

        return BoxModel(
            marginTop: marginTop, marginRight: marginRight,
            marginBottom: marginBottom, marginLeft: marginLeft,
            borderTop: borderTop, borderRight: borderRight,
            borderBottom: borderBottom, borderLeft: borderLeft,
            paddingTop: paddingTop, paddingRight: paddingRight,
            paddingBottom: paddingBottom, paddingLeft: paddingLeft,
            contentWidth: contentWidth,
            hasDeclaredWidth: resolvedExplicitWidth != nil,
            minContentWidth: minW
        )
    }

    /// Resolve the box model (margin, border, padding, content width) for a style.
    func resolveBoxModel(style: ResolvedStyle, availableWidth: CGFloat) -> BoxModel {
        // Percentage margins/paddings are used values by now — see the boxed
        // overload above.
        let marginTop = style.margin.top
        let marginRight = style.margin.right
        let marginBottom = style.margin.bottom
        let marginLeft = style.margin.left

        let borderTop = style.border.topWidth ?? style.border.width
        let borderRight = style.border.rightWidth ?? style.border.width
        let borderBottom = style.border.bottomWidth ?? style.border.width
        let borderLeft = style.border.leftWidth ?? style.border.width

        let paddingTop = style.padding.top
        let paddingRight = style.padding.right
        let paddingBottom = style.padding.bottom
        let paddingLeft = style.padding.left

        // Resolve width
        let horizontalEdge = borderLeft + paddingLeft + paddingRight + borderRight
        let resolvedExplicitWidth = resolveWidth(style: style, availableWidth: availableWidth)

        var contentWidth: CGFloat
        if let w = resolvedExplicitWidth {
            if style.boxSizing == .borderBox {
                contentWidth = max(0, w - horizontalEdge)
            } else {
                contentWidth = w
            }
        } else {
            contentWidth = max(0, availableWidth - marginLeft - marginRight - horizontalEdge)
        }

        // Apply min/max width (convert from border-box to content-box when needed)
        var minW = resolveMinWidth(style: style, availableWidth: availableWidth)
        var maxW = resolveMaxWidth(style: style, availableWidth: availableWidth)
        if style.boxSizing == .borderBox {
            if minW > 0 { minW = max(0, minW - horizontalEdge) }
            if maxW < CGFloat.greatestFiniteMagnitude { maxW = max(0, maxW - horizontalEdge) }
        }
        contentWidth = clampDimension(contentWidth, min: minW, max: maxW)

        return BoxModel(
            marginTop: marginTop, marginRight: marginRight,
            marginBottom: marginBottom, marginLeft: marginLeft,
            borderTop: borderTop, borderRight: borderRight,
            borderBottom: borderBottom, borderLeft: borderLeft,
            paddingTop: paddingTop, paddingRight: paddingRight,
            paddingBottom: paddingBottom, paddingLeft: paddingLeft,
            contentWidth: contentWidth,
            hasDeclaredWidth: resolvedExplicitWidth != nil,
            minContentWidth: minW
        )
    }

    // MARK: - Dimension Resolution

    func resolveWidth(style: ResolvedStyle, availableWidth: CGFloat) -> CGFloat? {
        if let pct = style.widthPercent {
            return availableWidth * pct
        }
        if let expr = style.widthCalcExpr {
            return valueParser.evaluateCalcWithPercentage(expr, percentageBase: availableWidth)
        }
        return style.width
    }

    func resolveHeight(style: ResolvedStyle, availableHeight: CGFloat) -> CGFloat? {
        if let pct = style.heightPercent {
            return availableHeight * pct
        }
        if let expr = style.heightCalcExpr {
            return valueParser.evaluateCalcWithPercentage(expr, percentageBase: availableHeight)
        }
        return style.height
    }

    func resolveMinWidth(style: ResolvedStyle, availableWidth: CGFloat) -> CGFloat {
        if let pct = style.minWidthPercent { return availableWidth * pct }
        if let expr = style.minWidthCalcExpr {
            return valueParser.evaluateCalcWithPercentage(expr, percentageBase: availableWidth) ?? 0
        }
        return style.minWidth ?? 0
    }

    func resolveMaxWidth(style: ResolvedStyle, availableWidth: CGFloat) -> CGFloat {
        if let pct = style.maxWidthPercent { return availableWidth * pct }
        if let expr = style.maxWidthCalcExpr {
            return valueParser.evaluateCalcWithPercentage(expr, percentageBase: availableWidth) ?? CGFloat.greatestFiniteMagnitude
        }
        return style.maxWidth ?? CGFloat.greatestFiniteMagnitude
    }

    func resolveMinHeight(style: ResolvedStyle, availableHeight: CGFloat) -> CGFloat {
        if let pct = style.minHeightPercent { return availableHeight * pct }
        if let expr = style.minHeightCalcExpr {
            return valueParser.evaluateCalcWithPercentage(expr, percentageBase: availableHeight) ?? 0
        }
        return style.minHeight ?? 0
    }

    func resolveMaxHeight(style: ResolvedStyle, availableHeight: CGFloat) -> CGFloat {
        if let pct = style.maxHeightPercent { return availableHeight * pct }
        if let expr = style.maxHeightCalcExpr {
            return valueParser.evaluateCalcWithPercentage(expr, percentageBase: availableHeight) ?? CGFloat.greatestFiniteMagnitude
        }
        return style.maxHeight ?? CGFloat.greatestFiniteMagnitude
    }

    /// CSS spec: when max < min, max-width wins over min-width.
    /// Apply max first, then min — so `min(max(value, minVal), maxVal)`.
    func clampDimension(_ value: CGFloat, min minVal: CGFloat, max maxVal: CGFloat) -> CGFloat {
        if maxVal < minVal {
            // CSS 2.1 §10.4 (and §10.7 for heights): when `max-width` is smaller
            // than `min-width`, **min-width wins** — the algorithm applies the
            // max clamp first and the min clamp second, so the min is the last
            // word. The old comment said the opposite and returned `maxVal`;
            // CSSLayoutTest 24 (`width:200; min-width:150; max-width:100`)
            // measured 100 against WebKit's 150.
            return minVal
        }
        return Swift.max(minVal, Swift.min(value, maxVal))
    }

    // MARK: - Grid Helpers

    func resolveGridColumns(_ tracks: [CSSGridTrack], containerWidth: CGFloat, gap: CGFloat) -> [CGFloat] {
        guard !tracks.isEmpty else { return [containerWidth] }

        let totalGaps = gap * CGFloat(tracks.count - 1)
        let availableForTracks = max(0, containerWidth - totalGaps)

        // First pass: resolve fixed tracks, count auto and fractional tracks
        var resolved = [CGFloat?](repeating: nil, count: tracks.count)
        // CSS Grid §12.7: a `minmax(min, Nfr)` track's `min` is a **floor on the
        // resulting fr size**, not space reserved off the top. Reserving it made
        // `minmax(10px, 1fr) 1fr` in 32.1 px come out 21.1 / 11.1 instead of
        // WebKit's 16 / 16 (case 67).
        var frFloor = [CGFloat?](repeating: nil, count: tracks.count)
        var totalFr: CGFloat = 0
        var usedWidth: CGFloat = 0
        var autoCount = 0

        for (i, track) in tracks.enumerated() {
            switch track {
            case .fixed(let px):
                resolved[i] = px
                usedWidth += px
            case .fractional(let fr):
                totalFr += fr
            case .auto, .contentSized:
                autoCount += 1
            case .minmax(let minPx, let maxTrack):
                // Min is a fixed floor (CGFloat px value), max determines growth
                switch maxTrack {
                case .fixed(let maxPx):
                    // Both min and max are fixed — use max as the resolved size (clamped >= min)
                    let size = Swift.max(minPx, maxPx)
                    resolved[i] = size
                    usedWidth += size
                case .fractional(let fr):
                    frFloor[i] = minPx   // floor on the fr result (§12.7)
                    totalFr += fr
                case .auto:
                    frFloor[i] = minPx   // floor on the fr result (§12.7)
                    totalFr += 1  // auto max grows like 1fr
                }
            }
        }

        // Second pass: auto tracks get equal share of remaining space FIRST,
        // but only when there are fr tracks. When all tracks are auto, they
        // split evenly (same as before). Per CSS spec, auto tracks size to
        // content then remaining goes to fr — without content measurement,
        // we approximate auto as a fair equal share.
        let remainingAfterFixed = max(0, availableForTracks - usedWidth)

        // Identify which tracks need fr distribution (fr tracks + minmax tracks with fr/auto max)
        let needsFr: (CSSGridTrack) -> Bool = { track in
            switch track {
            case .fractional: return true
            case .minmax(_, let maxTrack):
                if case .fixed = maxTrack { return false } // fixed max = already resolved
                return true
            default: return false
            }
        }
        let frWeight: (CSSGridTrack) -> CGFloat = { track in
            switch track {
            case .fractional(let f): return f
            case .minmax(_, let maxTrack):
                if case .fractional(let f) = maxTrack { return f }
                return 1
            default: return 1
            }
        }

        if totalFr > 0 && autoCount > 0 {
            // When mixing auto + fr: auto tracks get an equal baseline share,
            // then fr tracks divide the rest
            let autoShare = remainingAfterFixed / CGFloat(autoCount + Int(totalFr))
            var autoUsed: CGFloat = 0
            for (i, track) in tracks.enumerated() {
                switch track {
                case .auto, .contentSized where resolved[i] == nil:
                    if resolved[i] == nil {
                        resolved[i] = autoShare
                        autoUsed += autoShare
                    }
                default: break
                }
            }
            let remainingForFr = max(0, remainingAfterFixed - autoUsed)
            for (i, track) in tracks.enumerated() {
                if needsFr(track) {
                    let fr = frWeight(track)
                    let frShare = totalFr > 0 ? remainingForFr * (fr / totalFr) : 0
                    if case .minmax = track {
                        resolved[i] = Swift.max(frFloor[i] ?? 0, frShare)
                    } else {
                        resolved[i] = frShare
                    }
                }
            }
        } else {
            // All auto or all fr — distribute remaining evenly by weight
            let effectiveTotalFr = totalFr > 0 ? totalFr : CGFloat(autoCount)
            for (i, track) in tracks.enumerated() {
                if resolved[i] == nil || needsFr(track) {
                    let fr = frWeight(track)
                    let frShare = effectiveTotalFr > 0 ? remainingAfterFixed * (fr / effectiveTotalFr) : 0
                    if case .minmax = track {
                        resolved[i] = Swift.max(frFloor[i] ?? 0, frShare)
                    } else if resolved[i] == nil {
                        resolved[i] = frShare
                    }
                }
            }
        }

        return resolved.map { $0 ?? 0 }
    }

    func gridColumnSpan(_ style: ResolvedStyle) -> Int {
        guard let placement = style.gridColumn else { return 1 }
        if let span = placement.span { return max(1, span) }
        return 1
    }
}

// MARK: - Trailing static position record (perf fix: incremental layout fallbacks)

extension CSSLayoutEngine {
    /// `layoutBlockContainer`, after its child loop: where the cursor stands
    /// (from the content-box top). An out-of-flow box appended after the
    /// container's in-flow content gets `(content x, content top + this)` as its
    /// static position (a `.block` group) — the incremental relayout places a
    /// newly inserted one from it instead of laying the document out again.
    /// Out of line: the caller is on the recursion path.
    @inline(never)
    func noteTrailingStaticCursor(_ node: HNode, cursorY: CGFloat) {
        guard node.nodeType == .element else { return }
        trailingStaticCursors[node.id] = cursorY
    }

    @inline(never)
    func dropTrailingStaticCursor(_ node: HNode) {
        trailingStaticCursors.removeValue(forKey: node.id)
    }
}
