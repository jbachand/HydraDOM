import Foundation
import CoreGraphics

// MARK: - Container size queries against the query container
//
// CSS Containment 3 §2–§6. sweep2 (9b45c26) evaluated every `@container` size query against the viewport
// (`CSSParser.containerQueryAsViewportQuery`): exact for `min-width` misses and `max-width` hits on a phone, wrong for a
// narrow container (a card column, a sidebar) in a wider viewport. Now:
//
// - The parser keeps that viewport query and tags it with the container part (`CSSMediaQuery.container`: the optional
//   `<container-name>` and which axes the condition reads). The viewport answer is the fallback, used until a layout
//   measured the page's containers (and by every pipeline that keeps no `ContainerQueryTable`, e.g. the browser app's
//   model: unchanged there).
// - `container-type` / `container-name` / `container` are in `ResolvedStyle` (`containerType`, `containerNames`).
// - The cascade (`StyleResolver.containerQueriesMatch`) finds, for a rule inside `@container`, the nearest flat-tree
//   ancestor in the resolver's `ContainerQueryTable` whose names include the query's name and whose type allows the
//   queried axes (`size` for a height query), and evaluates the condition against that container's content box. No such
//   container: the query is unknown, so the rule does not apply (§2.2). The `cq*` units resolve the same way
//   (`CSSValueParser.containerSize`; per axis, no eligible container = the small viewport, §6.1).
// - The page (stream pages: `HydraStreamContainerQueries`) measures every container after layout
//   (`ContainerQueryTable.measure`); a container that appeared, went away or changed content size restyles its subtree
//   and the page lays out again (at most a few rounds, the last answer kept).
//
// Not done: `style()` / `scroll-state()` queries (still unconditional), size containment of the container's own
// intrinsic size (`container-type: inline-size` on a shrink-to-fit box should size it as if empty), `cq*` units inside
// values the layout resolves later (`calc(% + cqw)` keeps the viewport answer).
// `HYDRADOM_CONTAINER_QUERY_SIZE_LEGACY=1` = the viewport shortcut only; `HYDRADOM_CONTAINER_QUERY_DEBUG=1` logs.

/// The container part of an `@container` prelude (the size condition itself is the `CSSMediaQuery` it rides on).
nonisolated public struct CSSContainerCondition: Sendable {
    /// `<container-name>`; nil = any query container.
    public let name: String?
    /// The condition reads the inline / block axis (`width` / `inline-size` / `aspect-ratio` / `orientation`, …).
    public let readsWidth: Bool
    public let readsHeight: Bool

    public init(name: String?, readsWidth: Bool, readsHeight: Bool) {
        self.name = name
        self.readsWidth = readsWidth
        self.readsHeight = readsHeight
    }

    /// `HYDRADOM_CONTAINER_QUERY_SIZE_LEGACY=1`: no container part (the viewport shortcut of 9b45c26 only).
    public static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_CONTAINER_QUERY_SIZE_LEGACY"] == "1"
    public static let debug = ProcessInfo.processInfo.environment["HYDRADOM_CONTAINER_QUERY_DEBUG"] == "1"

    /// The condition (already stripped of its name, logical features mapped) → which axes it reads.
    static func axes(of condition: String) -> (width: Bool, height: Bool) {
        let l = condition.lowercased()
        let both = l.contains("aspect-ratio") || l.contains("orientation")
        return (both || l.contains("width"), both || l.contains("height"))
    }
}

/// One query container as the last layout left it.
nonisolated public struct ContainerQueryEntry: Sendable, Equatable {
    /// `container-name` (empty: unnamed, matches only name-less queries).
    public var names: [String]
    /// 1 = `inline-size`, 2 = `size`.
    public var type: UInt8
    /// Content-box size in CSS px.
    public var width: Double
    public var height: Double
}

