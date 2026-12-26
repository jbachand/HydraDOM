import HydraDOM
import Network
import SwiftUI
import XCTest

/// Two pages open at once, as in a list of messages: each keeps its own network policy, whichever opened last.
@MainActor
final class TwoPagesPolicyTests: XCTestCase {
    private var windows: [UIWindow] = []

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

    private func open(_ html: String, _ policy: HydraNetworkPolicy) async throws -> HydraStreamPage {
        let page = HydraStreamPage(network: policy)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: HydraStreamView(page: page))
        window.makeKeyAndVisible()
        windows.append(window)
        page.append(html)
        page.finish()
        let end = ContinuousClock.now + .seconds(15)
        while !page.loaded, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(page.loaded)
        return page
    }

    /// A script that adds one of everything to its page, with `mark` in each address.
    private func addAll(_ at: String, _ mark: String) -> String {
        """
        (function () {
          function add(tag, set) { var e = document.createElement(tag); for (var k in set) e[k] = set[k]; document.body.appendChild(e); return e; }
          add('iframe', { src: '\(at)/\(mark)-frame.html' });
          add('video', { src: '\(at)/\(mark)-video.mp4', poster: '\(at)/\(mark)-poster.png', muted: true, autoplay: true });
          add('img', { src: '\(at)/\(mark)-img.png' });
          add('link', { rel: 'stylesheet', href: '\(at)/\(mark)-link.css' });
          new FontFace('F', 'url(\(at)/\(mark)-font.woff2)').load().catch(function () {});
          var c = add('canvas', {}), d = new Image(); d.src = '\(at)/\(mark)-canvas.png';
          try { c.getContext('2d').drawImage(d, 0, 0) } catch (e) {}
          return 'added';
        })()
        """
    }

    func testAClosedPageStaysClosedBesideAnOpenOne() async throws {
        if #unavailable(iOS 26.4) { throw XCTSkip("needs an iOS 26.4 or later simulator under XCTest") }
        let server = Server()
        await server.start()
        let at = "http://127.0.0.1:\(server.port)"
        let closed = try await self.open("<p>closed</p>", .none)
        let open = try await self.open("<p>open</p>", .all)
        var answers: [String] = []
        closed.evaluate(addAll(at, "closed")) { answers.append($0) }
        open.evaluate(addAll(at, "open")) { answers.append($0) }
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(answers, ["added", "added"])
        XCTAssertEqual(server.paths.filter { $0.hasPrefix("/closed") }, [])
        XCTAssertEqual(Set(server.paths.filter { $0.hasPrefix("/open") }.map { $0.dropFirst(6) }),
                       ["frame.html", "video.mp4", "poster.png", "img.png", "link.css", "font.woff2", "canvas.png"])
        closed.close(); open.close()
        windows = []
    }

    /// Closing one page leaves the other's frames and media working (HYDRADOM_PER_PAGE_STORES_LEGACY=1: the store
    /// and the media transport were the newest page's, so the first page lost both).
    func testClosingOnePageKeepsTheOther() async throws {
        if #unavailable(iOS 26.4) { throw XCTSkip("needs an iOS 26.4 or later simulator under XCTest") }
        let server = Server()
        await server.start()
        let at = "http://127.0.0.1:\(server.port)"
        let first = try await self.open("<p>first</p>", .all)
        let second = try await self.open("<p>second</p>", .all)
        second.close()
        var answers: [String] = []
        first.evaluate(addAll(at, "first")) { answers.append($0) }
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(answers, ["added"])
        XCTAssertEqual(Set(server.paths.filter { $0.hasPrefix("/first") }.map { $0.dropFirst(7) }),
                       ["frame.html", "video.mp4", "poster.png", "img.png", "link.css", "font.woff2", "canvas.png"])
        first.close()
        windows = []
    }

    /// The other order: the closed page opens last and must not close the first one.
    func testAnOpenPageKeepsItsNetworkBesideAClosedOne() async throws {
        if #unavailable(iOS 26.4) { throw XCTSkip("needs an iOS 26.4 or later simulator under XCTest") }
        let server = Server()
        await server.start()
        let at = "http://127.0.0.1:\(server.port)"
        let open = try await self.open("<p>open</p>", .all)
        let closed = try await self.open("<p>closed</p>", .none)
        open.evaluate(addAll(at, "open"), completion: nil)
        closed.evaluate(addAll(at, "closed"), completion: nil)
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(server.paths.filter { $0.hasPrefix("/closed") }, [])
        XCTAssertEqual(Set(server.paths.filter { $0.hasPrefix("/open") }.map { $0.dropFirst(6) }),
                       ["frame.html", "video.mp4", "poster.png", "img.png", "link.css", "font.woff2", "canvas.png"])
        closed.close(); open.close()
        windows = []
    }
}
