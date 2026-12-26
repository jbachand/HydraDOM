import Foundation
import Just

// MARK: - HydraParse: which HTML parser builds a HydraDOM page's tree (Just-tree trial, 2026-12-23)
//
// Compiled in every configuration (the app's Debug has no HYDRADOM_ENGINE_JUST); only Just's parser path needs it.
//
// Step 1 of moving the package onto Just's own DOM: the tree is still a `DOMNode` document, but it can be built by
// Just's WHATWG parser (`JustHostHTML.parseDocument`, which parses into Just's arena and rebuilds the result with the
// host document's factories) instead of JeffJS's `HTMLParser`. `HYDRADOM_PARSER=just` selects Just's parser in
// `HydraPage`; the default stays `jeffjs` until the trees match (`TreeParityTests`). Prints `[HydraParse]` with
// `HYDRADOM_PAGE_DEBUG=1`.
nonisolated enum HydraParse {
    enum Parser: String { case jeffjs, just }

    static let selected: Parser = Parser(rawValue: ProcessInfo.processInfo.environment["HYDRADOM_PARSER"] ?? "") ?? .jeffjs

    /// A parsed page: the renderer's document node and whatever owns the tree (Just's tree: the `JustLiveTree`, which
    /// must outlive every `HNode` taken from it; JeffJS's tree: nil, the document node owns its subtree).
    struct Parsed {
        let document: HNode
        let owner: AnyObject?
    }

    /// The page document. Just's tree (`HYDRADOM_JUST_TREE`): a fresh `JustLiveTree`, which also becomes
    /// `HNode.factoryTree` (generated boxes and anonymous layout nodes live in the page's tree). Otherwise `document`.
    static func parse(_ html: String, scriptingEnabled: Bool) -> Parsed {
        let tree = JustLiveTree()
        let doc = tree.parseDocument(html, scriptingEnabled: scriptingEnabled, declarativeShadowRoots: true)
        HNode.factoryTree = tree
        if debug { print("[HydraParse] Just tree: \(tree.liveNodeCount) nodes") }
        return Parsed(document: HNode(tree: tree, id: doc), owner: tree)
    }

    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_DEBUG"] == "1"

}

/// The tree measurement compares JeffJS's DOMNode with Just's store; a Just-tree build has no DOMNode.
nonisolated public enum HydraTreeTrial {
    public static func measure(dir: URL, runs: Int = 5) { print("TREE unavailable in a Just-tree build"); print("TREE done") }
}
