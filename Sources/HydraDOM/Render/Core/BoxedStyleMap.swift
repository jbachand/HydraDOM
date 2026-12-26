#if canImport(UIKit)
import Foundation

// MARK: - BoxedStyleMap (perf fix: flush cost)
//
// The layout engine and the renderer read styles through `BoxedStyle`
// references (an 8-byte lookup instead of a ~1.7 KB `ResolvedStyle` copy).
// They used to box the *whole* style map up front — `styleMap.mapValues
// { BoxedStyle($0) }` in `CSSLayoutEngine.beginLayoutPass` and in every renderer
// patch — which for an incremental forced flush that relays out one box was
// ~95 % of the layout phase (~420 struct copies + allocations, and as many
// deallocations when the pass ended).
//
// A `BoxedStyleMap` boxes an entry the first time it is read. Reads and writes
// behave exactly like the old per-pass `[UUID: BoxedStyle]`:
//  * the first read of an id boxes a fresh copy of `source[id]` (with the
//    layout's quirky-margin adjustment when asked), and every later read in the
//    same map returns that same box, so in-place writes to `box.style` (the
//    layout engine resolves percentages and intrinsic sizes into it) persist
//    for the rest of the pass;
//  * `map[id] = box` replaces the entry; `map[id] = nil` removes it (it is not
//    read back from `source`). Boxes are never shared between two maps built from a source, so a pass can mutate its
//    boxes without affecting the next pass (the layout engine does). The map is a class: engines of one incremental
//    relayout share one map (`IncrementalJob`), as they shared one boxed dictionary before. `nonisolated`: with the
//    default MainActor isolation both classes had an *isolated* deinit, so every map and box a background style /
//    layout / display-list pass released was destroyed later on the main thread (thousands of objects per pass).
nonisolated final class BoxedStyleMap: ExpressibleByDictionaryLiteral {
    /// The resolved styles boxed on demand. Never mutated (only released).
    private(set) var source: [UUID: ResolvedStyle]
    private var boxes: [UUID: BoxedStyle]
    /// HTML §15.3.9: the UA default margin flagged in `uaQuirkyMargins` is *used* as 0 by layout; the computed style
    /// keeps it.
    private let quirkyMarginsUsedAsZero: Bool

    /// Stored in `boxes` for an id known to have no style (absent from
    /// `source`, or removed), so a repeated miss is one lookup.
    private static let absent = BoxedStyle(ResolvedStyle())

    /// Boxes `source` lazily.
    init(lazy source: [UUID: ResolvedStyle], quirkyMarginsUsedAsZero: Bool = false) {
        self.source = source
        self.boxes = [:]
        self.quirkyMarginsUsedAsZero = quirkyMarginsUsedAsZero
    }

    /// Already boxed (the full layout pass boxes everything while it scans the
    /// styles for its fast-path flags).
    init(boxed: [UUID: BoxedStyle]) {
        self.source = [:]
        self.boxes = boxed
        self.quirkyMarginsUsedAsZero = false
    }

    convenience init(dictionaryLiteral elements: (UUID, BoxedStyle)...) {
        var boxed: [UUID: BoxedStyle] = [:]
        for (id, box) in elements { boxed[id] = box }
        self.init(boxed: boxed)
    }

    subscript(id: UUID) -> BoxedStyle? {
        get {
            if let box = boxes[id] { return box === Self.absent ? nil : box }
            return makeBox(id)
        }
        set {
            boxes[id] = newValue ?? Self.absent
        }
    }

    /// Drops the source and every box (the pass is over; see
    /// `IncrementalJob.releaseInputs`).
    func releaseStorage() {
        source = [:]
        boxes = [:]
    }

    /// Entries in the source (logs only).
    var count: Int { source.isEmpty ? boxes.count : source.count }

    /// Kept out of the subscript so the `ResolvedStyle` temporary lives in
    /// this frame only (Debug frames of the recursive layout functions that
    /// read the map stay flat).
    @inline(never)
    private func makeBox(_ id: UUID) -> BoxedStyle? {
        guard let style = source[id] else {
            boxes[id] = Self.absent
            return nil
        }
        let box = BoxedStyle(style)
        if quirkyMarginsUsedAsZero, box.style.uaQuirkyMargins != 0 {
            let q = box.style.uaQuirkyMargins
            if q & 1 != 0 {
                box.style.margin.top = 0; box.style.marginPercent.top = nil; box.style.marginPercent.topCalc = nil
            }
            if q & 2 != 0 {
                box.style.margin.bottom = 0; box.style.marginPercent.bottom = nil; box.style.marginPercent.bottomCalc = nil
            }
        }
        boxes[id] = box
        return box
    }
}
// MARK: - BoxedStyle (reference-type wrapper)

