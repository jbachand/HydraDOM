import HydraDOM
import Network
import SwiftUI
import XCTest

/// The page features every stream page has since 2026-12-26 (script `FontFace`, `<iframe>`, `@import`, CSS images),
/// one at a time: under `.none` each sends nothing and fails as Safari does; allowed, the same page requests it (so
/// the `.none` case cannot pass for the wrong reason). A server on this device counts what arrives.
@MainActor
final class NetworkPolicyFeatureTests: XCTestCase {
    private var window: UIWindow!

    /// Answers `/frame.html` with a small page, everything else with an empty 404, and keeps the paths.
    private final class Server: @unchecked Sendable {
        private let queue = DispatchQueue(label: "NetworkPolicyFeatureTests.server")
        private let listener = try! NWListener(using: .tcp)
        private var seen: [String] = []
        var port: UInt16 { listener.port!.rawValue }
        var paths: [String] { queue.sync { seen } }

        func start() async {
            await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
                listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
                listener.newConnectionHandler = { [self] connection in
                    connection.start(queue: queue)
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                        let request = String(decoding: data ?? Data(), as: UTF8.self)
                        let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                        self.seen.append(path)
                        let body = path == "/frame.html" ? "<p>frame</p>" : ""
                        let status = body.isEmpty ? "404 Not Found" : "200 OK"
                        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                        connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
                    }
                }
                listener.start(queue: queue)
            }
        }
    }

    /// Loads `html(at)` under `policy`, waits `settle` seconds, then evaluates `probe` (when given).
    private func run(_ policy: HydraNetworkPolicy, settle: Double = 2, probe: String? = nil,
                     _ html: (String) -> String) async throws -> (paths: [String], answer: String?) {
        if #unavailable(iOS 26.4) { throw XCTSkip("needs an iOS 26.4 or later simulator under XCTest") }
        let server = Server()
        await server.start()
        let at = "http://127.0.0.1:\(server.port)"
        let page = HydraStreamPage(network: policy)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: HydraStreamView(page: page))
        window.makeKeyAndVisible()
        page.append(html(at))
        page.finish()
        let end = ContinuousClock.now + .seconds(15)
        while !page.loaded, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(page.loaded)
        try await Task.sleep(for: .seconds(settle))
        var answer: String?
        if let probe {
            page.evaluate(probe, echo: false) { answer = $0 }
            let until = ContinuousClock.now + .seconds(5)
            while answer == nil, ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(20)) }
        }
        page.close()
        return (server.paths, answer)
    }

    private static let local = HydraNetworkPolicy.hosts(["127.0.0.1"])

    // MARK: Script FontFace

    private func fontFacePage(_ at: String) -> String {
        """
        <p id=r>text</p><script>
        var face = new FontFace("Probe", "url(\(at)/fontface.woff2)");
        window.outcome = "pending";
        face.load().then(function () { outcome = "loaded" }, function (e) { outcome = e.name });
        </script>
        """
    }

    func testFontFaceUnderNoNetworkSendsNothingAndRejects() async throws {
        let (paths, answer) = try await run(.none, probe: "typeof FontFace + ' ' + outcome", fontFacePage)
        XCTAssertEqual(paths, [])
        XCTAssertEqual(answer, "function NetworkError")
    }

    func testFontFaceWhenAllowedIsRequested() async throws {
        let (paths, _) = try await run(Self.local, fontFacePage)
        XCTAssertTrue(paths.contains("/fontface.woff2"), "\(paths)")
    }

    // MARK: iframe src

    private func framePage(_ at: String) -> String {
        """
        <iframe id=f src="\(at)/frame.html" width=100 height=50></iframe>
        <iframe id=s srcdoc="<link rel=stylesheet href='\(at)/srcdoc.css'><img src='\(at)/srcdoc.png' width=10 height=10>"></iframe>
        <script>window.frameLoads = 0; f.addEventListener('load', function () { frameLoads += 1 });</script>
        """
    }

    func testIframeUnderNoNetworkSendsNothingAndStaysBlank() async throws {
        let (paths, answer) = try await run(.none, probe: "frameLoads + ' ' + (f.contentDocument ? f.contentDocument.URL : 'null')", framePage)
        XCTAssertEqual(paths, [])
        // The blocked load still fires the container's `load`; the frame holds no document of the refused URL.
        XCTAssertEqual(answer?.hasPrefix("1 "), true, answer ?? "nil")
        XCTAssertFalse(answer?.contains("frame.html") ?? true, answer ?? "nil")
    }

    func testIframeWhenAllowedIsRequested() async throws {
        let (paths, answer) = try await run(Self.local, probe: "frameLoads", framePage)
        XCTAssertTrue(paths.contains("/frame.html"), "\(paths)")
        XCTAssertTrue(paths.contains("/srcdoc.css"), "\(paths)")
        XCTAssertEqual(answer, "1")
    }

    // MARK: @import

    private func importPage(_ at: String) -> String {
        "<style>@import url(\(at)/imported.css); p { color: rgb(1, 2, 3) }</style><p id=p>text</p>"
    }

    func testImportUnderNoNetworkSendsNothingAndTheSheetStillApplies() async throws {
        let (paths, answer) = try await run(.none, probe: "getComputedStyle(p).color", importPage)
        XCTAssertEqual(paths, [])
        XCTAssertEqual(answer, "rgb(1, 2, 3)")
    }

    func testImportWhenAllowedIsRequested() async throws {
        let (paths, _) = try await run(Self.local, importPage)
        XCTAssertTrue(paths.contains("/imported.css"), "\(paths)")
    }

    // MARK: CSS background-image

    private func backgroundPage(_ at: String) -> String {
        """
        <style>#b { background-image: url(\(at)/bg.png); width: 40px; height: 40px }</style><div id=b></div>
        <script>setTimeout(function () { b.style.backgroundImage = "url(\(at)/bg-late.png)" }, 300)</script>
        """
    }

    func testBackgroundImageUnderNoNetworkSendsNothing() async throws {
        let (paths, _) = try await run(.none, backgroundPage)
        XCTAssertEqual(paths, [])
    }

    func testBackgroundImageWhenAllowedIsRequested() async throws {
        let (paths, _) = try await run(Self.local, backgroundPage)
        XCTAssertTrue(paths.contains("/bg.png"), "\(paths)")
        XCTAssertTrue(paths.contains("/bg-late.png"), "\(paths)")
    }

    // MARK: Other subresources

    func testOtherSubresourcesUnderNoNetworkSendNothing() async throws {
        let (paths, answer) = try await run(.none, probe: "window.bitmap") { at in
            """
            <embed src="\(at)/embed.png" type="image/png" width=10 height=10>
            <link rel=prefetch href="\(at)/prefetch.js"><link rel=icon href="\(at)/icon.png"><link rel=preload as=font href="\(at)/preload.woff2" crossorigin>
            <canvas id=c></canvas><script>
            var i = new Image(); i.src = "\(at)/bitmap.png"; window.bitmap = "pending";
            createImageBitmap(i).then(function () { bitmap = "made" }, function (e) { bitmap = e.name });
            var j = new Image(); j.src = "\(at)/pattern.png";
            j.onload = j.onerror = function () { try { c.getContext("2d").createPattern(j, "repeat") } catch (e) {} };
            </script>
            """
        }
        XCTAssertEqual(paths, [])
        XCTAssertNotEqual(answer, "made")
    }

    // MARK: Features that need no network

    func testDialogPopoverAndComputedStyleOnANoNetworkPage() async throws {
        let (paths, answer) = try await run(.none, settle: 0.5,
            probe: "d.showModal(); [d.open, typeof pp.showPopover, getComputedStyle(p).opacity, getComputedStyle(p).getPropertyValue('opacity')].join(' ')") { _ in
            "<dialog id=d>hi</dialog><div id=pp popover>pop</div><p id=p style='opacity: .5'>text</p>"
        }
        XCTAssertEqual(paths, [])
        XCTAssertEqual(answer, "true function 0.5 0.5")
    }
}
