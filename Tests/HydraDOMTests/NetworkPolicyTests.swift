import HydraDOM
import Network
import SwiftUI
import XCTest

/// Nothing a page does may reach a host its `HydraNetworkPolicy` refuses. A server on this device counts what arrives.
@MainActor
final class NetworkPolicyTests: XCTestCase {
    private var window: UIWindow!

    /// Answers every request with an empty 404 and keeps the paths.
    private final class Server: @unchecked Sendable {
        private let queue = DispatchQueue(label: "NetworkPolicyTests.server")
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
                        if let path = request.split(separator: " ").dropFirst().first { self.seen.append(String(path)) }
                        connection.send(content: Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                                        completion: .contentProcessed { _ in connection.cancel() })
                    }
                }
                listener.start(queue: queue)
            }
        }
    }

    private func load(_ policy: (Server) -> HydraNetworkPolicy) async throws -> [String] {
        if #unavailable(iOS 26.4) { throw XCTSkip("needs an iOS 26.4 or later simulator under XCTest") }
        let server = Server()
        await server.start()
        let at = "http://127.0.0.1:\(server.port)"
        let page = HydraStreamPage(network: policy(server))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: HydraStreamView(page: page))
        window.makeKeyAndVisible()
        page.append("""
            <link rel="stylesheet" href="\(at)/link.css"><style>@import "\(at)/import.css"; @font-face { font-family: F; src: url(\(at)/font.woff2) }
            p { font-family: F; background: url(\(at)/background.png); height: 40px }</style>
            <p>text</p><img src="\(at)/img.png" width="40" height="40"><img srcset="\(at)/srcset.png 1x" width="40" height="40">
            <iframe src="\(at)/frame.html"></iframe><svg width="20" height="20"><image href="\(at)/svg.png" width="20" height="20"/></svg>
            <object data="\(at)/object.png"></object><link rel="preload" as="image" href="\(at)/preload.png">
            <video src="\(at)/video.mp4" poster="\(at)/poster.png" autoplay muted playsinline></video><audio src="\(at)/audio.mp3" preload="auto"></audio>
            <script src="\(at)/script.js"></script>
            <script>
            new Image().src = "\(at)/new-image.png"; fetch("\(at)/fetch").catch(function () {});
            navigator.sendBeacon("\(at)/beacon", "x");
            var x = new XMLHttpRequest(); x.open("GET", "\(at)/xhr"); x.send();
            setTimeout(function () {
              document.head.appendChild(Object.assign(document.createElement("link"), { rel: "stylesheet", href: "\(at)/late.css" }));
              document.querySelector("p").style.backgroundImage = "url(\(at)/late.png)";
            }, 500);
            var c = document.createElement("canvas"), d = new Image(); document.body.appendChild(c); d.src = "\(at)/canvas.png";
            d.onload = d.onerror = function () { try { c.getContext("2d").drawImage(d, 0, 0) } catch (e) {} };
            try { c.getContext("2d").drawImage(d, 0, 0) } catch (e) {}
            var i = new Image(); i.src = "\(at)/decode.png"; i.decode().catch(function () {});
            </script>
            """)
        page.finish()
        let end = ContinuousClock.now + .seconds(15)
        while !page.loaded, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(page.loaded)
        try await Task.sleep(for: .seconds(2))
        page.close()
        return server.paths
    }

    func testNothingLeavesAPageWithNoNetwork() async throws {
        let paths = try await load { _ in .none }
        XCTAssertEqual(paths, [])
    }

    /// The same page, allowed: the test above would pass for the wrong reason if these did not arrive.
    func testTheSamePageLoadsWhenItsHostIsAllowed() async throws {
        let paths = Set(try await load { _ in .hosts(["127.0.0.1"]) })
        for path in ["/img.png", "/new-image.png", "/decode.png", "/background.png", "/fetch", "/xhr", "/beacon", "/script.js", "/link.css"] {
            XCTAssertTrue(paths.contains(path), "\(path) did not arrive; \(paths.sorted())")
        }
    }
}