/// The page's query containers, measured after its last layout (by container element id).
nonisolated public struct ContainerQueryTable: Sendable {
    public var entries: [UUID: ContainerQueryEntry] = [:]
    /// A layout has measured the page: from now on a query with no eligible container is unknown (false), not the
    /// viewport answer.
    public var measured = false

    public init() {}

    /// The nearest flat-tree ancestor of `node` (itself excluded) that can answer `condition`.
    func container(for node: HNode, condition: CSSContainerCondition) -> ContainerQueryEntry? {
        var a = node.flatTreeParent
        var hops = 0
        while let n = a, hops < 4096 {
            hops += 1
            if let e = entries[n.id], condition.name.map({ e.names.contains($0) }) ?? true,
               !condition.readsHeight || e.type == 2 {
                return e
            }
            a = n.flatTreeParent
        }
        return nil
    }

    /// The nearest container's size per axis for `cq*` units (nil per axis: none, the small viewport answers).
    func unitSize(for node: HNode) -> (width: Double?, height: Double?) {
        var w: Double?, h: Double?
        var a = node.flatTreeParent
        var hops = 0
        while let n = a, hops < 4096, w == nil || h == nil {
            hops += 1
            if let e = entries[n.id] {
                if w == nil { w = e.width }
                if h == nil, e.type == 2 { h = e.height }
            }
            a = n.flatTreeParent
        }
        return (w, h)
    }

    /// Evaluates one tagged query for `node`.
    func matches(_ query: CSSMediaQuery, condition: CSSContainerCondition, node: HNode, viewport: CSSViewport) -> Bool {
        guard measured else { return query.matches(viewport) }
        guard let e = container(for: node, condition: condition) else { return false }
        if condition.readsHeight, e.type != 2 { return false }
        let box = CSSViewport(width: e.width, height: e.height, colorScheme: viewport.colorScheme,
                              prefersReducedMotion: viewport.prefersReducedMotion,
                              devicePixelRatio: viewport.devicePixelRatio)
        return query.matches(box)
    }

    /// The containers among `candidates` measured on `rects` (border boxes) with `styles`. Returns the new table and
    /// the ids whose entry appeared, went away or changed (their subtrees must be restyled).
    public func measure(candidates: [UUID: HNode], styles: [UUID: ResolvedStyle], rects: [UUID: CGRect])
        -> (table: ContainerQueryTable, changed: [UUID: HNode]) {
        var next = ContainerQueryTable()
        next.measured = true
        var changed: [UUID: HNode] = [:]
        for (id, node) in candidates {
            guard let s = styles[id], s.containerType != 0, s.display != .none, let r = rects[id] else {
                if entries[id] != nil { changed[id] = node }
                continue
            }
            let parentWidth = node.parent.flatMap { rects[$0.id]?.width } ?? r.width
            func pad(_ v: CGFloat, _ pct: CGFloat?) -> CGFloat { pct.map { $0 * parentWidth } ?? v }
            let p = s.padding, pp = s.paddingPercent, b = s.border
            let w = r.width - pad(p.left, pp.left) - pad(p.right, pp.right) - (b.leftWidth ?? b.width) - (b.rightWidth ?? b.width)
            let h = r.height - pad(p.top, pp.top) - pad(p.bottom, pp.bottom) - (b.topWidth ?? b.width) - (b.bottomWidth ?? b.width)
            let e = ContainerQueryEntry(names: s.containerNames, type: s.containerType,
                                        width: Double(max(0, w)), height: Double(max(0, h)))
            next.entries[id] = e
            if entries[id] != e { changed[id] = node }
        }
        for id in entries.keys where next.entries[id] == nil && changed[id] == nil {
            if let node = candidates[id] { changed[id] = node }
        }
        return (next, changed)
    }
}

/// Container elements the cascade saw (so a page measures them without walking its tree). Thread-safe: the cascade
/// may run on the page thread while a reader prunes.
nonisolated public final class ContainerQuerySink: @unchecked Sendable {
    private let lock = NSLock()
    private var nodes: [UUID: HNode] = [:]
    /// A rule inside `@container` was evaluated before the page was measured (the viewport answer stood in).
    private var fallbackUsed = false

    public init() {}

    func note(_ node: HNode) {
        lock.lock(); nodes[node.id] = node; lock.unlock()
    }

    func noteFallback() {
        lock.lock(); fallbackUsed = true; lock.unlock()
    }

    public var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return nodes.isEmpty }

    public func snapshot() -> [UUID: HNode] { lock.lock(); defer { lock.unlock() }; return nodes }

    /// Whether the viewport fallback was used since the last call (cleared).
    public func takeFallbackUsed() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let f = fallbackUsed
        fallbackUsed = false
        return f
    }

    /// Drops ids that no longer have a style (removed elements).
    public func prune(keeping styles: [UUID: ResolvedStyle]) {
        lock.lock(); defer { lock.unlock() }
        nodes = nodes.filter { styles[$0.key] != nil }
    }
}
