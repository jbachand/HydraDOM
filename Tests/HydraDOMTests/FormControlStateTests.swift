import XCTest
@testable import HydraDOM

/// A form control's state (value, checkedness) and its content attributes stay apart: script `.value` / `.checked`
/// and `form.reset()` as WebKit answers them, read back by the page (`getAttribute`, `defaultValue`, `defaultChecked`,
/// layout reads of `[value]` / `:checked` / `:default` rules) and by the renderer (`attributeValue` / `attributes`).
/// The page is Demo/HydraDOMDemoUITests/answers/formstate.txt (also the touch test `testFormState`, which types into
/// the field, and the demo's `-mode ask -replay <it> -edit t=typed -tap Reset`). Just's tree keeps the state beside
/// the attributes (FormControlState overlay); DOMNode hides it behind them.
/// HydraPage, not HydraStreamPage: a stream page's objects freed inside XCTest's task-local scope abort in the
/// runtime's isolated-deinit hop (see HydraDOMPackageTests.keepAlive).
@MainActor
final class FormControlStateTests: XCTestCase {
    static var keepAlive: [Any] = []   // see HydraDOMPackageTests.keepAlive

    private func element(_ document: HNode, _ id: String) -> HNode? {
        var stack: [HNode] = [document]
        while let n = stack.popLast() {
            if n.nodeType == .element, n.attributeValue("id") == id { return n }
            stack.append(contentsOf: n.children.reversed())
        }
        return nil
    }

    private func text(_ n: HNode?) -> String {
        guard let n else { return "" }
        var s = ""
        n.forEachInTreeOrder { if $0.nodeType == .text { s += $0.textContent ?? "" } }
        return s
    }

    func testStateStaysBesideContentAttributes() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../Fixtures/formstate.txt").standardized
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hydra-form-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // The page resets its form 1.5 s after load (the touch test taps Reset instead).
        let html = "<!DOCTYPE html><html><body>" + (try String(contentsOf: fixture, encoding: .utf8))
            + "<script>window.addEventListener('load', function () { setTimeout(function () {"
            + " document.getElementById('reset').click(); }, 1500); });</script></body></html>"
        let url = dir.appendingPathComponent("index.html")
        try html.write(to: url, atomically: true, encoding: .utf8)
        let page = HydraPage()
        Self.keepAlive.append(page)
        page.load(url, size: CGSize(width: 390, height: 600), dark: false)

        // DOMNode matches `[value]` / `:default` against the state (its model; unchanged), Just's tree the content
        // attribute, as WebKit.
        let justTree = String(describing: HNode.self) != "DOMNode"
        let attrRule = justTree ? "am=14" : "am=2"
        let defaultRule = justTree ? "dm=14" : "dm=2"

        var s1 = "", s2 = ""
        var checkedBeforeReset = false
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, s2.isEmpty {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if let failure = page.failure { XCTFail(failure); return }
            guard let doc = page.frame?.document else { continue }
            s1 = text(element(doc, "out1"))
            s2 = text(element(doc, "out2"))
            if !s1.isEmpty, s2.isEmpty, !checkedBeforeReset {
                // Script set the state: the renderer reads it.
                checkedBeforeReset = true
                let t = try XCTUnwrap(element(doc, "t")), c = try XCTUnwrap(element(doc, "c")), a = try XCTUnwrap(element(doc, "a"))
                XCTAssertEqual(t.attributeValue("value"), "script")
                XCTAssertEqual(t.attributes["value"], "script")
                XCTAssertNil(c.attributeValue("checked"))
                XCTAssertFalse(c.hasAttributeValue("checked"))
                XCTAssertEqual(a.attributes["value"], "scriptarea")
            }
        }
        for line in page.console { print("HYDRA-TEST console: " + line) }
        print("HYDRA-TEST \(s1)\nHYDRA-TEST \(s2)")
        XCTAssertTrue(checkedBeforeReset)
        // The page sees the content attributes and defaults untouched by script.
        XCTAssertEqual(s1, "S1 attr=orig def=orig val=script cattr=\"\" cdef=true cval=false aval=scriptarea adef=deftext \(attrRule) cw=20 \(defaultRule)")
        // form.reset(): the state goes back to the content attributes.
        XCTAssertEqual(s2, "S2 attr=orig def=orig val=orig cattr=\"\" cdef=true cval=true aval=deftext adef=deftext am=14 cw=30 dm=14")
        let doc = try XCTUnwrap(page.frame?.document)
        XCTAssertEqual(element(doc, "t")?.attributeValue("value"), "orig")
        XCTAssertEqual(element(doc, "c")?.attributeValue("checked"), "")
        XCTAssertNil(element(doc, "a")?.attributes["value"])
    }
}
