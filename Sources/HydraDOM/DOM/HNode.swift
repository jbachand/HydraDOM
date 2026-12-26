import Foundation
import Just

// MARK: - HNode: the node the renderer reads
//
// CSS, Style, Layout, HydraDOM, Network and WebGL name the document's nodes `HNode`, never `DOMNode`, so the same
// files render either tree:
//
//  * the browser app (no condition): `HNode` IS JeffJS's `DOMNode` (a typealias: same code, same speed);
//  * `HYDRADOM_NODE_PROBE` (HydraDOM package only, a checking build): `HNodeProbe`, a struct that forwards to a
//    `DOMNode` (DOM/HNodeProbe.swift). It runs like the app but has value semantics, so code that still relies on
//    object identity (`===`, `weak`, `ObjectIdentifier`, `AnyObject`) does not compile;
//  * `HYDRADOM_JUST_TREE` (HydraDOM package): a handle into Just's node store (the package's JustTree folder).
//
// The interface is HNodeProbe's member list: anything the renderer calls on a node is declared there, and the Just
// tree's node provides the same members. Rules for renderer code:
//
//  1. Name the type `HNode` (`[HNode]`, `HNode?`, `[HNodeKey: …]`). Statics too: `HNode.selectorEpoch`.
//  2. Compare with `==` / `!=`, never `===` / `!==`.
//  3. Key by `node.id` (a UUID, stable for the node's life) or `node.hkey`, never `ObjectIdentifier(node)`.
//  4. A reference that must not keep a node alive is `@HWeakRef var node: HNode?`, never `weak var`.
//  5. Holding an `HNode` does not promise the node is still in a tree, or (Just tree) still exists: a node that is
//     gone answers like an empty, parentless node.

// `HNode`, `HNodeKey`, `HWeakRef` come from the package's JustTree folder.

