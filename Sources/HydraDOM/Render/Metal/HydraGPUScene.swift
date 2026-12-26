import Foundation
import CoreGraphics
import CoreText
import Metal
import QuartzCore
import simd
#if canImport(UIKit)
import UIKit
#endif

/// A display list compiled for the GPU (HydraDOM v2 Metal backend, 2026-09-30).
///
/// Compiled once per list generation; scrolling never touches it. Everything lives in a
/// *space*: 0 = frame device px, 1 = viewport (fixed content), 2 = document, then one per
/// layer transform / scroller. A frame recomputes only the space matrices (scroll
/// offsets) and the clip inverses, then walks the batches, culled by their bounds.
final class HydraGPUScene {
    enum SpaceKind: Equatable {
        case device, viewport, document
        case transform
        /// content translated by -offset; `base` is the list-time offset
        case scroller(nodeID: String, base: SIMD2<Float>)
        /// `position: sticky` (phase 3): translated per frame by `stickies[index]`
        /// for its scrollport's offset.
        case sticky(index: Int)
    }
    struct Space {
        var parent: Int
        var kind: SpaceKind
        var local: simd_float4x4 = matrix_identity_float4x4
        /// World matrix with the document / scroller offsets at their list-time values
        /// (atlas raster scale and the pixel grid glyphs are placed on).
        var staticWorld: simd_float4x4 = matrix_identity_float4x4
        var backfaceHidden = false
        /// Under a CSS transform (no device-pixel snapping there, like the CG painter).
        var transformed = false
    }
    struct ClipNode {
        var space: Int
        var rect: SIMD4<Float>
        var rx: SIMD4<Float>
        var ry: SIMD4<Float>
        var parent: Int
        var inverted = false
    }
    enum TexRef {
        case none
        case image(CGImage, level: Int)
        case mask(MTLTexture)
        /// A `<video>` content box: drawn with the punch pipeline (destination-out), leaving a
        /// transparent hole the native player under the Metal view shows through (`HydraVideoOverlay.swift`).
        case punch

        func same(_ o: TexRef) -> Bool {
            switch (self, o) {
            case (.none, .none), (.punch, .punch): return true
            case let (.image(a, la), .image(b, lb)): return a === b && la == lb
            case let (.mask(a), .mask(b)): return a === b
            default: return false
            }
        }
    }
    struct Batch {
        var start: Int
        var count: Int
        var tex: TexRef
        var space: Int
        var bounds: CGRect
    }
    enum Item {
        case batch(Batch)
        case group(Int)
    }
    struct DropShadow { var offset: SIMD2<Float>; var sigma: Float; var color: SIMD4<Float> }
    /// An offscreen layer: group opacity, blend mode, filters, mask, path / glyph clip.
    struct Group {
        var items: [Item] = []
        var parentClip: Int = 0
        var opacity: Float = 1
        var blend: Int = 0
        var blurSigma: Float = 0               // CSS px
        var colorMatrix: UInt32 = 0            // offset into `floats` (5 float4), 0 = none
        var dropShadows: [DropShadow] = []
        var backdropBlur: Float = 0
        var backdropMatrix: UInt32 = 0
        var backdropClip: Int = 0
        /// The element's border box (in `space`): the only backdrop a backdrop-filter reads.
        var backdropRect: CGRect? = nil
        var hasBackdrop = false
        var mask: [Item]? = nil                // drawn into the mask texture
        var maskLuminance = false
        var space: Int = 2
        var foldable = false
        var dead = false
        /// Hash of the commands that make the group (its `beginLayer` … `endLayer`,
        /// nested groups included) and of the clip chain it opens under: equal hash =
        /// equal pixels up to the group's spaces' translation (the painter keeps a
        /// group's texture across scenes by this — phase 3).
        var contentHash: Int = 0
    }
    struct Hit {
        var rect: CGRect
        var space: Int
        var clip: Int
        var nodeID: String
        var href: String?
    }
    struct ScrollerInfo {
        var space: Int
        var parentSpace: Int
        var frame: CGRect
        var contentSize: CGSize
        var clip: Int
    }

    let generation: Int
    var atlasEpoch = 0
    var instances: [HInstance] = []
    /// Gradient records and colour matrices (float4s); offset 0 is a dummy.
    var floats: [SIMD4<Float>] = [SIMD4<Float>(repeating: 0)]
    var spaces: [Space] = []
    var clips: [ClipNode] = []
    var groups: [Group] = [Group()]
    var hits: [Hit] = []
    var scrollers: [String: ScrollerInfo] = [:]
    var stickies: [HydraSticky] = []
    var canvasColor: HydraColor = .white
    var viewport: CGSize = .zero
    var documentSize: CGSize = .zero
    var scale: CGFloat = 3
    var instanceBuffer: MTLBuffer?
    var floatBuffer: MTLBuffer?
    var compileMs: Double = 0
    /// The list has `<video>` holes (`punch`): the Metal view must not be opaque.
    var hasVideoHoles = false
    /// `HYDRADOM_VIDEO=0`: no holes (videos stay the empty box, no overlays).
    nonisolated static let videoHoles = ProcessInfo.processInfo.environment["HYDRADOM_VIDEO"] != "0"
    var stats = (commands: 0, glyphs: 0, masks: 0, skipped: 0)
    /// Images the list draws that were not resident when it was compiled (snapshot waits).
    var images: [(CGImage, Int)] = []

    init(generation: Int) { self.generation = generation }

    func upload(device: MTLDevice) {
        instanceCount = instances.count
        let n = max(1, instances.count) * MemoryLayout<HInstance>.stride
        instanceBuffer = device.makeBuffer(length: n, options: .storageModeShared)
        instances.withUnsafeBytes { if let b = $0.baseAddress { instanceBuffer?.contents().copyMemory(from: b, byteCount: $0.count) } }
        floatBuffer = device.makeBuffer(length: max(1, floats.count) * 16, options: .storageModeShared)
        floats.withUnsafeBytes { if let b = $0.baseAddress { floatBuffer?.contents().copyMemory(from: b, byteCount: $0.count) } }
        instanceBuffer?.label = "hydra.instances"
        floatBuffer?.label = "hydra.floats"
    }

    private(set) var instanceCount = 0
    /// After `upload` the GPU buffers are the scene; the CPU arrays only cost memory.
    func dropCPUCopies() {
        instanceCount = instances.count
        instances = []
        floats = []
    }

    /// Bytes the compiled scene holds on the GPU side.
    var gpuBytes: Int { (instanceBuffer?.length ?? 0) + (floatBuffer?.length ?? 0) }

    /// World matrices for one frame: document scroll `docOffset` (CSS px), scroller offsets.
    func worlds(scale s: Float, docOffset: SIMD2<Float>, scrollerOffsets: [String: SIMD2<Float>]) -> [simd_float4x4] {
        var out = [simd_float4x4](repeating: matrix_identity_float4x4, count: spaces.count)
        let base = simd_float4x4.scale(s)
        for i in spaces.indices {
            let sp = spaces[i]
            switch sp.kind {
            case .device: out[i] = matrix_identity_float4x4
            case .viewport: out[i] = base
            case .document: out[i] = base * .translation(-docOffset.x, -docOffset.y)
            case .transform: out[i] = out[sp.parent] * sp.local
            case .scroller(let id, let b):
                let o = scrollerOffsets[id] ?? b
                out[i] = out[sp.parent] * .translation(-o.x, -o.y)
            case .sticky(let k):
                let st = stickies[k]
                var scroll = CGPoint(x: CGFloat(docOffset.x), y: CGFloat(docOffset.y))
                if let id = st.scrollerID {
                    let o = scrollerOffsets[id] ?? .zero
                    scroll = CGPoint(x: CGFloat(o.x), y: CGFloat(o.y))
                }
                let t = st.translation(scroll: scroll)
                out[i] = out[sp.parent] * .translation(Float(t.width), Float(t.height))
            }
        }
        return out
    }
}

private struct CompileCtx {
    var space: Int
    var clip: Int
    var group: Int
    var kind: UInt8      // 0 layer, 1 scroller
    var opensGroup: Bool
}

