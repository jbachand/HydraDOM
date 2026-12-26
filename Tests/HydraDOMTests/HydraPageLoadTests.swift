import XCTest
import SwiftUI
@testable import HydraDOM

/// A page loaded from a URL: linked sheet + its @import, media lists, external, inline, written and module scripts
/// on Just, readiness events, a timer, layout reads, a same-origin iframe, and the painted result (pixels read back from the demo app's window).
@MainActor
final class HydraPageLoadTests: XCTestCase {
    static var keepAlive: [Any] = []   // see HydraDOMPackageTests.keepAlive

    func fixture() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hydra-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        <!DOCTYPE html><html><head><link rel="stylesheet" href="site.css"><script src="app.js"></script>
        <link rel="stylesheet" href="big.css" media="(min-width: 2000px)">
        <style media="screen and (max-width: 2000px)">#m { height: 7px; }</style></head>
        <body><h1 id="title">Loading</h1><div id="card"></div>
        <script>document.write('<span id="w"></span><script>addItem("written")<' + '/script>');</script>
        <div id="m"></div>
        <iframe id="f" src="frame.html" style="position: absolute; left: 0; top: 400px; width: 200px; height: 100px; border: 0"></iframe>
        <script type="module">import { answer } from './mod.js'; addItem('module ' + answer);</script>
        <script>
          document.getElementById('title').textContent = 'Scripts ran on Just';
          document.addEventListener('DOMContentLoaded', function () { addItem('dcl'); });
          window.addEventListener('load', function () { addItem('load'); });
          setTimeout(function () { addItem('timer'); }, 50);
          var box = document.createElement('div'); box.style.width = '200px'; box.style.height = '30px';
          document.body.appendChild(box);
          var h = document.getElementById('title').offsetHeight, w = box.offsetWidth;
          var bt = box.getBoundingClientRect().top;   // not `top`: window.top is unforgeable
          var wp = document.getElementById('w');
          var written = wp && wp.previousSibling && wp.previousSibling.tagName === 'SCRIPT' ? 'after-script' : 'misplaced';
          document.title = 'geo:' + h + ',' + w + ',' + Math.round(bt) + ',' + document.getElementById('m').offsetHeight + ',' + written;
        </script></body></html>
        """.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try """
        @import "base.css";
        @import "big.css" (min-width: 3000px);
        .item { height: 10px; }
        """.write(to: dir.appendingPathComponent("site.css"), atomically: true, encoding: .utf8)
        try """
        body { margin: 0; } h1 { margin: 0; height: 120px; background: rgb(0, 200, 0); color: rgb(0, 200, 0); }
        """.write(to: dir.appendingPathComponent("base.css"), atomically: true, encoding: .utf8)
        try """
        #m { height: 99px !important; } h1 { height: 500px !important; }
        """.write(to: dir.appendingPathComponent("big.css"), atomically: true, encoding: .utf8)
        try """
        <!DOCTYPE html><html><body style="margin: 0; background: rgb(0, 0, 255)">
        <script>parent.document.body.setAttribute('data-frame', 'ran ' + document.URL.split('/').pop() + ' ' + (parent !== window)
          + ' ' + (top === parent) + ' ' + (window.frameElement ? frameElement.id : 'none'));</script></body></html>
        """.write(to: dir.appendingPathComponent("frame.html"), atomically: true, encoding: .utf8)
        try """
        export const answer = 42;
        """.write(to: dir.appendingPathComponent("mod.js"), atomically: true, encoding: .utf8)
        try """
        function addItem(t) { var d = document.createElement('div'); d.className = 'item'; d.textContent = t;
          document.getElementById('card').appendChild(d); }
        """.write(to: dir.appendingPathComponent("app.js"), atomically: true, encoding: .utf8)
        return dir.appendingPathComponent("index.html")
    }

    func testURLPageRunsScriptsAndPaints() throws {
        let url = try fixture()
        let page = HydraPage()
        Self.keepAlive.append(page)
        page.load(url, size: CGSize(width: 390, height: 600), dark: false)

        // Scripts, readiness events and the timer have run when the card holds three items.
        let deadline = Date().addingTimeInterval(15)
        var items: [String] = []
        var title = ""
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            if let failure = page.failure { print("HYDRA-TEST failure: \(failure)"); XCTFail(failure); return }
            guard let doc = page.frame?.document else { continue }
            items = []; title = ""
            doc.forEachInTreeOrder { n in
                if n.attributeValue("class") == "item" { items.append(n.textContentString) }
                if n.attributeValue("id") == "title" { title = n.textContentString }
            }
            if items.count >= 5 { break }
        }
        for line in page.console { print("HYDRA-TEST console: " + line) }
        XCTAssertEqual(title, "Scripts ran on Just")
        // Layout reads after a DOM change: the heading's height (from base.css, which site.css @imports), the new box's width, and the box's
        // top (heading 120 + the card's one written item 10 + #m 7 = 137); #m's height comes from the matching
        // <style media>, not the non-matching <link media> / @import (big.css); the written span sits after its script.
        var docTitle = ""
        var frameMark = ""
        page.frame?.document.forEachInTreeOrder { n in
            if n.tagName == "title" { docTitle = n.textContentString }
            if n.tagName == "body" { frameMark = n.attributeValue("data-frame") ?? "" }
        }
        XCTAssertEqual(docTitle, "geo:120,200,137,7,after-script")
        // The same-origin iframe's script ran in its own realm before the embedder's load, with `parent` / `top` the
        // embedder's window and `frameElement` its <iframe> (on Just's tree the realm holds the iframe's host object;
        // `HYDRADOM_JUST_FRAME_ELEMENT_HOLD_LEGACY=1` = parent was the frame itself).
        XCTAssertEqual(frameMark, "ran frame.html true true f")
        XCTAssertGreaterThan(page.forcedLayouts, 0)
        // A module script runs after parsing, before DOMContentLoaded (HTML: module scripts are deferred).
        // The 50 ms timer may fire anywhere after the parser's own item.
        XCTAssertEqual(items.filter { $0 != "timer" }, ["written", "module 42", "dcl", "load"])
        XCTAssertTrue(items.contains("timer"))

        // The linked sheet painted the heading green.
        let f = try XCTUnwrap(page.frame)
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        let host = UIHostingController(rootView: HydraRendererView(
            host: page.host, document: f.document, styleMap: f.styles, rects: f.rects, hints: f.hints,
            baseURL: f.baseURL, viewport: f.viewport, renderToken: f.token, onNavigate: { _ in })
            .ignoresSafeArea())
        window.rootViewController = host
        window.makeKeyAndVisible()
        Self.keepAlive.append(contentsOf: [window, host])
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let cg = try XCTUnwrap(image.cgImage)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let scale = image.scale
        let safeTop: CGFloat = 0
        let px = CGRect(x: 100 * scale, y: (safeTop + 60) * scale, width: 1, height: 1)
        ctx.draw(try XCTUnwrap(cg.cropping(to: px)), in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let p = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertLessThan(p[0], 40, "red")
        XCTAssertGreaterThan(p[1], 160, "green")
        XCTAssertLessThan(p[2], 40, "blue")
        // The iframe's document painted its blue background inside the frame's box (0,400 200x100).
        ctx.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
        let fpx = CGRect(x: 100 * scale, y: 450 * scale, width: 1, height: 1)
        ctx.draw(try XCTUnwrap(cg.cropping(to: fpx)), in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertLessThan(p[0], 40, "frame red")
        XCTAssertLessThan(p[1], 40, "frame green")
        XCTAssertGreaterThan(p[2], 160, "frame blue")
    }
}

private extension HNode {
    var textContentString: String {
        var s = ""
        forEachInTreeOrder { if $0.nodeType == .text { s += $0.textContent ?? "" } }
        return s
    }
}
