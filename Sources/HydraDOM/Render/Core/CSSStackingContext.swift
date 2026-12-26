import UIKit

/// CSS 2.1 Appendix E — painting order.
///
/// The renderer produces one `UIView` per element and adds it to its parent's
/// view, so the natural paint order is plain tree order (with absolutely
/// positioned children pushed last). That is only correct while nothing on the
/// page uses `z-index`, floats or positioning in an interesting way. Appendix E
/// says the order inside a *stacking context* is
///
///   1. the background and borders of the element forming the context
///   2. child stacking contexts with negative z-index (most negative first)
///   3. in-flow, non-inline-level, non-positioned descendants
///   4. non-positioned floats
///   5. in-flow, inline-level, non-positioned descendants
///   6. positioned descendants with `z-index: auto | 0`, and stacking contexts
///      with `z-index: 0`
///   7. child stacking contexts with a positive z-index
///
/// and — crucially — that an element with a `z-index` inside a `z-index: auto` parent participates in the *nearest
/// ancestor stacking context*, not in its parent's box. a product site's hero depends on exactly that:
/// `.tile-copy-wrapper` has `z-index: 2` inside a `z-index: auto` wrapper and has to paint above the later sibling
/// `.tile-image-wrapper`.
///
/// `StackingOrderResolver` computes a global paint index per element; the
/// renderer then enforces it by re-ordering (and where the tree makes it
/// necessary, re-parenting) views inside each stacking context. Because the
/// order is expressed as sibling order — not `zPosition` — UIKit hit-testing,
/// which walks subviews back-to-front, automatically matches the paint order.
enum CSSStackingContext {

    /// `HYDRADOM_STACK_LEGACY_CHILDREN=1`: the paint-order walks see `node.children` only (generated boxes never
    /// participate), for an A/B of the fix.
    static let legacyChildren = ProcessInfo.processInfo.environment["HYDRADOM_STACK_LEGACY_CHILDREN"] == "1"

    /// The box children the paint-order walks visit: `node.children` with the `::marker`/`::before`/`::after` boxes
    /// spliced in (`PseudoElementStore.flowChildren`). Those synthetic `-rn-pseudo` nodes are never in `node.children`,
    /// so a walk over `children` alone never hoists a z-indexed / positioned / floated generated box into its Appendix
    /// E layer.
    static func boxChildren(of node: HNode) -> [HNode] {
        legacyChildren ? node.flatTreeChildren : PseudoElementStore.shared.flowChildren(of: node)
    }

    /// Does this box establish a stacking context? `isFlexOrGridItem`: its box parent is a flex or grid container.
    static func createsStackingContext(style: ResolvedStyle, isRoot: Bool,
                                       isFlexOrGridItem: Bool = false) -> Bool {
        if isRoot { return true }
        // position:fixed and position:sticky always create one.
        if style.position == .fixed || style.position == .sticky { return true }
        // Positioned (or a flex/grid item) + z-index other than auto.
        if style.zIndex != nil && (style.position != .static || isFlexOrGridItem) { return true }
        if style.opacity < 1.0 { return true }
        // "not `none`" — an identity `translate(0)` / `brightness(1)` still makes a stacking context.
        if style.hasTransform { return true }
        if style.hasFilter { return true }
        if !style.backdropFilter.isIdentity { return true }
        if style.mixBlendMode != nil { return true }
        if style.isolationIsolate { return true }
        if style.willChangeStackingContext { return true }
        if style.clipPath != nil { return true }
        if style.maskImage != nil { return true }
        // Containment 2 §3.2/§3.4.
        if style.containsLayoutOrPaint { return true }
        return false
    }
}

/// Computes Appendix E paint order for a DOM subtree.
///
/// Two kinds of *paint group* get their own ordered list:
///  * a real **stacking context**, and
///  * a positioned box with `z-index: auto`, which browsers paint atomically —
///    its ordinary descendants travel with it, while any descendant that itself
///    establishes a stacking context escapes to the nearest ancestor context.
struct StackingOrderResolver {

    /// `HYDRADOM_FLEX_ITEM_PAINT_LEGACY=1`: flex/grid items are bucketed by their
    /// specified `display` again (block-level ones under inline-level ones; A/B).
    static let flexItemPaintLegacy = ProcessInfo.processInfo.environment["HYDRADOM_FLEX_ITEM_PAINT_LEGACY"] == "1"

    /// `paintIndex[nodeID]` — lower paints first (further back). Only element
    /// boxes that generate a box get an entry.
    private(set) var paintIndex: [UUID: Int] = [:]
    /// The paint group each box participates in.
    private(set) var contextOf: [UUID: UUID] = [:]
    /// Every element that establishes a real stacking context.
    private(set) var contextRoots: Set<UUID> = []
    /// Participants of each paint group, in paint order.
    private(set) var participants: [UUID: [HNode]] = [:]
    /// True when any group's paint order differs from plain tree order.
    private(set) var needsReorder: Bool = false

