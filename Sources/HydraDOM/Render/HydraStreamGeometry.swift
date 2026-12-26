#if canImport(UIKit) && !os(watchOS)
import Foundation
import Just
import UIKit

// MARK: - Layout reads on URL stream pages (a browser app, 2026-12-25)
//
// 1. getBoundingClientRect / getClientRects: Just's live tree asks its `geometryProvider`, which `justSetDocumentURL`
//    installs only for the tree's *main* document (`tree.document`). A stream page's document is made by
//    `HNode.document()` (`JustLiveTree.createDocument`), which never becomes `tree.document` (only `parseDocument` /
//    `setDocument` do), so no provider was installed and every rect read was 0 x 0 at 0,0 (offset* worked: they
//    go through `elementMetric`). Now `justSetDocumentURL` installs the provider for any page document that brings a
//    layout reader, and `JustTreeGeometryOwner` remembers which document owns it, so closing another document of the
//    tree (an old page, a frame) does not clear it. (Not `JustLiveTree.setDocument`: that releases the previous
//    page's document while its renderer may still read it.) `HYDRADOM_STREAM_TREE_DOCUMENT_LEGACY=1` = old.
// 2. getComputedStyle(el).<property>: Just's `getComputedStyle` builds its declaration from the host's
//    `computedStyle(of:)` (`Hooks.computedDeclarations`), which only the browser's ScriptEngine installed, so every
//    property read "" on stream pages. Ported: `PageEngine.computedStyleEntry` / `computedStyleBoxContext` +
//    `ScriptEngine`'s `computedDeclarations` hook, over the published layout (`CSSOMViewGeometry.snapshot`).
//    `HYDRADOM_STREAM_COMPUTED_STYLE_LEGACY=1` = old (empty declarations). Debug: `HYDRADOM_VIEWPORT_DEBUG=1`.
enum HydraStreamGeometry {
    nonisolated static let computedStyleLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_COMPUTED_STYLE_LEGACY"] == "1"
        if on { print("[HydraStream] getComputedStyle declarations empty on stream pages (HYDRADOM_STREAM_COMPUTED_STYLE_LEGACY=1)") }
        return on
    }()

    /// Installs `computedDeclarations` (page thread; reads the published layout after a forced flush).
    nonisolated static func installComputedDeclarations(_ hooks: inout JustPageHost.Hooks, core: HydraScriptCore) {
        guard !computedStyleLegacy else { return }
        hooks.computedDeclarations = { [weak core] node, pseudo in
            guard let core else { return nil }
            core.prepareRead()
            // The serializer and the layout's used-value stores are main-actor code: read the published snapshot here
            // and serialise on main, as the browser's hook does (`mainSyncLive`).
            nonisolated(unsafe) let snapshot = JeffJSHostActor.assumeIsolated { core.geometry.snapshot }
            nonisolated(unsafe) let n = node
            let p = pseudo ?? ""
            let out: [(name: String, value: String)]? = HostHop.mainSync(core.abort, fallback: nil) {
                declarations(node: n, pseudo: p, snapshot: snapshot)
            }
            return out
        }
    }

    /// `ScriptEngine`'s `computedDeclarations` over `PageEngine.computedStyleEntry`.
    static func declarations(node: HNode, pseudo: String, snapshot: CSSOMViewGeometry.Snapshot) -> [(name: String, value: String)] {
        let p = pseudo.lowercased()
        var target = node
        if !p.isEmpty {
            let store = PseudoElementStore.shared
            let generated: HNode?
            if p == "::before" || p == ":before" { generated = store.boxes(of: node.id).before }
            else if p == "::after" || p == ":after" { generated = store.boxes(of: node.id).after }
            else if p == "::marker" { generated = store.marker(of: node.id)?.node }
            else { return [] }
            guard let generated else { return [("display", "inline"), ("content", "none")] }
            target = generated
        }
        guard let style = snapshot.styles[target.id] else { return [] }
        let values = ComputedStyleSerializer.values(for: style, box: boxContext(for: target, style: style, snapshot: snapshot))
        var out = ComputedStyleSerializer.properties.compactMap { name in values[name].map { (name: name, value: $0) } }
        if values["display"] == nil, let d = style.cssValue(for: "display") { out.append(("display", d)) }
        if let radius = values["border-radius"] { out.append(("border-radius", radius)) }
        for (name, value) in style.customProperties { out.append((name, value)) }
        if HydraStreamViewport.debug { print("[HydraViewport] getComputedStyle <\(target.tagName ?? "?")> \(out.count) declarations") }
        return out
    }

    /// `PageEngine.computedStyleBoxContext` over the published layout.
    private static func boxContext(for node: HNode, style: ResolvedStyle,
                                               snapshot: CSSOMViewGeometry.Snapshot) -> ComputedStyleSerializer.BoxContext {
        let rects = snapshot.rects, styles = snapshot.styles
        let viewportRect = CGRect(origin: .zero, size: snapshot.viewport)
        func borders(_ st: ResolvedStyle) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
            (st.border.topWidth ?? st.border.width, st.border.rightWidth ?? st.border.width,
             st.border.bottomWidth ?? st.border.width, st.border.leftWidth ?? st.border.width)
        }
        func paddingBox(_ r: CGRect, _ st: ResolvedStyle) -> CGRect {
            let b = borders(st)
            return CGRect(x: r.minX + b.3, y: r.minY + b.0, width: max(0, r.width - b.1 - b.3), height: max(0, r.height - b.0 - b.2))
        }
        func contentBox(_ r: CGRect, _ st: ResolvedStyle) -> CGRect {
            let pb = paddingBox(r, st)
            return CGRect(x: pb.minX + st.padding.left, y: pb.minY + st.padding.top,
                          width: max(0, pb.width - st.padding.left - st.padding.right),
                          height: max(0, pb.height - st.padding.top - st.padding.bottom))
        }
        var chain: [HNode] = []
        var cur = node.parent
        while let c = cur { chain.append(c); cur = c.parent }
        var containingBlock: CGRect? = nil
        var positionedBlock = viewportRect
        var heightIsAuto = false
        var availableHeight = viewportRect.height
        var fixedBlock: CGRect? = nil
        for a in chain.reversed() {
            guard let r = rects[a.id], let st = styles[a.id] else { continue }
            let content = contentBox(r, st)
            let enclosing = containingBlock
            containingBlock = content
            let auto = st.height == nil && st.heightPercent == nil && st.heightCalcExpr == nil
                && st.position != .absolute && st.position != .fixed
            let b = borders(st)
            let vertical = st.margin.top + st.margin.bottom + b.0 + b.2 + st.padding.top + st.padding.bottom
            if st.position != .static || st.establishesFixedContainingBlock {
                let pad = paddingBox(r, st)
                positionedBlock = (st.display == .inline && enclosing != nil)
                    ? CGRect(origin: pad.origin, size: enclosing!.size) : pad
            }
            availableHeight = auto ? max(0, availableHeight - vertical) : content.height
            heightIsAuto = auto
            if st.establishesFixedContainingBlock { fixedBlock = paddingBox(r, st) }
        }
        guard let rect = rects[node.id] else { return .none }
        return ComputedStyleSerializer.BoxContext(
            rect: rect, parentContentRect: containingBlock, tag: (node.tagName ?? "").lowercased(),
            positionedContainingBlock: style.position == .fixed ? (fixedBlock ?? viewportRect) : positionedBlock,
            containingBlockHeightIsAuto: heightIsAuto,
            availableContainingBlockHeight: availableHeight,
            stickyOffset: ComputedStyleSerializer.stickyLayoutOffsets[node.id] ?? .zero,
            flexItemMargins: FlexItemUsedMargins.margins(of: node.id),
            collapsedBorder: ComputedStyleSerializer.collapsedLayoutBorders[node.id],
            legendBlockExtra: FieldsetLegendArea.extra(of: node.id),
            gridTracks: GridUsedTracks.entry(of: node.id))
    }
}

/// Which document owns each Just tree's `geometryProvider` (any thread).
nonisolated enum JustTreeGeometryOwner {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_TREE_DOCUMENT_LEGACY"] == "1"
        if on { print("[HydraStream] only the tree's main document gets layout reads: stream getBoundingClientRect reads 0 (HYDRADOM_STREAM_TREE_DOCUMENT_LEGACY=1)") }
        return on
    }()
    private static let lock = NSLock()
    nonisolated(unsafe) private static var owners: [ObjectIdentifier: JustLiveID] = [:]

    static func claim(_ tree: JustLiveTree, _ document: JustLiveID) {
        lock.lock(); owners[ObjectIdentifier(tree)] = document; lock.unlock()
        if HydraStreamViewport.debug { print("[HydraViewport] layout reads owned by a page document") }
    }

    /// True when `document` may clear the provider: it owns it, or nobody claimed it and it is the main document.
    static func release(_ tree: JustLiveTree, _ document: JustLiveID, isMain: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let key = ObjectIdentifier(tree)
        guard let owner = owners[key] else { return isMain }
        guard owner == document else { return false }
        owners[key] = nil
        return true
    }
}
#endif
