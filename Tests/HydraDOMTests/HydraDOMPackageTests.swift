import XCTest
@testable import HydraDOM

/// The package imports as its own module and runs parse → cascade → layout. Painting is checked in the demo app
/// (Packages/HydraDOM/Demo). Run hosted in the demo app: `xcodegen` in Demo/, then the HydraDOMDemo scheme's test.
@MainActor
final class HydraDOMPackageTests: XCTestCase {
    static let html = """
        <style>
          body { margin: 16px; font-family: -apple-system; }
          h1 { color: rebeccapurple; margin: 0 0 8px; }
          .card { background: #eef; border: 2px solid #88f; border-radius: 12px; padding: 12px; }
        </style>
        <h1>Hello from HydraDOM</h1>
        <div class="card"><p>Rendered natively by the HydraDOM package. No WebView.</p></div>
        """

    /// Objects are kept alive for the life of the test process. Freeing a MainActor-isolated class (its deinit goes
    /// through the runtime's `swift_task_deinitOnExecutor`) aborts with "pointer being freed was not allocated"
    /// inside XCTest's task-local scope, even on the main thread (seen 2026-12-22 on HydraStaticHost). The same frees
    /// happen all the time in the app with no such scope. Layout's own helper classes are `nonisolated` (they are
    /// made and freed on the layout thread), so a layout no longer queues deinit jobs onto the main thread.
    static var keepAlive: [Any] = []

    func testStaticPagePipelineLaysOutTheDocument() throws {
        let page = HydraStaticPage.render(html: Self.html, baseURL: URL(string: "https://example.com/")!,
                                          size: CGSize(width: 390, height: 844))
        Self.keepAlive.append(page)
        var h1: HNode?
        var card: HNode?
        page.document.forEachInTreeOrder {
            if $0.tagName == "h1" { h1 = $0 }
            if $0.attributeValue("class") == "card" { card = $0 }
        }
        let heading = try XCTUnwrap(page.rects[try XCTUnwrap(h1).id])
        let box = try XCTUnwrap(page.rects[try XCTUnwrap(card).id])
        XCTAssertEqual(heading.minX, 16, accuracy: 0.5, "body margin from the <style> sheet")
        XCTAssertGreaterThan(heading.height, 20)
        XCTAssertEqual(box.width, 390 - 32, accuracy: 0.5)
        XCTAssertGreaterThan(box.minY, heading.maxY)
    }
}
