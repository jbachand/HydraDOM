import CoreGraphics
import CoreText
import Foundation

// MARK: - Inline SVG content geometry
//
// An inline `<svg>` is a replaced box: CSS lays out the `<svg>` itself, never
// its SVG-namespace descendants. Their geometry is SVG's (SVG 2 §8.2 / §9, CSSOM
// View §6.1 "getBoundingClientRect" for an SVG element = the bounding box of its
// object bounding box — fill geometry, no stroke — mapped through its CTM to the
// page): the element's user-space bbox (SVG 2 §8.10 `getBBox()`), mapped
// through its own `transform`, every ancestor's up to the nearest viewport, the
// viewport's `viewBox`/`preserveAspectRatio` mapping, and the outer svg's
// content-box origin. This post-pass replaces the boxes the block/inline layout
// gave those elements (the svg's width x 0 at its origin) with that geometry:
// the layout rects are what the renderer, the element diff and the CSSOM View
// geometry snapshot read. It runs at the end of every full layout and in the
// incremental relayout's `finish()` (the geometry of an svg depends only on its
// own final box and its descendants' attributes, so it is recomputed for the
// whole document once, after every move).
//
// Non-rendered elements (a `display: none` subtree, `title`/`desc`/`metadata`,
// paint servers and their `stop`s, filters, `script`/`style`) get no box
// (WebKit: no renderer → `getBoundingClientRect()` is 0x0 at 0,0). The CSS
// `transform` *property* on SVG descendants is not applied here (only the
// `transform` attribute); an HTML subtree inside `<foreignObject>` keeps its CSS
// layout, moved to the foreignObject's position (not scaled by the viewBox).
extension CSSLayoutEngine {

    static let svgNamespaceURI = "http://www.w3.org/2000/svg"

    /// Elements that never render and have no box (SVG 2 §5.x/§13-15: paint
    /// servers, filter primitives, descriptive and animation elements).
    fileprivate static let svgNonRenderedTags: Set<String> = [
        "title", "desc", "metadata", "style", "script",
        "lineargradient", "radialgradient", "stop", "filter",
        "animate", "animatetransform", "animatemotion", "animatecolor", "set", "mpath", "discard",
        "fedistantlight", "fepointlight", "fespotlight", "fefunca", "fefuncb", "fefuncg", "fefuncr",
    ]

    /// Containers whose bbox is the union of their rendered children
    /// (SVG 2 §8.10: children mapped through their `transform`).
    fileprivate static let svgContainerTags: Set<String> = [
        "g", "a", "switch", "defs", "symbol", "clippath", "mask", "pattern", "marker",
    ]

    /// Applies SVG geometry to every inline `<svg>` under `root` (see above).
    /// `style` is the node's computed style when there is one.
    /// `documentRoot` (default `root`): where `<use href="#id">` targets are
    /// looked up when only part of the document is placed.
    static func placeSVGContent(
        root: HNode,
        documentRoot: HNode? = nil,
        style: @escaping (HNode) -> ResolvedStyle?,
        rects: inout [UUID: CGRect],
        fragmentRects: inout [UUID: [CGRect]],
        inlinePaintBoxes: inout [UUID: [CGRect]],
        runFrames: inout [UUID: CGRect]
    ) {
        // The dictionaries move into the placer (one owner, no copy on write)
        // and back out at the end.
        var placer = SVGContentPlacer(style: style, documentRoot: documentRoot ?? root, rects: rects, fragmentRects: fragmentRects,
                                      inlinePaintBoxes: inlinePaintBoxes, runFrames: runFrames)
        rects = [:]; fragmentRects = [:]; inlinePaintBoxes = [:]; runFrames = [:]
        var stack: [HNode] = [root]
        var visited = 0
        while let node = stack.popLast() {
            visited += 1
            if visited > 400_000 { break }
            if node.nodeType == .element, (node.tagName ?? "").lowercased() == "svg",
               let border = placer.rects[node.id] {
                // HTML inside <foreignObject> may hold its own inline svg.
                for fo in placer.place(svg: node, borderBox: border) { stack.append(contentsOf: fo.flatTreeChildren) }
                continue
            }
            for child in node.flatTreeChildren where child.nodeType == .element || child.nodeType == .document {
                stack.append(child)
            }
        }
        rects = placer.rects
        fragmentRects = placer.fragmentRects
        inlinePaintBoxes = placer.inlinePaintBoxes
        runFrames = placer.runFrames
    }

