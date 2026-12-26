#if canImport(UIKit) && !os(watchOS)
import Foundation

// MARK: - Web font arrivals relayout stream pages (2026-12-25, a browser app parity)
//
// The browser sets `WebFontRegistry.fontDidLoad` (renderengine.swift `installPageWideHooks`): a downloaded `@font-face`
// changes text metrics, so the JS layout is marked dirty and a relayout + repaint runs (no re-cascade; the layout memo
// is dropped by its recorded font generation). Nothing in HydraDOM set the hook, so on a stream page a face that landed
// after the first layout was only picked up by the next DOM change: text kept the fallback face's widths and line
// breaks (and the display list was rebuilt with the new face over the old boxes). Every live stream page that loads
// network content registers here; one arrival burst (the registry coalesces them, 60 ms) relayouts each.
//   HYDRADOM_STREAM_FONT_RELAYOUT_LEGACY=1   no relayout when a face arrives (old)
//   HYDRADOM_STREAM_FONT_DEBUG=1             `[HydraStreamFonts]` line per arrival burst
//   HYDRADOM_STREAM_FONT_FULL_LEGACY=1       an arrival is a host change with no node: full layout every burst (old;
//                                            now full only when the layout generation moved, as the browser app)

@MainActor
enum HydraStreamFonts {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_FONT_RELAYOUT_LEGACY"] == "1"
        if on { print("[HydraStreamFonts] web fonts do not relayout stream pages (HYDRADOM_STREAM_FONT_RELAYOUT_LEGACY=1)") }
        return on
    }()
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_FONT_DEBUG"] == "1"
    static let fullLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_FONT_FULL_LEGACY"] == "1"
        if on { print("[HydraStreamFonts] each arrival lays the page out in full (HYDRADOM_STREAM_FONT_FULL_LEGACY=1)") }
        return on
    }()

    private final class Weak { weak var page: HydraStreamPage?; init(_ p: HydraStreamPage) { page = p } }
    private static var pages: [Weak] = []
    private static var installed = false

    /// A stream page that may use web fonts: relayout it when faces arrive.
    static func register(_ page: HydraStreamPage) {
        guard !legacy else { return }
        pages.removeAll { $0.page == nil || $0.page === page }
        pages.append(Weak(page))
        guard !installed else { return }
        installed = true
        // The browser app sets its own hook; the package has no other owner of it.
        WebFontRegistry.shared.fontDidLoad = { fontsArrived() }
    }

    private static func fontsArrived() {
        pages.removeAll { $0.page == nil }
        if debug { print("[HydraStreamFonts] faces arrived (layout generation \(WebFontRegistry.layoutGenerationNow)): relayout \(pages.count) page(s)") }
        // The browser app (`installPageWideHooks` "webFont2"): an arrival only marks the layout dirty; the relayout is
        // full only when a laid-out family list now picks another face (`WebFontRegistry.layoutGeneration` vs the
        // base's, `full(fonts)`). It was a host change with no node (`full(host)`): every arrival burst laid the whole
        // page out, even for a face no text uses (a media site: a 140 ms forced flush inside hydration).
        // `HYDRADOM_STREAM_FONT_FULL_LEGACY=1` = old.
        for w in pages {
            if fullLegacy { w.page?.markDirtyFromHost() } else { w.page?.markDirtyForFonts() }
        }
    }
}
#endif