/// Class wrapper around `ResolvedStyle` so that dictionary lookups
/// (`styleMap[id]`) return an 8-byte reference instead of copying the
/// entire 104-property value type (~1-2 KB).  This eliminates the
/// per-lookup struct copy that was inflating recursive stack frames.
nonisolated final class BoxedStyle {
    var style: ResolvedStyle
    init(_ style: ResolvedStyle) { self.style = style }
}

// MARK: - Layout hints

/// Per-node layout facts the renderer needs on top of the plain rect map.
///
/// `CSSLayoutEngine.LayoutResult` produces all three; the app passes the result
/// straight through (`RendererLayoutHints(layoutResult)`).
struct RendererLayoutHints {
    /// Nodes laid out against the viewport (`position: fixed`). Their rects are
    /// viewport-relative, so the renderer pins them in a non-scrolling overlay.
    var fixedNodeIDs: Set<UUID> = []
    /// `position: sticky` boxes and the rect they may move within.
    var stickyConstraints: [UUID: LayoutStickyConstraint] = [:]
    /// One rect per line box for inline nodes that span several lines — an
    /// inline `<a>` broken over three lines needs three tap targets.
    var fragmentRects: [UUID: [CGRect]] = [:]
    /// One *border box* per line box for each inline element — where its
    /// background, border and padding actually paint. `fragmentRects` are line
    /// boxes (full line height); these are the box's own content area.
    var inlinePaintBoxes: [UUID: [CGRect]] = [:]
    /// The frame of the inline run a node belongs to, keyed by every top-level
    /// member of the run. `rects[id]` now carries each inline element's own box.
    var runFrames: [UUID: CGRect] = [:]
    /// Used borders inside a `border-collapse: collapse` table — each box keeps
    /// half of every collapsed border it touches, so the seam between two cells
    /// is painted once, by the two halves together (CSS 2.1 §17.6.2).
    var collapsedBorders: [UUID: CSSBorder] = [:]

    var isEmpty: Bool {
        fixedNodeIDs.isEmpty && stickyConstraints.isEmpty && fragmentRects.isEmpty
            && inlinePaintBoxes.isEmpty && runFrames.isEmpty && collapsedBorders.isEmpty
    }

    init() {}

    init(fixedNodeIDs: Set<UUID>,
         stickyConstraints: [UUID: LayoutStickyConstraint],
         fragmentRects: [UUID: [CGRect]],
         inlinePaintBoxes: [UUID: [CGRect]] = [:],
         runFrames: [UUID: CGRect] = [:],
         collapsedBorders: [UUID: CSSBorder] = [:]) {
        self.fixedNodeIDs = fixedNodeIDs
        self.stickyConstraints = stickyConstraints
        self.fragmentRects = fragmentRects
        self.inlinePaintBoxes = inlinePaintBoxes
        self.runFrames = runFrames
        self.collapsedBorders = collapsedBorders
    }

    init(_ result: CSSLayoutEngine.LayoutResult) {
        self.init(fixedNodeIDs: result.fixedNodeIDs,
                  stickyConstraints: result.stickyConstraints,
                  fragmentRects: result.fragmentRects,
                  inlinePaintBoxes: result.inlinePaintBoxes,
                  runFrames: result.runFrames,
                  collapsedBorders: result.collapsedBorders)
    }
}
#endif
