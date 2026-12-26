import Foundation
import CoreGraphics
#if canImport(Metal)

/// The retired HydraDOM v1 GPU-*layout* spike (Metal compute shaders that guessed
/// 20 px per child, never functional) — removed 2026-09-30 by HydraDOM v2 phase 1.
///
/// `renderengine.swift` still drives the old engine through this API when the
/// "HydraDOM" toggle is on (`syncHydraState`, the refresh's GPU-layout branch, the
/// perf overlay). This stub keeps that call surface and is never `isReady`, so the
/// CSS layout engine's rects are always the ones published: HydraDOM v2 is a
/// read-only *paint* consumer of that layout (`HydraDisplayListBuilder`), never a
/// layout engine. Do not grow this type; delete it together with its call sites
/// when `renderengine.swift` is next edited for HydraDOM.
@MainActor
final class HydraEngine {
    struct SlotCounts {
        let activeCount = 0
        let capacity = 0
    }

    /// The v1 inline-style fast path (direct GPU slot writes). Inert.
    final class InlineStyleFastPath {
        var onLayoutRectsUpdated: (([UUID: CGRect]) -> Void)?
        var viewport = CSSViewport(width: 1024, height: 768)
        func applyInlineStyleChange(nodeID: UUID, property: String, value: String) {}
    }

    let allocator = SlotCounts()
    private(set) var fastPath: InlineStyleFastPath?
    /// Never ready: the GPU layout path is gone.
    let isReady = false
    let isSlotsInitialized = false

    init?() {}

    func setup() {}

    func initializeSlots(root: HNode, styleMap: [UUID: ResolvedStyle], viewport: CSSViewport) {}

    func applyMutations(mutatedNodeIDs: Set<UUID>, document: HNode, styleMap: [UUID: ResolvedStyle]) {}

    func recomputeLayout(viewport: CSSViewport) -> [UUID: CGRect]? { nil }

    func teardown() {}
}

#endif