    private let styleMap: BoxedStyleMap
    /// Document (pre-)order of every element — the tree order Appendix E sorts
    /// each layer by. (A counter bumped while walking went wrong as soon as a
    /// nested group was collected after its parent's later siblings.)
    private var treeOrder: [UUID: Int] = [:]

    private struct Entry {
        let node: HNode
        let bucket: Int
        let z: Int
        let seq: Int
        /// The box has its own ordered list (stacking context or positioned atom).
        let hasOwnList: Bool
    }

    /// Unsorted entry lists, keyed by paint group. Filled by one full recursion,
    /// then sorted — a stacking context can receive escaped descendants from an
    /// atom that is only visited later, so nothing can be sorted while walking.
    private var raw: [UUID: [Entry]] = [:]
    private var groupChildren: [UUID: [(node: HNode, isContext: Bool)]] = [:]

    init(root: HNode, styleMap: BoxedStyleMap) {
        self.styleMap = styleMap
        var order = 0
        var stack: [HNode] = [root]
        while let cur = stack.popLast() {
            treeOrder[cur.id] = order
            order += 1
            for child in Self.paintOrderChildren(of: cur, styleMap: styleMap).reversed()
                where child.nodeType == .element { stack.append(child) }
        }
        contextRoots.insert(root.id)
        raw[root.id] = []
        collect(group: root.id, realContext: root.id, node: root)

        var ordered: [UUID: [Entry]] = [:]
        for (key, entries) in raw {
            let sorted = entries.sorted { a, b in
                if a.bucket != b.bucket { return a.bucket < b.bucket }
                if a.z != b.z { return a.z < b.z }
                return a.seq < b.seq
            }
            if !needsReorder, sorted.map(\.seq) != entries.map(\.seq) { needsReorder = true }
            ordered[key] = sorted
            participants[key] = sorted.map(\.node)
        }

        // Pre-order over the groups that have their own list, with an explicit stack (main-thread stack fix, this runs
        // on the main thread).
        var index = 0
        paintIndex[root.id] = index
        index += 1
        var pending: [(entries: [Entry], next: Int)] = [(ordered[root.id] ?? [], 0)]
        while !pending.isEmpty {
            let top = pending.count - 1
            guard pending[top].next < pending[top].entries.count else { pending.removeLast(); continue }
            let e = pending[top].entries[pending[top].next]
            pending[top].next += 1
            paintIndex[e.node.id] = index
            index += 1
            if e.hasOwnList, let entries = ordered[e.node.id] { pending.append((entries, 0)) }
        }
    }

    /// the children of a flex or grid container in **order-modified document order** — Flexbox 1 §5.4 / Grid 2 §9.4:
    /// its items paint in that order (CSS 2.2 Appendix E with `order`), so the preorder index the layers are sorted by
    /// must follow it. Stable: equal `order` keeps document order.
    ///
    /// The children are the *box* children (`boxChildren`) — `::marker`/`::before` first, `::after` last (Generated
    /// Content §2) — not `node.children`, which never holds the synthetic `-rn-pseudo` nodes. Without them a generated
    /// box had no tree order and was never collected, so a positioned / z-indexed `::before` was never hoisted into its
    /// stacking context's layer.
    private static func paintOrderChildren(of node: HNode, styleMap: BoxedStyleMap) -> [HNode] {
        let children = CSSStackingContext.boxChildren(of: node)
        guard let display = styleMap[node.id]?.style.display,
              display == .flex || display == .inlineFlex || display == .grid || display == .inlineGrid,
              children.contains(where: { (styleMap[$0.id]?.style.order ?? 0) != 0 }) else {
            return children
        }
        return children.enumerated().sorted { a, b in
            let oa = styleMap[a.element.id]?.style.order ?? 0
            let ob = styleMap[b.element.id]?.style.order ?? 0
            return oa != ob ? oa < ob : a.offset < b.offset
        }.map(\.element)
    }