    /// True when `node` has an `<svg>` ancestor with no `<foreignObject>` in
    /// between: its box is SVG geometry, not CSS layout (so a change to its
    /// attributes must recompute the geometry pass).
    static func isInsideInlineSVG(_ node: HNode) -> Bool {
        var cur = node.parent
        while let p = cur, p.nodeType == .element {
            switch (p.tagName ?? "").lowercased() {
            case "svg": return true
            case "foreignobject": return false
            default: cur = p.parent
            }
        }
        return false
    }
}

/// One outer `<svg>`'s descendants (value type: the dictionaries are moved in
/// and out, so the walk does not copy them per element).
private struct SVGContentPlacer {
    let style: (HNode) -> ResolvedStyle?
    var rects: [UUID: CGRect]
    var fragmentRects: [UUID: [CGRect]]
    var inlinePaintBoxes: [UUID: [CGRect]]
    var runFrames: [UUID: CGRect]
    var foreignObjects: [HNode] = []
    let documentRoot: HNode
    /// id → element for `<use href="#id">` (the whole document, first in tree
    /// order; built on the first `<use>`).
    var idIndex: [String: HNode]?

    init(style: @escaping (HNode) -> ResolvedStyle?, documentRoot: HNode, rects: [UUID: CGRect],
         fragmentRects: [UUID: [CGRect]], inlinePaintBoxes: [UUID: [CGRect]], runFrames: [UUID: CGRect]) {
        self.style = style
        self.documentRoot = documentRoot
        self.rects = rects
        self.fragmentRects = fragmentRects
        self.inlinePaintBoxes = inlinePaintBoxes
        self.runFrames = runFrames
    }

    static func tag(_ n: HNode) -> String { (n.tagName ?? "").lowercased() }

    /// Returns the `<foreignObject>`s met (their HTML children are laid out by CSS).
    mutating func place(svg: HNode, borderBox: CGRect) -> [HNode] {
        foreignObjects = []
        if idIndex == nil, Self.containsUse(svg) { buildIDIndex() }
        let st = style(svg)
        let b = st?.border
        let p = st?.padding
        let left = (b.map { $0.leftWidth ?? $0.width } ?? 0) + (p?.left ?? 0)
        let top = (b.map { $0.topWidth ?? $0.width } ?? 0) + (p?.top ?? 0)
        let right = (b.map { $0.rightWidth ?? $0.width } ?? 0) + (p?.right ?? 0)
        let bottom = (b.map { $0.bottomWidth ?? $0.width } ?? 0) + (p?.bottom ?? 0)
        let content = CGRect(x: borderBox.minX + left, y: borderBox.minY + top,
                             width: max(0, borderBox.width - left - right),
                             height: max(0, borderBox.height - top - bottom))
        let (viewBoxMap, userViewport) = Self.viewportMapping(svg, viewport: content.size)
        let ctm = viewBoxMap.concatenating(CGAffineTransform(translationX: content.minX, y: content.minY))
        for child in svg.flatTreeChildren { placeTree(child, ctm: ctm, viewport: userViewport, hidden: false) }
        return foreignObjects
    }

    private static func containsUse(_ svg: HNode) -> Bool {
        var stack = [svg]
        while let x = stack.popLast() {
            if x.nodeType == .element, tag(x) == "use" { return true }
            stack.append(contentsOf: x.flatTreeChildren)
        }
        return false
    }

