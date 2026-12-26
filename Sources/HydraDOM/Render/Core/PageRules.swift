import Foundation
import CoreGraphics

// Page rules shared by every page engine (moved out of `ScriptEngine` 2026-12-22, HydraDOM package split): the image
// event keys, the early image fetch hook, the unload budgets, `matchMedia`'s evaluator and the tap outcome.
// `ScriptEngine` keeps forwarding members with the old names; Just pages (JustLab/) call these.

/// What a real tap left for the host to do (`ScriptEngine.dispatchTap`, `JustPageInput.tap`).
nonisolated struct PageTapOutcome: Sendable {
    /// The click was not canceled and the page did not already run its activation behavior.
    var allowsHostDefault: Bool
    /// The link the click's activation behavior follows (resolved against the document base,
    /// read at the click): the host navigates to it. nil = no link to follow.
    var link: String?
    /// The link's `target` attribute ("" when absent).
    var linkTarget: String = ""
    /// The click ran its default action in the page (a form submission, a `javascript:` link).
    var activatedByPage = false
}

nonisolated enum PageRules {
    /// Hook: the `<img>`s to fetch, the document URL, and the callback that reports each one's result
    /// (natural size in CSS px, or nil = failed) — called on any thread; the page engine stamps the natural
    /// size and fires `load` / `error` on the page thread, as WebKit does for every image with a source,
    /// painted or not. Set by `ImageEarlyFetch.install`.
    nonisolated(unsafe) static var onImageCandidates: (([HNode], URL?, @escaping @Sendable (HNode, CGSize?, String) -> Void) -> Void)?

    /// An `<img>`'s source key: the attributes that pick its resource.
    static func imageSourceKey(_ node: HNode) -> String {
        let attributes = node.attributes
        return ["src", "srcset", "sizes", "crossorigin", "referrerpolicy"]
            .map { attributes[$0] ?? "" }.joined(separator: "\u{1}")
    }

    /// One `load` / `error` per source and selected URL.
    static func imageEventKey(_ node: HNode, sourceKey: String? = nil, selectedURL: URL? = nil) -> String {
        let attributes = node.attributes
        let selected = selectedURL?.absoluteString ?? attributes["__currentsrc"] ?? attributes["data-rn-current-src"] ?? ""
        return (sourceKey ?? imageSourceKey(node)) + "\u{1}" + selected
    }

    /// Cap of the unload steps' script time (ms, `HYDRADOM_UNLOAD_BUDGET_MS`, default 300): a hung
    /// handler is interrupted and the navigation goes on. Every dispatch after the budget is
    /// spent still gets `unloadEventFloor` (a `pagehide` beacon after a hung `beforeunload`).
    static let unloadBudget: CFTimeInterval = {
        let ms = Double(ProcessInfo.processInfo.environment["HYDRADOM_UNLOAD_BUDGET_MS"] ?? "") ?? 300
        return max(10, ms) / 1000
    }()
    static let unloadEventFloor: CFTimeInterval = 0.05
    /// `HYDRADOM_PAGE_LIFECYCLE=0`: no unload steps and no visibility changes (A/B: the old behaviour).
    static let pageLifecycleEnabled = ProcessInfo.processInfo.environment["HYDRADOM_PAGE_LIFECYCLE"] != "0"

    /// `matchMedia()`'s answer from the native Media Queries 4 evaluator (`CSSParser.parseMediaQueryList`),
    /// with the page's viewport values.
    static func matchMedia(_ query: String, width: Double, height: Double, dpr: Double,
                           dark: Bool, reducedMotion: Bool) -> Bool {
        let viewport = CSSViewport(width: width, height: height, colorScheme: dark ? .dark : .light,
                                   prefersReducedMotion: reducedMotion, devicePixelRatio: dpr)
        let queries = CSSParser.parseMediaQueryList(query)
        return queries.isEmpty || queries.contains { $0.matches(viewport) }
    }
}
