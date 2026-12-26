import Foundation

/// First-paint prefix (TTFB / first-paint work, 2026-10-16): the document's first paint styles, lays out and
/// paints the start of `<body>` only — what Safari shows when its parser first yields — and the pass right
/// after it does the whole document. Used by the phone model (`performFirstPaint`) and the watch's first pass.
///
/// The held-back part is the subtrees *after* the body's `limit`-th element (tree order): that element's following
/// siblings and those of each of its ancestors up to `<body>`. The cascade gives those roots `display: none` and does
/// not style their descendants (`StyleResolver.skipSubtreeRoots`), so layout and the display list skip them too. On a
/// reference site (20 000 elements) the first pass went from 1 020 ms to ~220 ms.
nonisolated enum FirstPaintPrefix {
    /// `HYDRADOM_FIRST_PAINT_PREFIX=<n>` (default 1 200; 0 = off) elements in the first pass.
    static let limit: Int = Int(ProcessInfo.processInfo.environment["HYDRADOM_FIRST_PAINT_PREFIX"] ?? "") ?? 1200
    /// Only bodies with at least this many elements (`HYDRADOM_FIRST_PAINT_PREFIX_MIN`, default 5 000), where the
    /// whole-document pass is long. On smaller pages whose first 1 200 elements are mostly a header (a retail site's
    /// mega-menu) the first frame showed only the header.
    static let minElements: Int = Int(ProcessInfo.processInfo.environment["HYDRADOM_FIRST_PAINT_PREFIX_MIN"] ?? "") ?? 5000

    /// The held-back subtree roots of `document`, or [] when the body is too small (or the prefix is off).
    static func roots(of document: HNode, limit: Int = FirstPaintPrefix.limit,
                      minElements: Int = FirstPaintPrefix.minElements) -> Set<UUID> {
        guard limit > 0,
              let html = document.children.first(where: { $0.nodeType == .element }),
              let body = html.children.first(where: { $0.tagName == "body" }) else { return [] }
        var count = 0
        var cut: HNode?
        var stack: [HNode] = [body]
        let enough = max(minElements, limit + 1)
        while let node = stack.popLast() {
            guard node.nodeType == .element else { continue }
            count += 1
            if count == limit { cut = node }
            if count >= enough { break }
            for child in node.children.reversed() where child.nodeType == .element { stack.append(child) }
        }
        guard count >= enough, var node = cut else { return [] }
        var roots = Set<UUID>()
        while let parent = node.parent {
            var after = false
            for sibling in parent.children {
                if sibling == node { after = true; continue }
                if after, sibling.nodeType == .element { roots.insert(sibling.id) }
            }
            if parent == body { break }
            node = parent
        }
        return roots
    }
}
