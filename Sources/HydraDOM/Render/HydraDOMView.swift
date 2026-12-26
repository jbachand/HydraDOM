#if canImport(UIKit) && !os(watchOS)
import SwiftUI
import UIKit

// MARK: - HydraDOMView: the package's first public entry point (2026-12-22)
//
// Renders one HTML document natively with HydraDOM: parse (the JeffJS-derived HTML parser), cascade (`StyleResolver`,
// the document's `<style>` sheets), layout (`CSSLayoutEngine`) and paint (`HydraRendererView`). It runs no scripts and
// fetches nothing yet (no `<link>` sheets, no images over the network); the browser keeps its own pipeline
// (`PageEngine`). Next steps live in ("Package").
//
//   import HydraDOM
//   HydraDOMView(html: "<h1>Hello</h1>", baseURL: URL(string: "https://example.com/")!)

/// A static HTML document rendered by HydraDOM.
public struct HydraDOMView: View {
    let html: String
    let baseURL: URL
    let colorScheme: CSSViewport.ColorScheme

    public init(html: String, baseURL: URL, dark: Bool = false) {
        self.html = html
        self.baseURL = baseURL
        self.colorScheme = dark ? .dark : .light
    }

    public var body: some View {
        GeometryReader { geo in
            let page = HydraStaticPage.render(html: html, baseURL: baseURL,
                                              size: geo.size, colorScheme: colorScheme)
            ScrollView {
                HydraRendererView(host: page.host, document: page.document, styleMap: page.styles, rects: page.rects,
                                  hints: page.hints, baseURL: baseURL, viewport: page.viewport, renderToken: 0,
                                  onNavigate: { _ in })
                    .frame(width: geo.size.width)
            }
        }
    }
}

/// One synchronous parse → cascade → layout of a static document (`HydraDOMView`).
@MainActor
struct HydraStaticPage {
    let document: HNode
    let styles: [UUID: ResolvedStyle]
    let rects: [UUID: CGRect]
    let hints: RendererLayoutHints
    let viewport: CSSViewport
    let host: HydraStaticHost
    /// Owns the tree `document` lives in (Just's tree; nil for JeffJS's).
    let treeOwner: AnyObject?

    static func render(html: String, baseURL: URL, size: CGSize,
                       colorScheme: CSSViewport.ColorScheme = .light) -> HydraStaticPage {
        let parsed = HydraParse.parse(html, scriptingEnabled: false)
        let document = parsed.document
        let viewport = CSSViewport(width: max(1, Double(size.width)), height: max(1, Double(size.height)),
                                   colorScheme: colorScheme, devicePixelRatio: Double(UIScreen.main.scale))
        let styles = cascade(document: document, baseURL: baseURL, viewport: viewport, linkedSheets: [:])
        let layout = CSSLayoutEngine.computeLayoutSynchronously(
            root: document, styleMap: styles, viewport: viewport, textMeasurer: CoreTextMeasurer(),
            threadName: "HydraStaticPage.layout")
        return HydraStaticPage(document: document, styles: styles, rects: layout.rects,
                               hints: RendererLayoutHints(layout), viewport: viewport, host: HydraStaticHost(),
                               treeOwner: parsed.owner)
    }

    /// The document's sheets in tree order (`<style>` text and the fetched text of each `<link rel=stylesheet>`,
    /// by absolute URL, each preceded by its fetched `@import`s), then the cascade. A sheet or import whose media
    /// list does not match `viewport` is left out (`HydraSheetImports.mediaMatches`).
    nonisolated static func cascade(document: HNode, baseURL: URL, viewport: CSSViewport,
                        linkedSheets: [URL: String]) -> [UUID: ResolvedStyle] {
        let sheets = self.sheets(document: document, baseURL: baseURL, viewport: viewport, linkedSheets: linkedSheets)
        let resolver = StyleResolver(stylesheets: CSSStyleSheetCollection(sheets: sheets), viewport: viewport)
        return resolver.resolveAll(root: document)
    }