/// Display list → `HydraGPUScene`. One pass over the commands with an explicit context
/// stack (layers / scrollers nest as deep as the page; nothing here recurses).
// Phase 3: nonisolated — compiled on the Metal render queue in interactive mode
// (`HydraMetalRenderer`), on main in capture runs; never both for one painter.
nonisolated struct HydraSceneCompiler {
    let atlas: HydraGlyphAtlas
    let textures: HydraTextureCache
    let scale: CGFloat
    var effects = false
    /// Glyph runs in these fonts are drawn in a material instead of a flat fill (splash).
    var materials: [Int: HydraSteelMaterial] = [:]

    func compile(_ list: HydraDisplayList, resources: HydraResources?) -> HydraGPUScene {
        let t0 = CACurrentMediaTime()
        let scene = HydraGPUScene(generation: list.generation)
        scene.atlasEpoch = atlas.epoch
        scene.canvasColor = list.canvasColor
        scene.viewport = list.viewport.cg
        scene.documentSize = list.documentSize.cg
        scene.scale = scale
        let s = Float(scale)
        scene.spaces = [
            .init(parent: 0, kind: .device),
            .init(parent: 0, kind: .viewport, staticWorld: .scale(s)),
            .init(parent: 0, kind: .document, staticWorld: .scale(s)),
        ]
        scene.clips = [.init(space: 0, rect: .zero, rx: .zero, ry: .zero, parent: 0)]
        var faces: [Int: HydraFontFace] = [:]
        for f in list.fonts { faces[f.id] = f }
        var e = HydraEmitter(scene: scene, atlas: atlas, textures: textures, scale: scale,
                             resources: resources, faces: faces, effects: effects)
        e.materials = materials
        var stack: [CompileCtx] = [CompileCtx(space: 2, clip: 0, group: 0, kind: 0, opensGroup: false)]
        // Content hashes of the open groups (phase 3: the painter's cache key).
        var hashers: [(group: Int, hasher: Hasher)] = []
        for cmd in list.commands {
            scene.stats.commands += 1
            let top = stack[stack.count - 1]
            e.space = top.space; e.clip = top.clip; e.target = .items(top.group)
            if !hashers.isEmpty {
                // the bitmaps it draws too (nil while missing): a group drawn before an
                // image landed must not be reused after
                var bitmap: ObjectIdentifier?? = nil
                switch cmd {
                case .image(let d): bitmap = .some(resources?.images[d.imageID].map(ObjectIdentifier.init))
                case .canvas(let r), .video(let r):
                    bitmap = .some(r.imageID.flatMap { resources?.images[$0] }.map(ObjectIdentifier.init))
                case .beginLayer(let l):
                    if case .image(let id)? = l.mask?.source { bitmap = .some(resources?.images[id].map(ObjectIdentifier.init)) }
                default: break
                }
                for i in hashers.indices {
                    hashers[i].hasher.combine(cmd)
                    if let b = bitmap { hashers[i].hasher.combine(b) }
                }
            }
            switch cmd {
            case .beginLayer(let layer):
                let r = e.beginLayer(layer, space: top.space, clip: top.clip, group: top.group)
                stack.append(CompileCtx(space: r.space, clip: r.clip, group: r.group, kind: 0, opensGroup: r.group != top.group))
                if r.group != top.group {
                    var h = Hasher()
                    var c = top.clip
                    var hops = 0
                    while c != 0, hops < 256 {
                        let node = scene.clips[c]
                        h.combine(node.rect); h.combine(node.rx); h.combine(node.ry); h.combine(node.inverted)
                        c = node.parent
                        hops += 1
                    }
                    h.combine(cmd)
                    if case .image(let id)? = layer.mask?.source { h.combine(resources?.images[id].map(ObjectIdentifier.init)) }
                    hashers.append((r.group, h))
                }
            case .endLayer:
                if stack.count > 1, stack[stack.count - 1].kind == 0 {
                    let ended = stack.removeLast()
                    if ended.opensGroup {
                        if let last = hashers.last, last.group == ended.group {
                            scene.groups[ended.group].contentHash = hashers.removeLast().hasher.finalize()
                        }
                        if let outer = e.outerOf.removeValue(forKey: ended.group) {
                            e.endGroup(ended.group, parent: outer)
                            e.endGroup(outer, parent: stack[stack.count - 1].group)
                        } else {
                            e.endGroup(ended.group, parent: stack[stack.count - 1].group)
                        }
                    }
                }
            case .beginScroller(let sc):
                let r = e.beginScroller(sc, space: top.space, clip: top.clip)
                stack.append(CompileCtx(space: r.space, clip: r.clip, group: top.group, kind: 1, opensGroup: false))
            case .endScroller:
                if stack.count > 1, stack[stack.count - 1].kind == 1 { stack.removeLast() }
            case .fillRect(let rect, let color, let radii):
                let square = radii.map { $0.isZero } ?? true
                e.fill(square ? e.snapped(rect.cg) : rect.cg, color: SIMD4(color), radii: square ? nil : radii)
            case .strokeBorder(let b): e.border(b)
            case .boxShadow(let sh): e.boxShadow(sh)
            case .gradient(let g): e.gradient(g)
            case .image(let im): e.image(im)
            case .glyphRun(let run): e.glyphRun(run)
            case .decoration(let d): e.decoration(d)
            case .outline(let o): e.outline(o)
            case .svg(let v): e.svg(v)
            case .video(let r) where r.imageID == nil && HydraGPUScene.videoHoles:
                e.punch(r.rect.cg)
            case .canvas(let r), .video(let r):
                if let id = r.imageID {
                    // Per-frame repaint fix: a canvas frame is its element's texture stream.
                    if case .canvas = cmd, let cg = resources?.images[id] { textures.noteCanvasFrame(cg, stream: r.nodeID) }
                    e.image(HydraImageDraw(imageID: id, src: nil, dest: r.rect, tiling: nil, clip: r.clip))
                }
            case .hitRegion(let h):
                scene.hits.append(.init(rect: h.rect.cg, space: top.space, clip: top.clip, nodeID: h.nodeID, href: h.href))
            }
        }
        // unbalanced lists: close what is still open
        while stack.count > 1 {
            let ended = stack.removeLast()
            guard ended.opensGroup else { continue }
            if let outer = e.outerOf.removeValue(forKey: ended.group) {
                e.endGroup(ended.group, parent: outer)
                e.endGroup(outer, parent: stack[stack.count - 1].group)
            } else {
                e.endGroup(ended.group, parent: stack[stack.count - 1].group)
            }
        }
        scene.compileMs = (CACurrentMediaTime() - t0) * 1000
        return scene
    }
}

