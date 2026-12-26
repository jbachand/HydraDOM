// JustTreeNode+Host.swift — page scripts (Just) see an `HNode` as a `JustHostNode`. Glue code crosses with
// `node.host` and `hnode(host:)` only, as in the app (DOM/HNode.swift), where a DOMNode is its own host object.
// Here the host object is the tree's `JustLiveHostNode` for the node (Just's API/LiveTreeHost.swift): one object
// per live node, so `===` holds across calls. It keeps the node alive while it lives.

import Just

nonisolated extension HNode {
    /// The node's host object. A node that is gone gets a placeholder that answers like an empty, parentless node
    /// (not cached, not `===` to anything, and `hnode(host:)` maps it to nil).
    public var host: JustHostNode { tree.hostNode(for: lid) ?? JustLiveHostNode.placeholder(in: tree) }
}

/// The `HNode` behind a host object of a `JustLiveTree`; nil for nil, a placeholder, or another host type.
nonisolated public func hnode(host: JustHostNode?) -> HNode? {
    guard let h = host as? JustLiveHostNode, !h.id.isNone else { return nil }
    return HNode(tree: h.tree, id: h.id)
}