    /// Walks `node`'s descendants, assigning each box to `group` (or, for boxes
    /// that establish a stacking context, to `realContext`), and recursing into
    /// nested paint groups.
    ///
    /// Appendix E layer 6 is *one* tree-order list per stacking context — every positioned `z-index: auto` descendant
    /// and every `z-index: 0` stacking context, however deep. A positioned `auto` box paints only its non-positioned
    /// content atomically ("any positioned descendants … should be considered part of the parent stacking context"), so
    /// its positioned descendants go to `realContext` too, not to its own list; a `z-index: 0` box is then painted
    /// between them in tree order instead of after the whole `auto` box.
    private mutating func collect(group: UUID, realContext: UUID, node: HNode) {
        // Main-thread stack fix: this runs on the main thread (1 MB on the iPhone) and was a recursion per box level
        // (`walk`, 16.8 KB per level in the Release device build) and per nested paint group. Both are explicit stacks
        // now, in the same order: a group's nested groups are collected right after it, depth first.
        var pending: [(group: UUID, realContext: UUID, node: HNode)] = [(group, realContext, node)]
        while let job = pending.popLast() {
            let nested = collectGroup(group: job.group, realContext: job.realContext, node: job.node)
            for item in nested.reversed() {
                pending.append((item.node.id, item.realContext, item.node))
            }
        }
    }

    /// One box level still being walked by `collectGroup`: its box children and
    /// the `display` of the box parent they sit in (`display: contents` passes
    /// its own parent's through).
    private struct WalkFrame {
        let children: [HNode]
        var next: Int
        let boxParentDisplay: CSSDisplay?
    }

    /// Walks `node`'s descendants in tree order, assigning each box to `group`
    /// (or, for boxes that establish a stacking context, to `realContext`), and
    /// returns the nested paint groups it met, in order.
    @inline(never)
    private mutating func collectGroup(group: UUID, realContext: UUID,
                                       node: HNode) -> [(node: HNode, realContext: UUID)] {
        var nested: [(node: HNode, realContext: UUID)] = []
        // Box children, generated boxes included (see `paintOrderChildren`);
        // the layers are sorted by `treeOrder`, so plain flow order will do.
        var frames = [WalkFrame(children: CSSStackingContext.boxChildren(of: node), next: 0,
                                boxParentDisplay: styleMap[node.id]?.style.display)]
        while !frames.isEmpty {
            let top = frames.count - 1
            guard frames[top].next < frames[top].children.count else { frames.removeLast(); continue }
            let child = frames[top].children[frames[top].next]
            frames[top].next += 1
            guard child.nodeType == .element else { continue }
            let parentDisplay = frames[top].boxParentDisplay
            guard let boxed = styleMap[child.id] else {
                frames.append(WalkFrame(children: CSSStackingContext.boxChildren(of: child), next: 0,
                                        boxParentDisplay: parentDisplay))
                continue
            }
            let style = boxed.style
            if style.display == .none { continue }
            if style.display == .contents {
                frames.append(WalkFrame(children: CSSStackingContext.boxChildren(of: child), next: 0,
                                        boxParentDisplay: parentDisplay))
                continue
            }

            let seq = treeOrder[child.id] ?? Int.max
            let positioned = style.position != .static
            let isFlexOrGridItem = parentDisplay == .flex || parentDisplay == .inlineFlex
                || parentDisplay == .grid || parentDisplay == .inlineGrid
            if CSSStackingContext.createsStackingContext(style: style, isRoot: false,
                                                         isFlexOrGridItem: isFlexOrGridItem) {
                let z = style.zIndex ?? 0
                let bucket = z < 0 ? 2 : (z > 0 ? 7 : 6)
                raw[realContext, default: []].append(
                    Entry(node: child, bucket: bucket, z: z, seq: seq, hasOwnList: true))
                contextOf[child.id] = realContext
                contextRoots.insert(child.id)
                raw[child.id] = []
                nested.append((child, child.id))
                continue
            }

            let bucket: Int
            if positioned {
                bucket = 6
            } else if isFlexOrGridItem && !Self.flexItemPaintLegacy {
                // Flexbox 1 §5.4 / Grid 2 §9.4: items paint like inline blocks, in order-modified document order,
                // whatever their specified `display` (they are blockified). Bucketing them by it painted a `display:
                // flex` <button> item under its `inline` siblings and reordered the item views (a search site's search
                // row).
                bucket = 5
            } else if style.cssFloat != .none {
                bucket = 4
            } else if style.display == .inline || style.display == .inlineBlock
                        || style.display == .inlineFlex || style.display == .inlineGrid {
                bucket = 5
            } else {
                bucket = 3
            }
            let target = positioned ? realContext : group
            contextOf[child.id] = target
            raw[target, default: []].append(
                Entry(node: child, bucket: bucket, z: 0, seq: seq, hasOwnList: positioned))
            if positioned {
                raw[child.id] = []
                nested.append((child, realContext))
            } else {
                frames.append(WalkFrame(children: CSSStackingContext.boxChildren(of: child), next: 0,
                                        boxParentDisplay: style.display))
            }
        }
        return nested
    }
}