/// The per-command half of the compiler.
nonisolated struct HydraEmitter {
    enum Target { case items(Int), mask(Int) }

    let scene: HydraGPUScene
    let atlas: HydraGlyphAtlas
    let textures: HydraTextureCache
    let scale: CGFloat
    let resources: HydraResources?
    let faces: [Int: HydraFontFace]
    let effects: Bool
    var space = 2
    var clip = 0
    var target: Target = .items(0)
    /// `<video>` hole instances drawn inside an offscreen group, by group: the hole must reach the
    /// drawable, so `endGroup` repeats them in the parent just before the group is composited.
    var punchesByGroup: [Int: [Int]] = [:]
    var materials: [Int: HydraSteelMaterial] = [:]
    private var materialRecords: [Int: UInt32] = [:]
    private var baseFonts: [Int: CTFont] = [:]
    private var sizedFonts: [String: (CTFont, Int)] = [:]

    init(scene: HydraGPUScene, atlas: HydraGlyphAtlas, textures: HydraTextureCache, scale: CGFloat,
         resources: HydraResources?, faces: [Int: HydraFontFace], effects: Bool) {
        self.scene = scene; self.atlas = atlas; self.textures = textures
        self.scale = scale; self.resources = resources; self.faces = faces; self.effects = effects
    }

    // MARK: spaces, clips, groups

    mutating func addSpace(_ sp: HydraGPUScene.Space) -> Int {
        var sp = sp
        let parentWorld = scene.spaces[sp.parent].staticWorld
        sp.transformed = scene.spaces[sp.parent].transformed
        switch sp.kind {
        case .transform: sp.staticWorld = parentWorld * sp.local; sp.transformed = true
        case .scroller(_, let b): sp.staticWorld = parentWorld * .translation(-b.x, -b.y)
        // sticky: the parent's world (its per-frame translation is applied in `worlds`). Left at identity, the layer's
        // glyphs, images and SVG masks were rasterised at 1x and stretched to device scale by the GPU (a retail site's
        // sticky header was soft, 2026-10-22).
        case .sticky: sp.staticWorld = parentWorld
        default: break
        }
        scene.spaces.append(sp)
        return scene.spaces.count - 1
    }

    mutating func addClip(_ r: HydraRoundedRect, space: Int, parent: Int) -> Int {
        let radii = r.radii ?? .zero
        scene.clips.append(.init(space: space, rect: r.rect.simd, rx: radii.simdX, ry: radii.simdY, parent: parent))
        return scene.clips.count - 1
    }

    mutating func beginLayer(_ layer: HydraLayer, space top: Int, clip topClip: Int, group topGroup: Int)
        -> (space: Int, clip: Int, group: Int) {
        var sp = top
        if layer.fixed == true { sp = 1 }
        if let st = layer.sticky {
            scene.stickies.append(st)
            sp = addSpace(.init(parent: sp, kind: .sticky(index: scene.stickies.count - 1)))
        }
        if let t = layer.transform, !t.isIdentity {
            sp = addSpace(.init(parent: sp, kind: .transform, local: simd_float4x4(hydra: t),
                                backfaceHidden: layer.backfaceHidden ?? false))
        }
        var pathClip: (HydraPath, Bool)?
        var glyphClip: [HydraGlyphRun]?
        var c = topClip
        switch layer.clip {
        case .rect(let r)?: c = addClip(HydraRoundedRect(rect: r, radii: nil), space: sp, parent: c)
        case .roundedRect(let rr)?: c = addClip(rr, space: sp, parent: c)
        case .path(let p, let eo)?: pathClip = (p, eo)
        case .glyphs(let runs)?: glyphClip = runs
        case nil: break
        }
        let needsGroup = layer.needsOffscreen || pathClip != nil || glyphClip != nil
        guard needsGroup else { return (sp, c, topGroup) }

        var g = HydraGPUScene.Group()
        g.parentClip = topClip
        g.space = sp
        g.opacity = max(0, min(1, layer.opacity))
        g.blend = Self.blendIndex(layer.blend)
        // filters: blurs first, then one colour matrix for the rest, drop shadows under
        var matrix = ColorMatrix.identity
        var hasMatrix = false
        for f in layer.filters ?? [] {
            switch f {
            case .blur(let r): g.blurSigma = max(g.blurSigma, r)
            case .dropShadow(let o, let b, let col):
                g.dropShadows.append(.init(offset: SIMD2(o.x, o.y), sigma: b / 2, color: SIMD4(col)))
            default:
                if let m = ColorMatrix(filter: f) { matrix = m * matrix; hasMatrix = true }
            }
        }
        if hasMatrix { g.colorMatrix = appendMatrix(matrix) }
        if let bf = layer.backdropFilters, !bf.isEmpty {
            g.hasBackdrop = true
            var bm = ColorMatrix.identity
            var hasBM = false
            for f in bf {
                switch f {
                case .blur(let r): g.backdropBlur = max(g.backdropBlur, r)
                case .dropShadow: break
                default: if let m = ColorMatrix(filter: f) { bm = m * bm; hasBM = true }
                }
            }
            if hasBM { g.backdropMatrix = appendMatrix(bm) }
            // drawn clipped to the element's rounded border box (`bounds`), else the layer clip
            g.backdropClip = layer.bounds.map { addClip($0, space: sp, parent: topClip) } ?? c
            g.backdropRect = layer.bounds?.rect.cg
        }
        g.foldable = layer.blend.map { $0 == .normal } ?? true && (layer.filters ?? []).isEmpty
            && (layer.backdropFilters ?? []).isEmpty && layer.mask == nil && pathClip == nil && glyphClip == nil
        let gi = scene.groups.count
        scene.groups.append(g)
        appendItem(.group(gi), to: .items(topGroup))

        // the mask: mask-image, or the path / glyph clip
        if pathClip != nil || glyphClip != nil || layer.mask != nil {
            scene.groups[gi].mask = []
            let saved = (space, clip, target)
            space = sp; clip = 0; target = .mask(gi)
            if let (p, eo) = pathClip {
                maskPath(p.cgPath, evenOdd: eo, paint: .color(.white), alpha: 1)
            }
            if let runs = glyphClip {
                for var r in runs { r.fill = .white; r.strokeWidth = nil; r.shadows = nil; glyphRun(r) }
            }
            if let m = layer.mask, pathClip == nil, glyphClip == nil {
                scene.groups[gi].maskLuminance = m.luminance == true
                switch m.source {
                case .gradient(let gr): gradient(HydraGradientDraw(gradient: gr, tiling: m.tiling, blend: nil))
                case .image(let id):
                    image(HydraImageDraw(imageID: id, src: nil, dest: m.tiling.tile, tiling: m.tiling, clip: nil))
                }
            }
            (space, clip, target) = saved
        }
        // clip-path / glyph clip ∩ mask-image (phase 3; was: the mask image was dropped):
        // a nested group masked by the image inside the clip-masked one.
        if layer.mask != nil, pathClip != nil || glyphClip != nil {
            var inner = HydraLayer()
            inner.mask = layer.mask
            let r = beginLayer(inner, space: sp, clip: c, group: gi)
            if r.group != gi { outerOf[r.group] = gi }
            return (sp, c, r.group)
        }
        return (sp, c, gi)
    }

    /// Inner group → its outer group, for layers that open two (clip ∩ mask).
    var outerOf: [Int: Int] = [:]

    /// An opacity-only group holding a single primitive folds into it (no offscreen pass).
    mutating func endGroup(_ gi: Int, parent: Int) {
        if let punches = punchesByGroup.removeValue(forKey: gi), !punches.isEmpty,
           let at = scene.groups[parent].items.lastIndex(where: { if case .group(gi) = $0 { return true }; return false }) {
            var copies: [Int] = []
            var batches: [HydraGPUScene.Item] = []
            for idx in punches {
                let inst = scene.instances[idx]
                let n = scene.instances.count
                scene.instances.append(inst)
                copies.append(n)
                let r = CGRect(x: CGFloat(inst.bounds.x), y: CGFloat(inst.bounds.y), width: CGFloat(inst.bounds.z), height: CGFloat(inst.bounds.w))
                batches.append(.batch(.init(start: n, count: 1, tex: .punch, space: Int(inst.meta.y), bounds: r)))
            }
            scene.groups[parent].items.insert(contentsOf: batches, at: at)
            if parent != 0 { punchesByGroup[parent, default: []].append(contentsOf: copies) }
            return   // never folded: it holds the hole
        }
        let g = scene.groups[gi]
        guard g.foldable, g.items.count == 1, case .batch(let b) = g.items[0], b.count == 1 else { return }
        var inst = scene.instances[b.start]
        let o = g.opacity
        inst.color *= o
        if inst.meta.x == HMode.border.rawValue { inst.p2 *= o }
        scene.instances[b.start] = inst
        if let i = scene.groups[parent].items.lastIndex(where: { if case .group(gi) = $0 { return true }; return false }) {
            scene.groups[parent].items[i] = .batch(b)
        }
        scene.groups[gi].items = []
        scene.groups[gi].dead = true
    }

    mutating func beginScroller(_ sc: HydraScroller, space top: Int, clip topClip: Int) -> (space: Int, clip: Int) {
        let c = addClip(sc.frame, space: top, parent: topClip)
        let sp = addSpace(.init(parent: top, kind: .scroller(nodeID: sc.nodeID, base: SIMD2(sc.offset.x, sc.offset.y))))
        scene.scrollers[sc.nodeID] = .init(space: sp, parentSpace: top, frame: sc.frame.rect.cg,
                                           contentSize: sc.contentSize.cg, clip: c)
        return (sp, c)
    }

    static func blendIndex(_ b: HydraBlendMode?) -> Int {
        switch b ?? .normal {
        case .normal: return 0
        case .multiply: return 1
        case .screen: return 2
        case .overlay: return 3
        case .darken: return 4
        case .lighten: return 5
        case .colorDodge: return 6
        case .colorBurn: return 7
        case .hardLight: return 8
        case .softLight: return 9
        case .difference: return 10
        case .exclusion: return 11
        case .hue: return 12
        case .saturation: return 13
        case .color: return 14
        case .luminosity: return 15
        case .plusLighter: return 16
        case .plusDarker: return 4
        }
    }

    private mutating func appendMatrix(_ m: ColorMatrix) -> UInt32 {
        let at = UInt32(scene.floats.count)
        scene.floats.append(contentsOf: m.rows)
        return at
    }

    // MARK: emission

    private func world() -> simd_float4x4 { scene.spaces[space].staticWorld }
    /// Device px per local unit in the current space.
    private func density() -> CGFloat { CGFloat(max(world().linearScale, 0.01)) }
    /// One device pixel in local units: the anti-aliasing margin of a quad.
    private func pad() -> CGFloat { 1 / density() }

    /// The rect with its edges on device pixels (WebKit `snapRectToDevicePixels`, the CG
    /// painter's `snapped`): each device-space edge rounded, outside CSS transforms only.
    func snapped(_ r: CGRect) -> CGRect {
        let sp = scene.spaces[space]
        let w = sp.staticWorld
        guard !sp.transformed, w.isAxisAlignedScaleTranslate, r.minX.isFinite, r.minY.isFinite else { return r }
        let sx = CGFloat(w.columns.0.x), sy = CGFloat(w.columns.1.y), tx = CGFloat(w.columns.3.x), ty = CGFloat(w.columns.3.y)
        guard sx > 0, sy > 0 else { return r }
        let x0 = (r.minX * sx + tx).rounded(), x1 = (r.maxX * sx + tx).rounded()
        let y0 = (r.minY * sy + ty).rounded(), y1 = (r.maxY * sy + ty).rounded()
        let out = CGRect(x: (x0 - tx) / sx, y: (y0 - ty) / sy, width: (x1 - x0) / sx, height: (y1 - y0) / sy)
        guard abs(out.minX - r.minX) < 1, abs(out.maxX - r.maxX) < 1, abs(out.minY - r.minY) < 1, abs(out.maxY - r.maxY) < 1 else { return r }
        return out
    }

    private mutating func appendItem(_ item: HydraGPUScene.Item, to t: Target) {
        switch t {
        case .items(let g): scene.groups[g].items.append(item)
        case .mask(let g): scene.groups[g].mask?.append(item)
        }
    }

    mutating func emit(_ inst0: HInstance, tex: HydraGPUScene.TexRef = .none) {
        var inst = inst0
        inst.meta.y = UInt32(space)
        inst.meta.z = UInt32(clip)
        let idx = scene.instances.count
        scene.instances.append(inst)
        let r = CGRect(x: CGFloat(inst.bounds.x), y: CGFloat(inst.bounds.y),
                       width: CGFloat(inst.bounds.z), height: CGFloat(inst.bounds.w))
        func extend(_ items: inout [HydraGPUScene.Item]) {
            if case .batch(var b)? = items.last, b.start + b.count == idx, b.space == space, b.tex.same(tex), b.count < 4096 {
                let u = b.bounds.union(r)
                // keep batches compact so the viewport cull stays useful on tall pages
                if u.height < 2048 && u.width < 4096 {
                    b.count += 1; b.bounds = u
                    items[items.count - 1] = .batch(b)
                    return
                }
            }
            items.append(.batch(.init(start: idx, count: 1, tex: tex, space: space, bounds: r)))
        }
        switch target {
        case .items(let g): extend(&scene.groups[g].items)
        case .mask(let g):
            var m = scene.groups[g].mask ?? []
            extend(&m)
            scene.groups[g].mask = m
        }
    }

    /// A transparent hole over a `<video>` content box (in paint order: what the page paints later
    /// covers the player, what it painted before is under it; the clip chain clips the hole).
    mutating func punch(_ rect: CGRect) {
        guard rect.width > 0, rect.height > 0, rect.minX.isFinite, rect.minY.isFinite else { return }
        var i = HInstance()
        i.bounds = SIMD4(rect.insetBy(dx: -pad(), dy: -pad()))
        i.shape = SIMD4(rect)
        i.color = SIMD4(0, 0, 0, 1)
        i.meta.x = HMode.fill.rawValue
        emit(i, tex: .punch)
        scene.hasVideoHoles = true
        if case .items(let g) = target, g != 0 { punchesByGroup[g, default: []].append(scene.instances.count - 1) }
    }

    mutating func fill(_ rect: CGRect, color: SIMD4<Float>, radii: HydraCornerRadii?) {
        guard color.w > 0, rect.width > 0, rect.height > 0, rect.minX.isFinite, rect.minY.isFinite else { return }
        var i = HInstance()
        i.bounds = SIMD4(rect.insetBy(dx: -pad(), dy: -pad()))
        i.shape = SIMD4(rect)
        if let r = radii { i.rx = r.simdX; i.ry = r.simdY }
        i.color = color
        i.meta.x = HMode.fill.rawValue
        emit(i)
        if effects, let r = radii, !r.isZero, rect.width > 24, rect.height > 24 {
            var g = i
            g.meta.x = HMode.effects.rawValue
            emit(g)
        }
    }

    // MARK: borders and outlines

    private static func uiColor(_ c: HydraColor) -> UIColor {
        UIColor(red: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: CGFloat(c.a))
    }
    private static func hydraColor(_ u: UIColor) -> HydraColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        u.getRed(&r, green: &g, blue: &b, alpha: &a)
        return HydraColor(r: Float(r), g: Float(g), b: Float(b), a: Float(a))
    }
    private static func shade(_ c: HydraColor, darken: Bool) -> HydraColor {
        hydraColor(CSSBorderPainter.shade(uiColor(c), darken: darken))
    }

    mutating func border(_ b0: HydraBorder) {
        var b = b0
        b.rect = HydraRect(snapped(b0.rect.cg))
        let rect = b.rect.cg
        guard rect.width > 0, rect.height > 0, b.widths.count == 4, b.styles.count == 4, b.colors.count == 4 else { return }
        let radii = b.radii ?? .zero
        let rounded = !radii.isZero
        let w = b.widths.map { max(0, $0) }
        func paints(_ k: Int) -> Bool {
            w[k] > 0 && b.colors[k].a > 0 && b.styles[k] != .none && b.styles[k] != .hidden
        }
        let sides = (0..<4).filter(paints)
        guard !sides.isEmpty else { return }
        let pd = Float(pad())
        let r = b.rect
        // the strip of each side (with its corners), so a big box does not shade its middle
        func strip(_ k: Int) -> SIMD4<Float> {
            switch k {
            case 0: return SIMD4(r.x - pd, r.y - pd, r.w + 2 * pd, max(w[0], radii.topLeft.h, radii.topRight.h) + 2 * pd)
            case 1:
                let sw = max(w[1], radii.topRight.w, radii.bottomRight.w)
                return SIMD4(r.x + r.w - sw - pd, r.y - pd, sw + 2 * pd, r.h + 2 * pd)
            case 2:
                let sh = max(w[2], radii.bottomLeft.h, radii.bottomRight.h)
                return SIMD4(r.x - pd, r.y + r.h - sh - pd, r.w + 2 * pd, sh + 2 * pd)
            default: return SIMD4(r.x - pd, r.y - pd, max(w[3], radii.topLeft.w, radii.bottomLeft.w) + 2 * pd, r.h + 2 * pd)
            }
        }
        // dashed / dotted: WebKit's pieces on square corners, a dashed centre-line stroke on round ones
        let dashSides = sides.filter { b.styles[$0] == .dashed || b.styles[$0] == .dotted }
        if !dashSides.isEmpty {
            if rounded {
                for k in dashSides {
                    let t = CGFloat(w[k])
                    let dotted = b.styles[k] == .dotted
                    let inset = rect.insetBy(dx: t / 2, dy: t / 2)
                    guard inset.width > 0, inset.height > 0 else { continue }
                    let path = Self.roundedPath(inset, radii: radii, shrink: t / 2)
                    let dashed = path.copy(dashingWithPhase: 0, lengths: dotted ? [0, 2 * t] : [2 * t, t])
                    let stroked = dashed.copy(strokingWithWidth: t, lineCap: dotted ? .round : .butt, lineJoin: .miter, miterLimit: 10)
                    // only this side's quarter of the box
                    let saved = clip
                    let half = Self.sideRegion(k, rect)
                    clip = addClip(HydraRoundedRect(rect: HydraRect(half), radii: nil), space: space, parent: clip)
                    maskFill(stroked, evenOdd: false, paint: .color(b.colors[k]), alpha: 1)
                    clip = saved
                }
            } else {
                for k in dashSides {
                    let t = CGFloat(w[k])
                    let horizontal = k == 0 || k == 2
                    let L = horizontal ? rect.width : rect.height
                    for piece in CSSBorderPainter.dashPieces(length: L, thickness: t, dotted: b.styles[k] == .dotted) {
                        let a = piece.lowerBound, len = piece.upperBound - piece.lowerBound
                        let pr: CGRect
                        switch k {
                        case 0: pr = CGRect(x: rect.minX + a, y: rect.minY, width: len, height: t)
                        case 2: pr = CGRect(x: rect.minX + a, y: rect.maxY - t, width: len, height: t)
                        case 1: pr = CGRect(x: rect.maxX - t, y: rect.minY + a, width: t, height: len)
                        default: pr = CGRect(x: rect.minX, y: rect.minY + a, width: t, height: len)
                        }
                        fill(pr, color: SIMD4(b.colors[k]), radii: nil)
                    }
                }
            }
        }
        for k in sides where !dashSides.contains(k) {
            let c = b.colors[k]
            var style: Float = 0
            var c1 = c, c2 = c
            switch b.styles[k] {
            case .double: style = w[k] >= 3 ? 1 : 0
            case .inset, .outset:
                c1 = Self.shade(c, darken: (k == 0 || k == 3) == (b.styles[k] == .inset))
            case .groove, .ridge:
                style = 2
                let outerInset = b.styles[k] == .groove
                c1 = Self.shade(c, darken: (k == 0 || k == 3) == outerInset)
                c2 = Self.shade(c, darken: (k == 0 || k == 3) != outerInset)
            default: break
            }
            var i = HInstance()
            i.bounds = strip(k)
            i.shape = r.simd
            i.rx = radii.simdX; i.ry = radii.simdY
            i.color = SIMD4(c1)
            i.p0 = SIMD4(w[0], w[1], w[2], w[3])
            i.p1 = SIMD4(style, 0, 0, 0)
            i.p2 = SIMD4(c2)
            i.meta.x = HMode.border.rawValue
            i.meta.w = UInt32(k)
            emit(i)
        }
    }

    private static func sideRegion(_ k: Int, _ r: CGRect) -> CGRect {
        // the side's trapezoid, approximated by its half of the box
        switch k {
        case 0: return CGRect(x: r.minX - 1, y: r.minY - 1, width: r.width + 2, height: r.height / 2 + 1)
        case 2: return CGRect(x: r.minX - 1, y: r.midY, width: r.width + 2, height: r.height / 2 + 1)
        case 1: return CGRect(x: r.midX, y: r.minY - 1, width: r.width / 2 + 1, height: r.height + 2)
        default: return CGRect(x: r.minX - 1, y: r.minY - 1, width: r.width / 2 + 1, height: r.height + 2)
        }
    }

    static func roundedPath(_ r: CGRect, radii: HydraCornerRadii, shrink: CGFloat) -> CGPath {
        func rr(_ s: HydraSize) -> CGSize {
            CGSize(width: max(0, CGFloat(s.w) - shrink), height: max(0, CGFloat(s.h) - shrink))
        }
        let tl = rr(radii.topLeft), tr = rr(radii.topRight), br = rr(radii.bottomRight), bl = rr(radii.bottomLeft)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: r.minX + tl.width, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - tr.width, y: r.minY))
        if tr.width > 0 && tr.height > 0 {
            p.addCurve(to: CGPoint(x: r.maxX, y: r.minY + tr.height),
                       control1: CGPoint(x: r.maxX - tr.width * 0.4477, y: r.minY),
                       control2: CGPoint(x: r.maxX, y: r.minY + tr.height * 0.4477))
        }
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - br.height))
        if br.width > 0 && br.height > 0 {
            p.addCurve(to: CGPoint(x: r.maxX - br.width, y: r.maxY),
                       control1: CGPoint(x: r.maxX, y: r.maxY - br.height * 0.4477),
                       control2: CGPoint(x: r.maxX - br.width * 0.4477, y: r.maxY))
        }
        p.addLine(to: CGPoint(x: r.minX + bl.width, y: r.maxY))
        if bl.width > 0 && bl.height > 0 {
            p.addCurve(to: CGPoint(x: r.minX, y: r.maxY - bl.height),
                       control1: CGPoint(x: r.minX + bl.width * 0.4477, y: r.maxY),
                       control2: CGPoint(x: r.minX, y: r.maxY - bl.height * 0.4477))
        }
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + tl.height))
        if tl.width > 0 && tl.height > 0 {
            p.addCurve(to: CGPoint(x: r.minX + tl.width, y: r.minY),
                       control1: CGPoint(x: r.minX, y: r.minY + tl.height * 0.4477),
                       control2: CGPoint(x: r.minX + tl.width * 0.4477, y: r.minY))
        }
        p.closeSubpath()
        return p
    }

    mutating func outline(_ o: HydraOutline) {
        guard o.width > 0, o.color.a > 0, o.style != .none, o.style != .hidden else { return }
        let grow = CGFloat(o.offset + o.width)
        let outer = o.rect.cg.insetBy(dx: -grow, dy: -grow)
        guard outer.width > 0, outer.height > 0 else { return }
        var radii: HydraCornerRadii?
        if let r = o.radii, !r.isZero {
            func g(_ s: HydraSize) -> HydraSize {
                HydraSize(w: s.w > 0 ? max(0, s.w + Float(grow)) : 0, h: s.h > 0 ? max(0, s.h + Float(grow)) : 0)
            }
            radii = HydraCornerRadii(topLeft: g(r.topLeft), topRight: g(r.topRight), bottomRight: g(r.bottomRight), bottomLeft: g(r.bottomLeft))
        }
        border(HydraBorder(rect: HydraRect(outer), radii: radii, widths: [o.width, o.width, o.width, o.width],
                           styles: [o.style, o.style, o.style, o.style], colors: [o.color, o.color, o.color, o.color]))
    }

    // MARK: shadows

    mutating func boxShadow(_ sh: HydraBoxShadow) {
        guard sh.color.a > 0 else { return }
        let box = sh.box.rect.cg
        let radii = sh.box.radii ?? .zero
        let sigma = max(0, sh.blur / 2)
        var i = HInstance()
        i.color = SIMD4(sh.color)
        i.p1 = SIMD4(sigma, 0, 0, 0)
        if !sh.inset {
            let shape = box.insetBy(dx: CGFloat(-sh.spread), dy: CGFloat(-sh.spread))
                .offsetBy(dx: CGFloat(sh.offset.x), dy: CGFloat(sh.offset.y))
            guard shape.width > 0, shape.height > 0 else { return }
            func ex(_ s: HydraSize) -> HydraSize {
                HydraSize(w: s.w > 0 ? max(0, s.w + sh.spread) : 0, h: s.h > 0 ? max(0, s.h + sh.spread) : 0)
            }
            let er = HydraCornerRadii(topLeft: ex(radii.topLeft), topRight: ex(radii.topRight),
                                      bottomRight: ex(radii.bottomRight), bottomLeft: ex(radii.bottomLeft))
            let m = CGFloat(3 * sigma) + pad()
            i.bounds = SIMD4(shape.insetBy(dx: -m, dy: -m))
            i.shape = SIMD4(shape)
            // the blurred box uses one circular radius per corner
            i.rx = (er.simdX + er.simdY) * 0.5
            i.ry = i.rx
            i.p0 = SIMD4(box)
            i.p2 = (radii.simdX + radii.simdY) * 0.5
            i.meta.x = HMode.outerShadow.rawValue
        } else {
            guard box.width > 0, box.height > 0 else { return }
            let hole = box.insetBy(dx: CGFloat(sh.spread), dy: CGFloat(sh.spread))
                .offsetBy(dx: CGFloat(sh.offset.x), dy: CGFloat(sh.offset.y))
            let avg = (radii.simdX + radii.simdY) * 0.5
            let holeR = max(0, max(max(avg.x, avg.y), max(avg.z, avg.w)) - sh.spread)
            i.bounds = SIMD4(box.insetBy(dx: -pad(), dy: -pad()))
            i.shape = SIMD4(box)
            i.rx = radii.simdX; i.ry = radii.simdY
            i.p0 = hole.width > 0 && hole.height > 0 ? SIMD4(hole) : SIMD4(Float(hole.minX), Float(hole.minY), 0, 0)
            i.p1 = SIMD4(sigma, holeR, 0, 0)
            i.meta.x = HMode.insetShadow.rawValue
        }
        emit(i)
    }

    // MARK: gradients and images

    /// `HYDRADOM_GRADIENT_TIE_LEGACY=1`: a pixel centre exactly on a gradient stop takes the colour before it (float
    /// error decides; before 2026-12-24). Default: the colour after it, as Safari (CSSLayoutTest #137's 45deg stripes).
    nonisolated static let gradientTieLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_GRADIENT_TIE_LEGACY"] == "1"
        HydraConsole.banner(on, on ? "[HydraMetal] gradient stop ties: colour before the stop (HYDRADOM_GRADIENT_TIE_LEGACY=1)"
                 : "[HydraMetal] gradient stop ties: colour after the stop (WebKit)")
        return on
    }()

    mutating func gradientRecord(_ g: HydraGradient) -> UInt32 {
        let at = UInt32(scene.floats.count)
        let kind: Float = g.kind == .linear ? 0 : g.kind == .radial ? 1 : 2
        scene.floats.append(SIMD4(kind, Float(g.stops.count), g.repeating ? 1 : 0, Self.gradientTieLegacy ? 0 : 1))
        switch g.kind {
        case .linear: scene.floats.append(SIMD4(g.start.x, g.start.y, g.end.x, g.end.y))
        case .radial:
            let r = g.radius ?? HydraSize(w: 1, h: 1)
            scene.floats.append(SIMD4(g.start.x, g.start.y, max(r.w, 1e-4), max(r.h, 1e-4)))
        case .conic:
            scene.floats.append(SIMD4(g.start.x, g.start.y, (g.startAngle ?? 0) * .pi / 180, 0))
        }
        for st in g.stops {
            scene.floats.append(SIMD4(st.color))
            scene.floats.append(SIMD4(st.offset, 0.5, 0, 0))
        }
        return at
    }

    /// The part of `area` the tiles can reach (non-repeating axes stop at the tile).
    private func tileBounds(area: CGRect, tile: CGRect, repeatX: Bool, repeatY: Bool) -> CGRect {
        var r = area
        if !repeatX { let x0 = max(r.minX, tile.minX), x1 = min(r.maxX, tile.maxX); r.origin.x = x0; r.size.width = max(0, x1 - x0) }
        if !repeatY { let y0 = max(r.minY, tile.minY), y1 = min(r.maxY, tile.maxY); r.origin.y = y0; r.size.height = max(0, y1 - y0) }
        return r
    }

    /// `background-blend-mode` (phase 3): the draw becomes a one-primitive offscreen
    /// group composited with `blend` over what is below — the CG backend's (non-isolated)
    /// per-draw blend.
    private mutating func blended(_ blend: HydraBlendMode, _ body: (inout HydraEmitter) -> Void) {
        guard case .items(let topGroup) = target else { body(&self); return }
        let saved = (space, clip, target)
        let r = beginLayer(HydraLayer(blend: blend), space: space, clip: clip, group: topGroup)
        space = r.space; clip = r.clip; target = .items(r.group)
        body(&self)
        if r.group != topGroup { endGroup(r.group, parent: topGroup) }
        (space, clip, target) = saved
    }

    mutating func gradient(_ d: HydraGradientDraw) {
        if let b = d.blend, b != .normal {
            var plain = d
            plain.blend = nil
            blended(b) { $0.gradient(plain) }
            return
        }
        let g = d.gradient
        guard !g.stops.isEmpty, d.tiling.tile.w > 0, d.tiling.tile.h > 0 else { return }
        let area = d.tiling.area
        let b = tileBounds(area: area.rect.cg, tile: d.tiling.tile.cg, repeatX: d.tiling.repeatX, repeatY: d.tiling.repeatY)
        guard b.width > 0, b.height > 0 else { return }
        if g.stops.allSatisfy({ $0.color.a <= 0 }) { return }
        var i = HInstance()
        i.bounds = SIMD4(b.insetBy(dx: -pad(), dy: -pad()))
        i.shape = area.rect.simd
        if let r = area.radii { i.rx = r.simdX; i.ry = r.simdY }
        i.p0 = d.tiling.tile.simd
        i.p1 = SIMD4(d.tiling.spacing.w, d.tiling.spacing.h, d.tiling.repeatX ? 1 : 0, d.tiling.repeatY ? 1 : 0)
        i.color = SIMD4(1, 1, 1, 1)
        i.meta.x = HMode.gradient.rawValue
        i.meta.w = gradientRecord(g)
        emit(i)
    }

    mutating func image(_ d: HydraImageDraw) {
        if let b = d.blend, b != .normal {
            var plain = d
            plain.blend = nil
            blended(b) { $0.image(plain) }
            return
        }
        guard let cg = resources?.images[d.imageID], cg.width > 0, cg.height > 0 else { scene.stats.skipped += 1; return }
        let opacity = d.opacity ?? 1
        guard opacity > 0, d.dest.w > 0, d.dest.h > 0 else { return }
        let pw = CGFloat(cg.width), ph = CGFloat(cg.height)
        let src = d.src?.cg ?? CGRect(x: 0, y: 0, width: pw, height: ph)
        guard src.width > 0, src.height > 0 else { return }
        let devPerSrc = CGFloat(d.dest.w) * density() / src.width
        let level = HydraTextureCache.level(pixels: CGSize(width: pw, height: ph),
                                            want: CGSize(width: pw * devPerSrc, height: ph * devPerSrc))
        let nearest = ["pixelated", "crispEdges", "crisp-edges", "optimizeSpeed"].contains(d.rendering ?? "")
        let tile: CGRect, area: HydraRoundedRect, rx: Bool, ry: Bool, spacing: HydraSize
        let saved = clip
        if let t = d.tiling {
            tile = t.tile.cg; area = t.area; rx = t.repeatX; ry = t.repeatY; spacing = t.spacing
            if let c = d.clip { clip = addClip(c, space: space, parent: clip) }
        } else {
            tile = d.dest.cg; area = d.clip ?? HydraRoundedRect(rect: d.dest, radii: nil); rx = false; ry = false; spacing = .zero
        }
        defer { clip = saved }
        let b = tileBounds(area: area.rect.cg, tile: tile, repeatX: rx, repeatY: ry)
        guard b.width > 0, b.height > 0, tile.width > 0, tile.height > 0 else { return }
        var i = HInstance()
        i.bounds = SIMD4(b.insetBy(dx: -pad(), dy: -pad()))
        i.shape = area.rect.simd
        if let r = area.radii { i.rx = r.simdX; i.ry = r.simdY }
        i.p0 = SIMD4(tile)
        i.p1 = SIMD4(spacing.w, spacing.h, rx ? 1 : 0, ry ? 1 : 0)
        i.p2 = SIMD4(Float(src.minX / pw), Float(src.minY / ph), Float(src.maxX / pw), Float(src.maxY / ph))
        i.color = SIMD4(opacity, opacity, opacity, opacity)
        i.meta.x = HMode.image.rawValue
        i.meta.w = nearest ? 1 : 0
        // Far images: no upload here. The compile sees the whole document; starting every image's upload pinned them
        // all as "in use" (nothing evictable) and re-uploaded the evicted ones at every new list — a long a social site
        // feed ran out of memory and went white. Frames upload what they draw plus what is near
        // (`HydraMetalPainter.encodeItems`).
        if HydraTextureCache.eagerUploadsLegacy { _ = textures.texture(for: cg, level: level) }
        scene.images.append((cg, level))
        emit(i, tex: .image(cg, level: level))
    }

    // MARK: text

    private mutating func font(_ run: HydraGlyphRun) -> (CTFont, Int)? {
        let key = "\(run.fontID)|\(run.size)|\(run.skew ?? 0)"
        if let f = sizedFonts[key] { return f }
        var base = baseFonts[run.fontID] ?? resources?.fonts[run.fontID]
        if base == nil, let face = faces[run.fontID] {
            base = CTFontCreateWithName(face.postScriptName as CFString, CGFloat(run.size), nil)
        }
        guard let b = base else { return nil }
        baseFonts[run.fontID] = b
        var m = CGAffineTransform(a: 1, b: 0, c: CGFloat(run.skew ?? 0), d: 1, tx: 0, ty: 0)
        let f: CTFont
        if (run.skew ?? 0) == 0, abs(CTFontGetSize(b) - CGFloat(run.size)) < 0.001 {
            // the exact face the layout shaped with (a copy re-derives `opsz` from the size)
            f = b
        } else if (run.skew ?? 0) != 0 {
            f = CTFontCreateCopyWithAttributes(b, CGFloat(run.size), &m, nil)
        } else {
            f = CTFontCreateCopyWithAttributes(b, CGFloat(run.size), nil, nil)
        }
        let out = (f, atlas.faceKey(f))
        sizedFonts[key] = out
        return out
    }

    static let subpixel = ProcessInfo.processInfo.environment["HYDRA_METAL_SUBPIXEL"] == "1"
    /// Device-px font size under which CG positions glyphs on half pixels (11 pt at 3x: half; 11.5: whole).
    static let halfPixelBelow: CGFloat = 34
    /// `HYDRADOM_METAL_GLYPH_NEAREST_LEGACY=1`: glyph origins below 34 px go to the NEAREST quantum (¼ px below 12 px,
    /// ½ px below 34 px, ties down; HydraDOM 6f1443e, the CG painter's old rule). Default: floored to ½ px, which is
    /// what Safari does (0.25-0.54 px off nearest, the browser's visual loop agreed).
    nonisolated static let glyphNearestLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_METAL_GLYPH_NEAREST_LEGACY"] == "1"
        HydraConsole.banner(on, on ? "[HydraMetal] glyph origins: nearest 1/4 px below 12 px, 1/2 px below 34 px (HYDRADOM_METAL_GLYPH_NEAREST_LEGACY=1)"
                 : "[HydraMetal] glyph origins floored to 1/2 px below 34 px (WebKit)")
        return on
    }()

    mutating func glyphRun(_ run: HydraGlyphRun) {
        guard !run.glyphs.isEmpty, run.positions.count >= run.glyphs.count * 2, let (font, face) = font(run) else { return }
        let w = world()
        let aligned = w.isAxisAlignedScaleTranslate
        let dens = density()
        let colorRun = run.hasColorGlyphs == true
        struct Pass { var color: SIMD4<Float>; var dx: Float; var dy: Float; var kind: UInt8; var param: CGFloat; var bold: Bool; var colorGlyphs: Bool }
        var passes: [Pass] = []
        let bold = run.syntheticBold == true
        for sh in (run.shadows ?? []).reversed() where sh.color.a > 0 {
            let sigma = CGFloat(sh.blur / 2) * dens
            passes.append(Pass(color: SIMD4(sh.color), dx: sh.offset.x, dy: sh.offset.y,
                               kind: sigma > 0.05 ? 2 : 0, param: sigma > 0.05 ? sigma : 0, bold: bold, colorGlyphs: false))
        }
        if let f = run.fill, f.a > 0 {
            passes.append(Pass(color: SIMD4(f), dx: 0, dy: 0, kind: 0, param: 0, bold: bold, colorGlyphs: colorRun))
        }
        if let sw = run.strokeWidth, sw > 0, let sc = run.strokeColor, sc.a > 0 {
            passes.append(Pass(color: SIMD4(sc), dx: 0, dy: 0, kind: 1, param: CGFloat(sw) * dens, bold: false, colorGlyphs: false))
        }
        let sx = w.columns.0.x, sy = w.columns.1.y, tx = w.columns.3.x, ty = w.columns.3.y
        let pxSize = CGFloat(run.size) * dens
        for p in passes {
            for gi in run.glyphs.indices {
                let lx = run.origin.x + run.positions[2 * gi] + p.dx
                let ly = run.origin.y + run.positions[2 * gi + 1] + p.dy
                var sub = 0
                var penDev = SIMD2<Float>(0, 0)
                if aligned {
                    let dx = lx * sx + tx, dy = ly * sy + ty
                    // CoreGraphics' glyph placement in an RGBA backing store (UIKit's text, WebKit's
                    // screenshots), measured on the iOS 26 simulator: origins floored to ½ device px
                    // below a ~34 px font size, to whole pixels above it; baselines on whole pixels
                    // (below). `HYDRA_METAL_SUBPIXEL=1` = ¼ px buckets (exact-ish positions).
                    var ix = floor(dx + 1e-4)
                    if Self.subpixel {
                        sub = max(0, min(3, Int(((dx - ix) * 4).rounded(.down))))
                    } else if Self.glyphNearestLegacy, pxSize < Self.halfPixelBelow {
                        // 6f1443e's rule (HYDRADOM_METAL_GLYPH_NEAREST_LEGACY=1): the origin goes to the NEAREST
                        // quantum, ties down — ¼ px below a 12 px glyph, ½ px below 34 px.
                        let q: Float = pxSize < 12 ? 0.25 : 0.5
                        let xq = (dx / q - 0.5).rounded(.up) * q
                        ix = floor(xq + 1e-4)
                        sub = max(0, min(3, Int(((xq - ix) * 4).rounded())))
                    } else if pxSize < Self.halfPixelBelow {
                        sub = max(0, min(1, Int(((dx - ix) * 2).rounded(.down)))) * 2
                    }
                    // the baseline lands on whole pixels, floored in CG's y-up device space = ceil here
                    penDev = SIMD2(ix, (dy - 1e-3).rounded(.up))
                }
                guard let e = atlas.entry(font: font, face: face, glyph: run.glyphs[gi], scale: dens, sub: sub,
                                          kind: p.kind, param: p.param, bold: p.bold, color: p.colorGlyphs) else {
                    if !atlas.overflowed { bigGlyph(font, run.glyphs[gi], x: lx, y: ly, color: p.color) }
                    continue
                }
                if e.empty { continue }
                if p.kind == 0, !p.colorGlyphs, let m = materials[run.fontID],
                   let si = steelInstance(m, run: run, font: font, face: face, glyph: run.glyphs[gi], sharp: e,
                                          sub: sub, penDev: penDev, aligned: aligned, lx: lx, ly: ly,
                                          sx: sx, sy: sy, tx: tx, ty: ty, dens: dens) {
                    emit(si)
                    scene.stats.glyphs += 1
                    continue
                }
                var i = HInstance()
                if aligned {
                    let x0 = (penDev.x + e.origin.x - tx) / sx, y0 = (penDev.y + e.origin.y - ty) / sy
                    i.bounds = SIMD4(x0, y0, e.size.x / sx, e.size.y / sy)
                } else {
                    let d = Float(dens)
                    i.bounds = SIMD4(lx + e.origin.x / d, ly + e.origin.y / d, e.size.x / d, e.size.y / d)
                }
                i.p1 = SIMD4(Float(e.page), aligned ? 1 : 0, 0, 0)
                i.p2 = e.uv
                i.color = p.colorGlyphs ? SIMD4(p.color.w, p.color.w, p.color.w, p.color.w) : p.color
                i.meta.x = p.colorGlyphs ? HMode.colorGlyph.rawValue : HMode.glyph.rawValue
                emit(i)
                scene.stats.glyphs += 1
            }
        }
    }

    /// Mode 12 (splash steel): the sharp glyph for coverage plus a blurred copy whose slope
    /// is the bevel; the material record (`floats`) holds spec colour and shimmer timing.
    private mutating func steelInstance(_ m: HydraSteelMaterial, run: HydraGlyphRun, font: CTFont, face: Int, glyph: CGGlyph,
                                        sharp e: HydraGlyphAtlas.Entry, sub: Int, penDev: SIMD2<Float>, aligned: Bool,
                                        lx: Float, ly: Float, sx: Float, sy: Float, tx: Float, ty: Float,
                                        dens: CGFloat) -> HInstance? {
        let sigma = CGFloat(m.bevel * run.size) * dens
        guard let b = atlas.entry(font: font, face: face, glyph: glyph, scale: dens, sub: sub, kind: 2, param: sigma),
              !b.empty else { return nil }
        let rec: UInt32
        if let r = materialRecords[run.fontID] {
            rec = r
        } else {
            rec = UInt32(scene.floats.count)
            scene.floats.append(m.spec)
            scene.floats.append(SIMD4(m.shimmerDelay, m.shimmerDuration, m.shimmerWidth, m.dark ? 1 : 0))
            scene.floats.append(m.light)
            scene.floats.append(SIMD4(m.edge.x, m.edge.y, 0, 0))
            materialRecords[run.fontID] = rec
        }
        func quad(_ en: HydraGlyphAtlas.Entry) -> SIMD4<Float> {
            if aligned {
                return SIMD4((penDev.x + en.origin.x - tx) / sx, (penDev.y + en.origin.y - ty) / sy, en.size.x / sx, en.size.y / sy)
            }
            let d = Float(dens)
            return SIMD4(lx + en.origin.x / d, ly + en.origin.y / d, en.size.x / d, en.size.y / d)
        }
        var i = HInstance()
        i.bounds = quad(e)
        i.p2 = e.uv
        i.shape = quad(b)
        i.rx = b.uv
        i.ry = m.block
        i.p1 = SIMD4(Float(e.page), aligned ? 1 : 0, Float(b.page), 0)
        i.color = m.lo
        i.p0 = m.hi
        i.meta.x = HMode.steel.rawValue
        i.meta.w = rec
        return i
    }

    /// A glyph too big for the atlas: its outline as a path mask.
    private mutating func bigGlyph(_ font: CTFont, _ glyph: CGGlyph, x: Float, y: Float, color: SIMD4<Float>) {
        guard let outline = CTFontCreatePathForGlyph(font, glyph, nil) else { return }
        // glyph space is y up; flip into the document at the pen
        var t = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: CGFloat(x), ty: CGFloat(y))
        guard let p = outline.copy(using: &t) else { return }
        let a = color.w
        maskFill(p, evenOdd: false, paint: .color(HydraColor(r: a > 0 ? color.x / a : 0, g: a > 0 ? color.y / a : 0,
                                                              b: a > 0 ? color.z / a : 0, a: a)), alpha: 1)
    }

    mutating func decoration(_ d: HydraDecoration) {
        guard d.color.a > 0 else { return }
        func paint(_ color: HydraColor, dx: CGFloat, dy: CGFloat) {
            for r0 in d.rects ?? [] {
                let r = r0.cg.offsetBy(dx: dx, dy: dy)
                if let crs = d.clipRects, !crs.isEmpty {
                    for cr in crs {
                        let x = r.intersection(cr.cg.offsetBy(dx: dx, dy: dy))
                        if !x.isNull, !x.isEmpty { fill(x, color: SIMD4(color), radii: nil) }
                    }
                } else {
                    fill(r, color: SIMD4(color), radii: nil)
                }
            }
            if let p = d.path, !p.isEmpty, let sw = d.strokeWidth, sw > 0 {
                var path = p.cgPath
                if dx != 0 || dy != 0 {
                    var t = CGAffineTransform(translationX: dx, y: dy)
                    path = path.copy(using: &t) ?? path
                }
                if let dash = d.dash, !dash.isEmpty, dash.contains(where: { $0 > 0 }) {
                    path = path.copy(dashingWithPhase: 0, lengths: dash.map { CGFloat($0) })
                }
                let stroked = path.copy(strokingWithWidth: CGFloat(sw), lineCap: .butt, lineJoin: .miter, miterLimit: 10)
                maskFill(stroked, evenOdd: false, paint: .color(color), alpha: 1)
            }
        }
        for sh in (d.shadows ?? []).reversed() where sh.color.a > 0 {
            paint(sh.color, dx: CGFloat(sh.offset.x), dy: CGFloat(sh.offset.y))
        }
        paint(d.color, dx: 0, dy: 0)
    }

    // MARK: vector paths

    mutating func svg(_ v: HydraVectorGraphic) {
        guard v.viewport.w > 0, v.viewport.h > 0 else { return }
        let saved = clip
        clip = addClip(HydraRoundedRect(rect: v.viewport, radii: nil), space: space, parent: clip)
        defer { clip = saved }
        for item in v.items where !item.path.isEmpty {
            let alpha = max(0, min(1, item.opacity ?? 1))
            guard alpha > 0 else { continue }
            let user = item.path.cgPath
            var t = item.transform?.affine ?? .identity
            if let f = item.fill {
                if let p = user.copy(using: &t) { maskFill(p, evenOdd: item.fillEvenOdd == true, paint: f, alpha: alpha) }
            }
            if let st = item.stroke, let sw = item.strokeWidth, sw > 0 {
                var path: CGPath = user
                if let dash = item.dash, !dash.isEmpty, dash.contains(where: { $0 > 0 }) {
                    path = path.copy(dashingWithPhase: CGFloat(item.dashPhase ?? 0), lengths: dash.map { CGFloat($0) })
                }
                let cap: CGLineCap = item.lineCap == "round" ? .round : item.lineCap == "square" ? .square : .butt
                let join: CGLineJoin = item.lineJoin == "round" ? .round : item.lineJoin == "bevel" ? .bevel : .miter
                let stroked = path.copy(strokingWithWidth: CGFloat(sw), lineCap: cap, lineJoin: join,
                                        miterLimit: CGFloat(item.miterLimit ?? 4))
                if let p = stroked.copy(using: &t) { maskFill(p, evenOdd: false, paint: st, alpha: alpha) }
            }
        }
    }

    mutating func maskPath(_ p: CGPath, evenOdd: Bool, paint: HydraPaint, alpha: Float) {
        maskFill(p, evenOdd: evenOdd, paint: paint, alpha: alpha)
    }

    /// Fills `path` (local coordinates) through a CoreGraphics coverage mask rasterised on
    /// the device-pixel grid, coloured on the GPU (colour or gradient).
    mutating func maskFill(_ path: CGPath, evenOdd: Bool, paint: HydraPaint, alpha: Float) {
        var bbox = path.boundingBoxOfPath
        guard !bbox.isNull, !bbox.isEmpty || bbox.width > 0 || bbox.height > 0, bbox.minX.isFinite, bbox.minY.isFinite else { return }
        // keep rasters bounded: never wider than the scrollable document (+ a screen)
        let limit = CGRect(x: -scene.viewport.width, y: -scene.viewport.height,
                           width: max(scene.documentSize.width, scene.viewport.width) + 2 * scene.viewport.width,
                           height: max(scene.documentSize.height, scene.viewport.height) + 2 * scene.viewport.height)
        if space == 2 { bbox = bbox.intersection(limit) }
        guard !bbox.isNull, bbox.width > 0, bbox.height > 0 else { return }
        let w = world()
        let aligned = w.isAxisAlignedScaleTranslate
        var dens = density()
        // device-pixel raster rect
        var sxx = CGFloat(w.columns.0.x), syy = CGFloat(w.columns.1.y)
        var tx = CGFloat(w.columns.3.x), ty = CGFloat(w.columns.3.y)
        if !aligned { sxx = dens; syy = dens; tx = 0; ty = 0 }
        var dev = CGRect(x: bbox.minX * sxx + tx, y: bbox.minY * syy + ty, width: bbox.width * sxx, height: bbox.height * syy).standardized
        var shrink: CGFloat = 1
        let maxSide: CGFloat = 4096
        if dev.width > maxSide || dev.height > maxSide {
            shrink = min(maxSide / max(dev.width, 1), maxSide / max(dev.height, 1))
            dens *= shrink
            sxx *= shrink; syy *= shrink; tx *= shrink; ty *= shrink
            dev = CGRect(x: bbox.minX * sxx + tx, y: bbox.minY * syy + ty, width: bbox.width * sxx, height: bbox.height * syy).standardized
        }
        let x0 = floor(dev.minX) - 1, y0 = floor(dev.minY) - 1
        let x1 = ceil(dev.maxX) + 1, y1 = ceil(dev.maxY) + 1
        let pw = Int(x1 - x0), ph = Int(y1 - y0)
        guard pw > 0, ph > 0, pw <= 8192, ph <= 8192 else { return }
        var hasher = Hasher()
        path.applyWithBlock { el in
            hasher.combine(el.pointee.type.rawValue)
            let n: Int
            switch el.pointee.type {
            case .moveToPoint, .addLineToPoint: n = 1
            case .addQuadCurveToPoint: n = 2
            case .addCurveToPoint: n = 3
            default: n = 0
            }
            for k in 0..<n { hasher.combine(el.pointee.points[k].x); hasher.combine(el.pointee.points[k].y) }
        }
        hasher.combine(evenOdd); hasher.combine(x0); hasher.combine(y0); hasher.combine(pw); hasher.combine(ph)
        hasher.combine(sxx); hasher.combine(syy); hasher.combine(tx.truncatingRemainder(dividingBy: 1))
        hasher.combine(ty.truncatingRemainder(dividingBy: 1))
        let key = hasher.finalize()
        let (fsx, fsy, ftx, fty) = (sxx, syy, tx, ty)
        guard let tex = textures.mask(key: key, make: {
            HydraTextureCache.rasterize(width: pw, height: ph) { ctx in
                ctx.translateBy(x: -x0 + ftx, y: -y0 + fty)
                ctx.scaleBy(x: fsx, y: fsy)
                ctx.addPath(path)
                ctx.fillPath(using: evenOdd ? .evenOdd : .winding)
            }
        }) else { return }
        scene.stats.masks += 1
        var i = HInstance()
        i.bounds = SIMD4(Float((x0 - tx) / sxx), Float((y0 - ty) / syy), Float(CGFloat(pw) / sxx), Float(CGFloat(ph) / syy))
        i.p2 = SIMD4(0, 0, 1, 1)
        i.meta.x = HMode.mask.rawValue
        switch paint {
        case .color(let c):
            guard c.a > 0 else { return }
            i.color = SIMD4(c, alpha: alpha)
        case .gradient(let g):
            i.color = SIMD4(alpha, alpha, alpha, alpha)
            i.meta.w = gradientRecord(g)
        }
        emit(i, tex: .mask(tex))
    }
}