    /// The document's sheets in cascade order: `<style>` and fetched `<link>` sheets in tree order, each preceded by
    /// its `@import`s (when fetched into `linkedSheets`); a `media` list that does not match the viewport is left out.
    nonisolated static func sheets(document: HNode, baseURL: URL, viewport: CSSViewport,
                                   linkedSheets: [URL: String]) -> [CSSStyleSheet] {
        var sheets: [CSSStyleSheet] = []
        var seen = Set<URL>()
        // A sheet's `@import`s (fetched into `linkedSheets` by HydraPage) cascade just before its own rules.
        func addImports(of css: String, base: URL, depth: Int) {
            guard depth < HydraSheetImports.maxDepth else { return }
            for (u, media) in HydraSheetImports.importsWithMedia(in: css, base: base) {
                guard HydraSheetImports.mediaMatches(media, viewport: viewport),
                      let text = linkedSheets[u], seen.insert(u).inserted else { continue }
                addImports(of: text, base: u, depth: depth + 1)
                sheets.append(CSSParser.parse(text, sourceURL: u))
            }
        }
        document.forEachInTreeOrder { node in
            if node.tagName == "style" || node.tagName == "link",
               !HydraSheetImports.mediaMatches(node.attributeValue("media"), viewport: viewport) { return }
            if node.tagName == "style" {
                let text = CSSOMSheetOverrides.cssText(ofStyleElement: node)
                if !linkedSheets.isEmpty { addImports(of: text, base: baseURL, depth: 0) }
                sheets.append(CSSParser.parse(text, sourceURL: baseURL))
            } else if node.tagName == "link", let href = node.attributeValue("href"),
                      let url = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: baseURL)?.absoluteURL,
                      let text = linkedSheets[url], seen.insert(url).inserted {
                addImports(of: text, base: url, depth: 0)
                sheets.append(CSSParser.parse(text, sourceURL: url))
            }
        }
        // The document's `adoptedStyleSheets` cascade after its own sheets (PageEngine's sheet order,
        // `HYDRADOM_ADOPTED_SHEETS_LEGACY=1` = left out).
        if !adoptedSheetsLegacy {
            sheets.append(contentsOf: CSSOMSheetOverrides.shared.adoptedSheets(in: document).map { $0.parse() })
        }
        return sheets
    }
    nonisolated static let adoptedSheetsLegacy = ProcessInfo.processInfo.environment["HYDRADOM_ADOPTED_SHEETS_LEGACY"] == "1"
}

/// The page host of a static document: no script, so input and paint reports go nowhere.
@MainActor
final class HydraStaticHost: HydraPageHost {
    /// Where the renderer's tree writes run (`HydraPageHost.treeWriter`): nil = inline on main; `HydraPage` sets the
    /// page thread while its render pass lives there (stage 2).
    var treeWriter: ((@escaping @Sendable () -> Void) -> Void)?
    func handleRendererTap(node: HNode, at point: CGPoint, completion: ((Bool) -> Void)?) { completion?(false) }
    func handleRendererTextInput(node: HNode, key: String?, code: String?, data: String?, inputType: String?,
                                 value: String, selectionAfterEdit: NSRange?) -> Bool { false }
    func handleRendererTextSelection(node: HNode, range: NSRange, value: String, initial: Bool) {}
    func handleRendererFocusChange(node: HNode, focused: Bool) {}
    func handleRendererScroll(offset visualTop: CGPoint) {}
    func handleRendererElementScroll(node: HNode, offset: CGPoint) {}
    func handleRendererTouchPhase(node: HNode, phase: Int, at point: CGPoint) {}
    /// `HydraPage` sets it: an image decoded (relayout when its box was laid out without its pixels).
    var onImageDecoded: ((HNode) -> Void)?
    func handleImageDidDecode(node: HNode, eventKey: String?) { onImageDecoded?(node) }
    func handlePageScale(_ scale: CGFloat, fit: CGFloat) {}
    func hydraDidPaint(document: HNode, rects: [UUID: CGRect]?, viewportSize: CGSize, scroll: CGPoint) {}
    var reportsTextSelection: Bool { false }
    var extendsUnderBottomChrome: Bool { HydraRenderView.packageHostsCoverBottomSafeArea }
    func hydraWillShowNewDocument() {}
}
#endif
