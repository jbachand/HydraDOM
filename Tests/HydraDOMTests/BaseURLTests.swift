import SwiftUI
import XCTest
@testable import HydraDOM

/// `<base href>` on a stream page: its style sheets, their imports and fonts resolve against it.
@MainActor
final class BaseURLTests: XCTestCase {
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: Set<String> = []
        func add(_ u: URL) { lock.withLock { _ = paths.insert(u.path) } }
        var all: Set<String> { lock.withLock { paths } }
    }

    func testSheetsImportsAndFontsFollowTheBase() async throws {
        if #unavailable(iOS 26.4) { throw XCTSkip("needs an iOS 26.4 or later simulator under XCTest") }
        let asked = Asked()
        let page = HydraStreamPage(baseURL: URL(string: "https://page.invalid/a.html")!, network: HydraNetworkPolicy { asked.add($0); return false })
        let window = UIWindow(windowScene: UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!)
        window.rootViewController = UIHostingController(rootView: HydraStreamView(page: page))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; page.close() }
        page.append("""
            <base href="sub/"><style>@import "i.css"; @font-face { font-family: F; src: url(f.ttf) } p { font-family: F }</style>
            <link rel="stylesheet" href="l.css"><p>text</p>
            """)
        page.finish()
        let want: Set = ["/sub/i.css", "/sub/l.css", "/sub/f.ttf"]
        let end = ContinuousClock.now + .seconds(10)
        while !asked.all.isSuperset(of: want), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(asked.all, want)
    }
}