    private mutating func buildIDIndex() {
        var index: [String: HNode] = [:]
        var stack = [documentRoot]
        while let x = stack.popLast() {
            if x.nodeType == .element, let v = x.attributes["id"], !v.isEmpty, index[v] == nil { index[v] = x }
            stack.append(contentsOf: x.flatTreeChildren.reversed())
        }
        idIndex = index
    }

    private mutating func clearBox(_ n: HNode) {
        rects.removeValue(forKey: n.id)
        fragmentRects.removeValue(forKey: n.id)
        inlinePaintBoxes.removeValue(forKey: n.id)
        runFrames.removeValue(forKey: n.id)
    }

    private mutating func clearSubtree(_ n: HNode) {
        var stack = [n]
        while let x = stack.popLast() {
            clearBox(x)
            stack.append(contentsOf: x.flatTreeChildren)
        }
    }

    private func isHidden(_ n: HNode) -> Bool {
        if let s = style(n), s.display == .none { return true }
        if n.svgAttribute("display")?.trimmingCharacters(in: .whitespaces).lowercased() == "none" { return true }
        return Self.nonRendered(n)
    }

    private static func nonRendered(_ n: HNode) -> Bool {
        let t = tag(n)
        return t.hasPrefix("fe") || CSSLayoutEngine.svgNonRenderedTags.contains(t)
    }

    /// One element still to place: `ctm` maps its *parent* user space to page
    /// coordinates; `viewport` is the nearest viewport's size in user units.
    private struct PlaceItem {
        let node: HNode
        let ctm: CGAffineTransform
        let viewport: CGSize
    }

    /// Places `n` and its subtree. `ctm` maps `n`'s *parent* user space to page coordinates; `viewport` is the nearest
    /// viewport's size in user units (the percentage base). A pre-order walk over an explicit stack (nesting-depth cap
    /// fix, this also runs on the main thread for animated svgs, and the recursion cost 6.1 KB per nested element in
    /// the Release-simulator build); `placeStep` places one element.
    private mutating func placeTree(_ n: HNode, ctm: CGAffineTransform, viewport: CGSize, hidden: Bool) {
        if hidden {
            if n.nodeType == .element { clearSubtree(n) } else { clearBox(n) }
            return
        }
        var stack = [PlaceItem(node: n, ctm: ctm, viewport: viewport)]
        while let item = stack.popLast() {
            guard let inner = placeStep(item) else { continue }
            let children = item.node.flatTreeChildren
            var i = children.count
            while i > 0 {
                i -= 1
                stack.append(PlaceItem(node: children[i], ctm: inner.ctm, viewport: inner.viewport))
            }
        }
    }

    /// Places one element; returns the space its children are placed in (nil:
    /// the subtree is done — cleared, a foreignObject, or not an element).
    private mutating func placeStep(_ item: PlaceItem) -> (ctm: CGAffineTransform, viewport: CGSize)? {
        let n = item.node, ctm = item.ctm, viewport = item.viewport
        guard n.nodeType == .element else {
            // Text / whitespace inside SVG is not CSS inline content.
            clearBox(n)
            return nil
        }
        if isHidden(n) {
            clearSubtree(n)
            return nil
        }
        let t = Self.tag(n)
        let own = ctm.concatenatingLocal(transformOf(n))
        if t == "foreignobject" {
            let r = Self.lengthRect(n, viewport: viewport, fontSize: fontSize(n))
            let mapped = r.applying(own)
            let old = rects[n.id]
            rects[n.id] = mapped
            fragmentRects.removeValue(forKey: n.id)
            inlinePaintBoxes.removeValue(forKey: n.id)
            runFrames.removeValue(forKey: n.id)
            if let old {
                let dx = mapped.minX - old.minX, dy = mapped.minY - old.minY
                if dx != 0 || dy != 0 { for c in n.flatTreeChildren { shiftSubtree(c, dx: dx, dy: dy) } }
            }
            foreignObjects.append(n)
            return nil
        }
        if t == "svg" {
            // A nested viewport (SVG 2 §8.2): x/y/width/height in the parent's
            // user space, its viewBox mapping for the children.
            let r = Self.lengthRect(n, viewport: viewport, fontSize: fontSize(n), defaultSize: viewport)
            setBox(n, CGRect(origin: .zero, size: r.size), ctm: own.concatenatingLocal(
                CGAffineTransform(translationX: r.minX, y: r.minY)))
            let (map, userViewport) = Self.viewportMapping(n, viewport: r.size)
            let inner = own.concatenatingLocal(CGAffineTransform(translationX: r.minX, y: r.minY))
                .concatenatingLocal(map)
            return (inner, userViewport)
        }
        let box = localBBox(n, viewport: viewport, depth: 0) ?? .zero
        setBox(n, box, ctm: own)
        return (own, viewport)
    }

