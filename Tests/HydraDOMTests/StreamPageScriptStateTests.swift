import XCTest
@testable import HydraDOM

/// State a script changes after the first frame, on a stream page (incremental restyle), read back by the renderer:
/// - `#c:checked ~ #x`: the checkbox's change restyles the sibling the `~` rule reaches (the invalidation sets'
///   `siblingCombinator`; `HYDRADOM_STREAM_SIBLING_INVALIDATION_LEGACY=1` = only the checkbox's subtree, stale `#x`).
/// - `option:checked`: the option script selected (`selectedIndex`) matches, not the first one (Just pages: the
///   selectedness Just reports, `FormControlState.isSelected`; `HYDRADOM_JUST_OPTION_CHECKED_LEGACY=1` = the attribute).
/// - `textarea:placeholder-shown` once script cleared a textarea with default text (`HYDRADOM_PLACEHOLDER_SHOWN_LEGACY=1`
///   = the default text hides it).
/// - The page's own `querySelector` of `:checked` / `:placeholder-shown` and its layout reads (`q=`, `c=`, `p=`, `w=`,
///   `h=`), as WebKit answers them (on Just's tree Just's matcher reads the page's form state,
///   `JUST_LIVETREE_FORM_FACTS_LEGACY=1` = the attributes).
/// The page is Demo/HydraDOMDemoUITests/answers/scriptstate.txt. Hosted on an iOS 26.4+ runtime (see
/// StreamPageLifecycleTests).
@MainActor
final class StreamPageScriptStateTests: XCTestCase {
    private func element(_ document: HNode, _ id: String) -> HNode? {
        var stack: [HNode] = [document]
        while let n = stack.popLast() {
            if n.nodeType == .element, n.attributeValue("id") == id { return n }
            stack.append(contentsOf: n.children.reversed())
        }
        return nil
    }

    private func spin(_ seconds: TimeInterval, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !done() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testScriptStateRestylesSiblingAndOption() async throws {
        if #unavailable(iOS 26.4) {
            throw XCTSkip("the iOS < 26.4 concurrency runtime aborts freeing MainActor objects under XCTest's task-local scope")
        }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../Fixtures/scriptstate.txt").standardized
        let page = HydraStreamPage()
        page.resize(CGSize(width: 390, height: 600))
        page.append(try String(contentsOf: fixture, encoding: .utf8))
        page.finish()

        func width(_ id: String) -> CGFloat? {
            guard let f = page.frame, let n = element(f.document, id) else { return nil }
            return f.rects[n.id]?.width
        }
        func height(_ id: String) -> CGFloat? {
            guard let f = page.frame, let n = element(f.document, id) else { return nil }
            return f.rects[n.id]?.height
        }
        await spin(10) { width("x") != nil && page.text(ofElementID: "out") == "waiting" }
        XCTAssertEqual(width("x"), 10, "before the change")
        await spin(10) { page.text(ofElementID: "out")?.hasPrefix("changed") == true && width("x") == 200 }
        let out = page.text(ofElementID: "out") ?? ""
        print("HYDRA-TEST out: \(out)")
        XCTAssertEqual(out, "changed o2 q=o2 c=y p=y w=200 h=44", "the page's selection, selector answers and layout reads")
        XCTAssertEqual(width("x"), 200, "#c:checked ~ #x after the script checked #c")
        XCTAssertEqual(height("a"), 44, "#a:placeholder-shown after the script cleared it")

        let frame = try XCTUnwrap(page.frame)
        let o0 = try XCTUnwrap(element(frame.document, "o0")), o2 = try XCTUnwrap(element(frame.document, "o2"))
        XCTAssertFalse(CSSSelector.matches("#s option:checked", node: o0), "o0 is no longer selected")
        XCTAssertTrue(CSSSelector.matches("#s option:checked", node: o2), "o2 is the option script selected")
        print("HYDRA-TEST x=\(width("x") ?? -1) a=\(height("a") ?? -1) o0 \(frame.styles[o0.id]?.fontSize ?? -1) o2 \(frame.styles[o2.id]?.fontSize ?? -1)")
        XCTAssertEqual(frame.styles[o0.id]?.fontSize, 11)
        XCTAssertEqual(frame.styles[o2.id]?.fontSize, 23)
        page.close()
    }
}