/// A 4×5 colour matrix (CSS filter functions, Filter Effects 1 §13) on unpremultiplied
/// RGBA; stored as 5 float4: the r, g, b, a rows' first four columns, then the offsets.
struct ColorMatrix {
    var m: [Float]   // 20, row-major 4×5

    static let identity = ColorMatrix(m: [1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0])

    init(m: [Float]) { self.m = m }

    init?(filter f: HydraFilter) {
        switch f {
        case .brightness(let v): self.init(m: [v, 0, 0, 0, 0, 0, v, 0, 0, 0, 0, 0, v, 0, 0, 0, 0, 0, 1, 0])
        case .contrast(let v):
            let o = 0.5 - 0.5 * v
            self.init(m: [v, 0, 0, 0, o, 0, v, 0, 0, o, 0, 0, v, 0, o, 0, 0, 0, 1, 0])
        case .opacity(let v): self.init(m: [1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, max(0, min(1, v)), 0])
        case .invert(let v):
            let k = max(0, min(1, v))
            self.init(m: [1 - 2 * k, 0, 0, 0, k, 0, 1 - 2 * k, 0, 0, k, 0, 0, 1 - 2 * k, 0, k, 0, 0, 0, 1, 0])
        case .grayscale(let v):
            let a = 1 - max(0, min(1, v))
            self.init(m: [0.2126 + 0.7874 * a, 0.7152 - 0.7152 * a, 0.0722 - 0.0722 * a, 0, 0,
                          0.2126 - 0.2126 * a, 0.7152 + 0.2848 * a, 0.0722 - 0.0722 * a, 0, 0,
                          0.2126 - 0.2126 * a, 0.7152 - 0.7152 * a, 0.0722 + 0.9278 * a, 0, 0,
                          0, 0, 0, 1, 0])
        case .sepia(let v):
            let a = 1 - max(0, min(1, v))
            self.init(m: [0.393 + 0.607 * a, 0.769 - 0.769 * a, 0.189 - 0.189 * a, 0, 0,
                          0.349 - 0.349 * a, 0.686 + 0.314 * a, 0.168 - 0.168 * a, 0, 0,
                          0.272 - 0.272 * a, 0.534 - 0.534 * a, 0.131 + 0.869 * a, 0, 0,
                          0, 0, 0, 1, 0])
        case .saturate(let s):
            self.init(m: [0.213 + 0.787 * s, 0.715 - 0.715 * s, 0.072 - 0.072 * s, 0, 0,
                          0.213 - 0.213 * s, 0.715 + 0.285 * s, 0.072 - 0.072 * s, 0, 0,
                          0.213 - 0.213 * s, 0.715 - 0.715 * s, 0.072 + 0.928 * s, 0, 0,
                          0, 0, 0, 1, 0])
        case .hueRotate(let deg):
            let a = deg * .pi / 180, c = cos(a), s = sin(a)
            self.init(m: [0.213 + c * 0.787 - s * 0.213, 0.715 - c * 0.715 - s * 0.715, 0.072 - c * 0.072 + s * 0.928, 0, 0,
                          0.213 - c * 0.213 + s * 0.143, 0.715 + c * 0.285 + s * 0.140, 0.072 - c * 0.072 - s * 0.283, 0, 0,
                          0.213 - c * 0.213 - s * 0.787, 0.715 - c * 0.715 + s * 0.715, 0.072 + c * 0.928 + s * 0.072, 0, 0,
                          0, 0, 0, 1, 0])
        default: return nil
        }
    }

