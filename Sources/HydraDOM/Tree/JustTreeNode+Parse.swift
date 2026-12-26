import Foundation
import Just

/// A detached document parsed from `html` into `HNode.factoryTree` (the page's tree once a page is parsed), held by
/// that tree until it goes away or the node is released (see DOM/HNode.swift for JeffJS's version).
nonisolated public func hparseDocument(_ html: String, scriptingEnabled: Bool = false) -> HNode {
    let tree = HNode.factoryTree
    return HNode(tree: tree, id: tree.parseDetachedDocument(html, scriptingEnabled: scriptingEnabled))
}
