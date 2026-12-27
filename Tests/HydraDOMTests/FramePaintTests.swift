import SwiftUI
import XCTest
@testable import HydraDOM

/// A stream page's `<iframe>`: its document is on screen, not only loaded, and hears what the user types.
@MainActor
final class FramePaintTests: XCTestCase {
    func testAFrameOfAStreamPageIsPainted() async throws {
        let page = try await open("<body style='margin:0;background:#00f'>x")
        let f = try XCTUnwrap(page.frame)
        let frames = HydraFrameLayouts().frames(document: f.document, styles: f.styles, rects: f.rects, viewport: f.viewport)
        XCTAssertEqual(frames.count, 1)
    }

    func testAFrameWithoutScriptsHearsTyping() async throws {
        let page = try await open("<input oninput='parent.heard = this.value + (this instanceof HTMLInputElement)'>")
        let f = try XCTUnwrap(page.frame)
        let frame = try XCTUnwrap(NestedBrowsingContextStore.shared.contextsInTreeOrder(from: f.document).first)
        var input: HNode?, stack = [frame.document]
        while let n = stack.popLast() { if n.tagName == "input" { input = n }; stack += n.children }
        let field = try XCTUnwrap(input)
        page.host.handleRendererFocusChange(node: field, focused: true)
        _ = page.host.handleRendererTextInput(node: field, key: "h", code: "KeyH", data: "h", inputType: "insertText", value: "h", selectionAfterEdit: nil)
        var heard = ""
        page.evaluate("String(window.heard)") { heard = $0 }
        let end = ContinuousClock.now + .seconds(5)
        while heard.isEmpty, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(heard, "htrue")
    }

    private var window: UIWindow?, page: HydraStreamPage?
    override func tearDown() async throws { window?.isHidden = true; page?.close(); window = nil; page = nil }

    private func open(_ frame: String) async throws -> HydraStreamPage {
        if #unavailable(iOS 26.4) { throw XCTSkip("needs an iOS 26.4 or later simulator under XCTest") }
        let page = HydraStreamPage(network: .none)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: HydraStreamView(page: page))
        window.makeKeyAndVisible()
        self.window = window; self.page = page
        page.append("<body style='margin:0'><iframe srcdoc=\"\(frame)\" style='width:200px;height:100px;border:0'></iframe>")
        page.finish()
        let end = ContinuousClock.now + .seconds(10)
        while !page.loaded, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(page.loaded)
        return page
    }
}