    private mutating func setBox(_ n: HNode, _ local: CGRect, ctm: CGAffineTransform) {
        let mapped = local.applying(ctm)
        rects[n.id] = CGRect(x: mapped.minX, y: mapped.minY, width: mapped.width, height: mapped.height)
        fragmentRects.removeValue(forKey: n.id)
        inlinePaintBoxes.removeValue(forKey: n.id)
        runFrames.removeValue(forKey: n.id)
    }

    private mutating func shiftSubtree(_ n: HNode, dx: CGFloat, dy: CGFloat) {
        var stack = [n]
        while let x = stack.popLast() {
            if let r = rects[x.id] { rects[x.id] = r.offsetBy(dx: dx, dy: dy) }
            if let f = fragmentRects[x.id] { fragmentRects[x.id] = f.map { $0.offsetBy(dx: dx, dy: dy) } }
            if let f = inlinePaintBoxes[x.id] { inlinePaintBoxes[x.id] = f.map { $0.offsetBy(dx: dx, dy: dy) } }
            if let r = runFrames[x.id] { runFrames[x.id] = r.offsetBy(dx: dx, dy: dy) }
            stack.append(contentsOf: x.flatTreeChildren)
        }
    }

    private func transformOf(_ n: HNode) -> CGAffineTransform {
        guard let raw = n.svgAttribute("transform"), !raw.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .identity
        }
        return parseSVGTransform(raw)
    }

    private func fontSize(_ n: HNode) -> CGFloat {
        if let fs = Self.number(n.svgAttribute("font-size")) { return fs }
        return style(n)?.fontSize ?? 16
    }

    // MARK: Object bounding box (SVG 2 §8.10), in the element's own user space

    /// nil = contributes nothing to a container's union (an empty container, a
    /// shape with no geometry, text with no characters).
    ///
    /// The recursion (a container is the union of its children, a `<use>` the box
    /// of its target) runs over an explicit stack of `BBoxFrame`s — nesting-depth
    /// cap fix, 2026-09-29: this also runs on the main thread for animated svgs,
    /// and `localBBox` + `unionOfChildren` cost 17.6 KB per nested group in the
    /// Release-simulator build. Same order, same `depth` accounting (a container's
    /// children and a `use` target are one deeper; nil at 64).
    private func localBBox(_ n: HNode, viewport: CGSize, depth: Int) -> CGRect? {
        var frames: [BBoxFrame] = []
        var call: (node: HNode, depth: Int)? = (n, depth)
        // The value the last finished "call" returned (`.some(nil)`: no box).
        var returned: CGRect?? = nil
        while true {
            if let c = call {
                call = nil
                switch bboxStart(c.node, viewport: viewport, depth: c.depth) {
                case .value(let v):
                    returned = .some(v)
                case .union(let container):
                    frames.append(BBoxFrame(kind: .union(container.flatTreeChildren, next: 0, acc: nil), depth: c.depth + 1))
                case .use(let target, let dx, let dy, let targetChildren):
                    if targetChildren {
                        frames.append(BBoxFrame(kind: .offset(dx: dx, dy: dy, map: nil), depth: c.depth))
                        frames.append(BBoxFrame(kind: .union(target.flatTreeChildren, next: 0, acc: nil), depth: c.depth + 1))
                    } else {
                        frames.append(BBoxFrame(kind: .offset(dx: dx, dy: dy, map: transformOf(target)), depth: c.depth))
                        call = (target, c.depth + 1)
                    }
                }
                continue
            }
            guard let frame = frames.popLast() else { return returned ?? nil }
            switch frame.kind {
            case .union(let children, var next, var acc):
                if let r = returned {
                    // children[next - 1] just finished.
                    returned = nil
                    if let b = r {
                        let mapped = b.applying(transformOf(children[next - 1]))
                        acc = acc.map { $0.union(mapped) } ?? mapped
                    }
                }
                while next < children.count, !(children[next].nodeType == .element && !isHidden(children[next])) {
                    next += 1
                }
                if next < children.count {
                    frames.append(BBoxFrame(kind: .union(children, next: next + 1, acc: acc), depth: frame.depth))
                    call = (children[next], frame.depth)
                } else {
                    returned = .some(acc)
                }
            case .offset(let dx, let dy, let map):
                let inner = returned ?? nil
                returned = .some(inner.map { (map.map($0.applying) ?? $0).offsetBy(dx: dx, dy: dy) })
            }
        }
    }

    /// A pending `localBBox` evaluation: a container's union over its children
    /// (`next` = the next child to visit, `depth` = the children's), or a `<use>`
    /// waiting for its target's box (mapped by `map`, then offset by x/y).
    private struct BBoxFrame {
        enum Kind {
            case union([HNode], next: Int, acc: CGRect?)
            case offset(dx: CGFloat, dy: CGFloat, map: CGAffineTransform?)
        }
        let kind: Kind
        let depth: Int
    }

    /// What `localBBox` of one element needs: its box (a leaf), the union of its
    /// rendered children (a container), or its `<use>` target's box.
    private enum BBoxStart {
        case value(CGRect?)
        case union(HNode)
        case use(target: HNode, dx: CGFloat, dy: CGFloat, targetChildren: Bool)
    }

    /// The non-recursive part of `localBBox` for one element (the style reads).
    private func bboxStart(_ n: HNode, viewport: CGSize, depth: Int) -> BBoxStart {
        guard depth < 64 else { return .value(nil) }
        let t = Self.tag(n)
        let fs = fontSize(n)
        switch t {
        case "rect", "image":
            let r = Self.lengthRect(n, viewport: viewport, fontSize: fs)
            return .value(CGRect(x: r.minX, y: r.minY, width: max(0, r.width), height: max(0, r.height)))
        case "circle":
            let rr = max(0, Self.length(n.svgAttribute("r"), ref: Self.diagonal(viewport), fontSize: fs) ?? 0)
            let cx = Self.length(n.svgAttribute("cx"), ref: viewport.width, fontSize: fs) ?? 0
            let cy = Self.length(n.svgAttribute("cy"), ref: viewport.height, fontSize: fs) ?? 0
            return .value(CGRect(x: cx - rr, y: cy - rr, width: 2 * rr, height: 2 * rr))
        case "ellipse":
            let rx = max(0, Self.length(n.svgAttribute("rx"), ref: viewport.width, fontSize: fs) ?? 0)
            let ry = max(0, Self.length(n.svgAttribute("ry"), ref: viewport.height, fontSize: fs) ?? 0)
            let cx = Self.length(n.svgAttribute("cx"), ref: viewport.width, fontSize: fs) ?? 0
            let cy = Self.length(n.svgAttribute("cy"), ref: viewport.height, fontSize: fs) ?? 0
            return .value(CGRect(x: cx - rx, y: cy - ry, width: 2 * rx, height: 2 * ry))
        case "line":
            let x1 = Self.length(n.svgAttribute("x1"), ref: viewport.width, fontSize: fs) ?? 0
            let y1 = Self.length(n.svgAttribute("y1"), ref: viewport.height, fontSize: fs) ?? 0
            let x2 = Self.length(n.svgAttribute("x2"), ref: viewport.width, fontSize: fs) ?? 0
            let y2 = Self.length(n.svgAttribute("y2"), ref: viewport.height, fontSize: fs) ?? 0
            return .value(CGRect(x: min(x1, x2), y: min(y1, y2), width: abs(x2 - x1), height: abs(y2 - y1)))
        case "polyline", "polygon":
            guard let pts = parseSVGPoints(n.svgAttribute("points")), !pts.isEmpty else { return .value(.zero) }
            var minX = pts[0].x, minY = pts[0].y, maxX = pts[0].x, maxY = pts[0].y
            for p in pts.dropFirst() {
                minX = min(minX, p.x); minY = min(minY, p.y); maxX = max(maxX, p.x); maxY = max(maxY, p.y)
            }
            return .value(CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
        case "path":
            guard let d = n.svgAttribute("d"), !d.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .value(.zero)
            }
            let path = parseSVGPathD(d)
            if path.isEmpty { return .value(.zero) }
            let b = path.boundingBoxOfPath
            return .value(b.isNull ? .zero : b)
        case "text":
            return .value(textBBox(n, fontSize: fs, viewport: viewport))
        case "tspan", "textpath":
            // Laid out by the enclosing <text>: report its box.
            var cur = n.parent
            while let p = cur, p.nodeType == .element {
                if Self.tag(p) == "text" { return .value(textBBox(p, fontSize: fontSize(p), viewport: viewport)) }
                cur = p.parent
            }
            return .value(nil)
        case "use":
            let href = n.svgAttribute("href") ?? n.svgAttribute("xlink:href") ?? ""
            guard href.hasPrefix("#"), let target = idIndex?[String(href.dropFirst())], target != n,
                  !isHidden(target) else { return .value(nil) }
            let dx = Self.length(n.svgAttribute("x"), ref: viewport.width, fontSize: fs) ?? 0
            let dy = Self.length(n.svgAttribute("y"), ref: viewport.height, fontSize: fs) ?? 0
            let tt = Self.tag(target)
            return .use(target: target, dx: dx, dy: dy, targetChildren: tt == "symbol" || tt == "svg")
        default:
            if CSSLayoutEngine.svgContainerTags.contains(t) || t == "svg" {
                return .union(n)
            }
            return .value(nil)
        }
    }

    /// One line of text at its first x/y (SVG 2 §11: the glyph cells, ascent
    /// + descent tall, shifted by `text-anchor`).
    private func textBBox(_ n: HNode, fontSize fs: CGFloat, viewport: CGSize) -> CGRect? {
        let text = n.textDescendants.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let x = Self.firstLength(n.svgAttribute("x"), ref: viewport.width, fontSize: fs) ?? 0
        let y = Self.firstLength(n.svgAttribute("y"), ref: viewport.height, fontSize: fs) ?? 0
        let font: CTFont
        #if canImport(UIKit)
        if let st = style(n) {
            font = CoreTextMeasurer.resolvedFace(st, size: fs).font as CTFont
        } else {
            font = CTFontCreateWithName("Times New Roman" as CFString, fs, nil)
        }
        #else
        font = CTFontCreateWithName("Times New Roman" as CFString, fs, nil)
        #endif
        let attr = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let line = CTLineCreateWithAttributedString(attr)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let ascent = CTFontGetAscent(font), descent = CTFontGetDescent(font)
        var left = x
        let anchor = (n.svgAttribute("text-anchor") ?? extractSVGStyleProperty("text-anchor", from: n) ?? "")
            .trimmingCharacters(in: .whitespaces).lowercased()
        if anchor == "middle" { left -= width / 2 } else if anchor == "end" { left -= width }
        return CGRect(x: left, y: y - ascent, width: width, height: ascent + descent)
    }

    // MARK: Lengths and viewports

    static func number(_ raw: String?) -> CGFloat? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digits = s.hasSuffix("px") ? String(s.dropLast(2)) : s
        return Double(digits).map { CGFloat($0) }
    }

    /// An SVG `<length-percentage>` attribute (SVG 2 §4.4 / CSS Values units).
    static func length(_ raw: String?, ref: CGFloat, fontSize: CGFloat) -> CGFloat? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return nil }
        let units: [(String, CGFloat)] = [("px", 1), ("rem", 16), ("em", fontSize), ("ex", fontSize / 2),
                                          ("pt", 4.0 / 3.0), ("pc", 16), ("in", 96), ("cm", 96 / 2.54),
                                          ("mm", 96 / 25.4), ("q", 96 / 101.6)]
        if s.hasSuffix("%") { return Double(s.dropLast()).map { CGFloat($0) / 100 * ref } }
        for (u, k) in units where s.hasSuffix(u) {
            return Double(s.dropLast(u.count)).map { CGFloat($0) * k }
        }
        return Double(s).map { CGFloat($0) }
    }

    /// The first entry of a length list (`<text x="10 20 30">`).
    static func firstLength(_ raw: String?, ref: CGFloat, fontSize: CGFloat) -> CGFloat? {
        guard let raw else { return nil }
        let first = raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }).first.map(String.init)
        return length(first, ref: ref, fontSize: fontSize)
    }

    /// SVG 2 §8.3: percentages of `r` are of the normalised diagonal.
    static func diagonal(_ v: CGSize) -> CGFloat { (v.width * v.width + v.height * v.height).squareRoot() / 2.squareRoot() }

    /// x/y/width/height of a rect / image / foreignObject / nested svg.
    static func lengthRect(_ n: HNode, viewport: CGSize, fontSize: CGFloat, defaultSize: CGSize = .zero) -> CGRect {
        let x = length(n.svgAttribute("x"), ref: viewport.width, fontSize: fontSize) ?? 0
        let y = length(n.svgAttribute("y"), ref: viewport.height, fontSize: fontSize) ?? 0
        let w = length(n.svgAttribute("width"), ref: viewport.width, fontSize: fontSize) ?? defaultSize.width
        let h = length(n.svgAttribute("height"), ref: viewport.height, fontSize: fontSize) ?? defaultSize.height
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// SVG 2 §8.2 "equivalent transform of an SVG viewport": the viewBox →
    /// viewport mapping (`preserveAspectRatio`, initial `xMidYMid meet`) and the
    /// size of the viewport in the new user units (percentage base).
    static func viewportMapping(_ svg: HNode, viewport: CGSize) -> (CGAffineTransform, CGSize) {
        guard let raw = svg.svgAttribute("viewBox") ?? svg.svgAttribute("viewbox") else { return (.identity, viewport) }
        let parts = raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap { Double($0) }
        guard parts.count == 4, parts[2] > 0, parts[3] > 0 else { return (.identity, viewport) }
        let vb = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
        var sx = viewport.width / vb.width, sy = viewport.height / vb.height
        var tx = -vb.minX * sx, ty = -vb.minY * sy
        let par = (svg.svgAttribute("preserveAspectRatio") ?? svg.svgAttribute("preserveaspectratio") ?? "")
            .trimmingCharacters(in: .whitespaces).lowercased()
        let words = par.split(separator: " ").map(String.init)
        let align = words.first ?? "xmidymid"
        if align != "none" {
            let s = words.contains("slice") ? max(sx, sy) : min(sx, sy)
            sx = s; sy = s
            let freeX = viewport.width - vb.width * s, freeY = viewport.height - vb.height * s
            let fx: CGFloat = align.hasPrefix("xmin") ? 0 : align.hasPrefix("xmax") ? 1 : 0.5
            let fy: CGFloat = align.hasSuffix("ymin") ? 0 : align.hasSuffix("ymax") ? 1 : 0.5
            tx = -vb.minX * s + freeX * fx
            ty = -vb.minY * s + freeY * fy
        }
        return (CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: tx, ty: ty), vb.size)
    }
}

private extension CGAffineTransform {
    /// `self` is the parent's user space → page; `local` maps the child's user
    /// space into the parent's. Result: child user space → page.
    func concatenatingLocal(_ local: CGAffineTransform) -> CGAffineTransform {
        local.concatenating(self)
    }
}
