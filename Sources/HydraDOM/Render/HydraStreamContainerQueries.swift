#if canImport(UIKit) && !os(watchOS)
import Foundation
import CoreGraphics
import QuartzCore

// MARK: - Container queries on stream pages
//
// The layout-time half of `Style/CSSContainerQueries.swift`: after a stream page's layout, measure the query containers
// the cascade saw, and when one appeared, went away or changed content size, restyle its subtree against the new size
// and lay the page out again (bounded rounds; the last answer stands). The first measurement of a page whose cascade
// already used the viewport fallback for some `@container` rule restyles the page in full once (cheap: the first render
// of a stream page holds the start of the document).
// `HYDRADOM_CONTAINER_QUERY_SIZE_LEGACY=1` = off (the viewport shortcut of 9b45c26); `HYDRADOM_CONTAINER_QUERY_DEBUG=1` logs
// `[CSSContainerQuery] settle …`.

nonisolated enum HydraStreamContainerQueries {
    static let maxRounds = 3

    /// The resolver a pipeline uses, given the page's container state (a new resolver per sheet change keeps it).
    static func adopt(_ resolver: inout StyleResolver?, table: ContainerQueryTable, sink: ContainerQuerySink) {
        guard !CSSContainerCondition.legacy else { return }
        resolver?.containerQueries = table
        resolver?.containerSink = sink
    }

    /// Settles container queries after a layout. Returns the layout to keep when anything was restyled (nil: `layout`
    /// stands). `relayout` lays the page out in full on the given styles.
    static func settle(document: HNode, styles: inout [UUID: ResolvedStyle], resolver: inout StyleResolver?,
                       table: inout ContainerQueryTable, sink: ContainerQuerySink,
                       layout: CSSLayoutEngine.LayoutResult,
                       relayout: ([UUID: ResolvedStyle]) -> CSSLayoutEngine.LayoutResult) -> CSSLayoutEngine.LayoutResult? {
        guard !CSSContainerCondition.legacy, var r = resolver else { return nil }
        var current = layout
        var redone = false
        var round = 0
        while round < maxRounds {
            let wasMeasured = table.measured
            let fallback = sink.takeFallbackUsed()
            if sink.isEmpty && table.entries.isEmpty && !(fallback && !wasMeasured) {
                table.measured = true
                break
            }
            sink.prune(keeping: styles)
            let (next, changed) = table.measure(candidates: sink.snapshot(), styles: styles, rects: current.rects)
            table = next
            r.containerQueries = next
            let full = fallback && !wasMeasured
            guard full || !changed.isEmpty else { break }
            let t0 = CACurrentMediaTime()
            if full {
                styles = r.resolveAll(root: document)
            } else {
                r.forceSubtreeRoots = Set(changed.keys)
                r.resolveIncremental(root: document, styleMap: &styles, affectedNodeIDs: Set(changed.keys),
                                     affectedNodes: changed, edit: nil)
                r.forceSubtreeRoots = []
            }
            let t1 = CACurrentMediaTime()
            current = relayout(styles)
            redone = true
            round += 1
            if CSSContainerCondition.debug {
                let sample = next.entries.prefix(4).map { "\($0.value.names.joined(separator: ","))=\(Int($0.value.width))x\(Int($0.value.height))" }
                print(String(format: "[CSSContainerQuery] settle round %d %@ containers=%d changed=%d restyle=%.1f ms layout=%.1f ms %@",
                             round, full ? "full" : "subtrees", next.entries.count, changed.count, (t1 - t0) * 1000,
                             (CACurrentMediaTime() - t1) * 1000, sample.joined(separator: " ")))
            }
        }
        r.containerQueries = table
        resolver = r
        return redone ? current : nil
    }
}
#endif