    /// self ∘ other (other applied first).
    static func * (a: ColorMatrix, b: ColorMatrix) -> ColorMatrix {
        var out = [Float](repeating: 0, count: 20)
        for r in 0..<4 {
            for c in 0..<5 {
                var v: Float = c == 4 ? a.m[r * 5 + 4] : 0
                for k in 0..<4 { v += a.m[r * 5 + k] * b.m[k * 5 + c] }
                out[r * 5 + c] = v
            }
        }
        return ColorMatrix(m: out)
    }

    var rows: [SIMD4<Float>] {
        [SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[5], m[6], m[7], m[8]), SIMD4(m[10], m[11], m[12], m[13]),
         SIMD4(m[15], m[16], m[17], m[18]), SIMD4(m[4], m[9], m[14], m[19])]
    }
}

/// The splash's brushed stainless steel (mode 12): tones for the appearance, the light,
/// the text block the shimmer crosses, and the shimmer's timing.
struct HydraSteelMaterial {
    var lo: SIMD4<Float>
    var hi: SIMD4<Float>
    var spec: SIMD4<Float>
    /// light position in block units (x, y, z) and specular strength
    var light: SIMD4<Float> = SIMD4(0.22, -0.35, 0.85, 0.42)
    var dark: Bool
    /// the whole text block (local coordinates): the shimmer runs over its diagonal
    var block: SIMD4<Float>
    var bevel: Float               // blur σ of the bevel as a share of the font size
    /// the rim band over the bevel's height field (smoothstep lo, hi): a narrower band = a sharper rim
    var edge: SIMD2<Float> = SIMD2(0.30, 0.92)
    var shimmerDelay: Float
    var shimmerDuration: Float
    var shimmerWidth: Float
}
