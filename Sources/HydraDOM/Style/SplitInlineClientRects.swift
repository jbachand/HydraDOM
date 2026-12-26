// SplitInlineClientRects.swift — process-wide store of split-inline client rects.
// Lives in Style/ (Foundation only) because JS/CSSOMViewGeometry reads it and the boot
// harness compiles JS/Network/DOM/CSS/Style without Layout/. Written by the IFC
// (Layout/CSSInlineFormatting.swift), read by CSSOMViewGeometry.

import Foundation
import CoreGraphics

/// The border boxes of every split inline box of the last layout, in order —
/// each part's fragments and the anonymous block around each of its blocks —
/// kept relative to the box's reported rect (its union), so moving the subtree
/// (`offsetSubtree`, the incremental relayout's merge) cannot stale them.
/// Read by `CSSOMViewGeometry` for `getClientRects()` (WebKit: 3 rects for
/// `<span>aa<div/>cc</span>`) and `offset*` (WebKit: the first part's box
/// only). An entry counts only while the box's rect still has the recorded
/// size. Same process-wide pattern as `FlexItemUsedMargins`.
nonisolated enum SplitInlineClientRects {
    /// perf sweep (PerfTrace summary): live entries.
    static var perfCount: Int { lock.lock(); defer { lock.unlock() }; return store.count }
    struct Entry {
        let size: CGSize
        let relativeRects: [CGRect]
        let firstPartCount: Int
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var store: [UUID: Entry] = [:]

    static func record(_ id: UUID, box: CGRect, rects: [CGRect], firstPartCount: Int) {
        let relative = rects.map { $0.offsetBy(dx: -box.minX, dy: -box.minY) }
        lock.lock()
        if store.count > 50_000 { store.removeAll(keepingCapacity: false) }
        store[id] = Entry(size: box.size, relativeRects: relative, firstPartCount: firstPartCount)
        lock.unlock()
    }

    /// The box's rects in the coordinates of `box` (its current reported
    /// rect) and how many belong to its first part; nil when it was not split
    /// by the layout that produced `box`.
    static func rects(of id: UUID, box: CGRect) -> (rects: [CGRect], firstPartCount: Int)? {
        lock.lock()
        let entry = store[id]
        lock.unlock()
        guard let entry, abs(entry.size.width - box.width) < 0.01,
              abs(entry.size.height - box.height) < 0.01 else { return nil }
        return (entry.relativeRects.map { $0.offsetBy(dx: box.minX, dy: box.minY) },
                min(entry.firstPartCount, entry.relativeRects.count))
    }
}
