// A text control edits through a native view above the painted page. Later opaque page
// backgrounds can cover that control while the document deliberately keeps it focused.
import CoreGraphics

nonisolated struct HydraEditorCoverage {
    let nodeID: String
    let generation: Int
    private struct Cover {
        var rect: CGRect
        var scopes: [HydraCommand]
    }
    private var covers: [Cover] = []

    init(list: HydraDisplayList, nodeID: String) {
        self.nodeID = nodeID
        generation = list.generation
        var scopes: [HydraCommand] = []
        var afterField = false
        for command in list.commands {
            switch command {
            case .beginLayer, .beginScroller: scopes.append(command)
            case .endLayer, .endScroller: _ = scopes.popLast()
            case .hitRegion(let hit) where hit.nodeID == nodeID:
                afterField = true
                covers.removeAll(keepingCapacity: true)
            case let .fillRect(rect, color, radii) where afterField && color.a == 1:
                let interior = Self.interior(rect, radii)
                if !interior.isEmpty { covers.append(Cover(rect: interior, scopes: scopes)) }
            default: break
            }
        }
    }

    // Restrict rounded rectangles to an interior band. Complex clip paths, masks and
    // translucent layers do not prove the editor is fully hidden.
    private static func interior(_ rect: HydraRect, _ radii: HydraCornerRadii?) -> CGRect {
        guard let radii, !radii.isZero else { return rect.cg }
        let top = CGFloat(max(radii.topLeft.h, radii.topRight.h))
        let bottom = CGFloat(max(radii.bottomLeft.h, radii.bottomRight.h))
        let box = rect.cg
        guard top + bottom < box.height else { return .null }
        return CGRect(x: box.minX, y: box.minY + top, width: box.width, height: box.height - top - bottom)
    }

    func obscures(_ target: CGRect, offset: CGPoint, scrollers: [String: CGPoint]) -> Bool {
        guard !target.isEmpty else { return false }
        return covers.reversed().contains { cover in
            var rect = target
            var inDocumentSpace = true
            for scope in cover.scopes {
                switch scope {
                case .beginLayer(let layer):
                    guard !layer.needsOffscreen, layer.backfaceHidden != true else { return false }
                    if layer.fixed == true {
                        guard inDocumentSpace else { return false }
                        rect = rect.offsetBy(dx: -offset.x, dy: -offset.y)
                        inDocumentSpace = false
                    }
                    if let sticky = layer.sticky {
                        let scroll = sticky.scrollerID.map { scrollers[$0] ?? .zero } ?? offset
                        let shift = sticky.translation(scroll: scroll)
                        rect = rect.offsetBy(dx: -shift.width, dy: -shift.height)
                        inDocumentSpace = false
                    }
                    if let t = layer.transform, !t.isIdentity {
                        guard t.isAffine else { return false }
                        let m = t.affine
                        guard abs(m.a * m.d - m.b * m.c) > 1e-12 else { return false }
                        rect = rect.applying(m.inverted())
                        inDocumentSpace = false
                    }
                    if let clip = layer.clip {
                        switch clip {
                        case .rect(let box): guard box.cg.contains(rect) else { return false }
                        case .roundedRect(let box):
                            guard Self.interior(box.rect, box.radii).contains(rect) else { return false }
                        default: return false
                        }
                    }
                case .beginScroller(let scroller):
                    guard Self.interior(scroller.frame.rect, scroller.frame.radii).contains(rect) else { return false }
                    let scroll = scrollers[scroller.nodeID] ?? scroller.offset.cg
                    rect = rect.offsetBy(dx: scroll.x, dy: scroll.y)
                    inDocumentSpace = false
                default: return false
                }
            }
            return cover.rect.contains(rect)
        }
    }
}
