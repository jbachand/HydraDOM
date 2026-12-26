import HydraDOM
import SwiftUI
import UIKit
import XCTest

// The code samples in README.md, GETTING_STARTED.md and docs/FIRST_PORT.md, compiled as an app would write them
// (`import HydraDOM`, not `@testable`), and the ones whose result can be checked, checked. Change a sample here and in
// the document together.

// MARK: README quickstart

struct ArticleScreen: View {
    var body: some View {
        HydraStreamURLView(url: URL(string: "https://example.com/")!)
    }
}

struct ReceiptView: View {
    let html: String
    var body: some View {
        HydraDOMView(html: html, baseURL: URL(string: "https://example.com/")!)
    }
}

// MARK: GETTING_STARTED: a page with your own controls

struct BrowserScreen: View {
    @StateObject private var browser = HydraStreamBrowser()

    var body: some View {
        Group {
            if let page = browser.page {
                HydraStreamView(page: page).id(ObjectIdentifier(page))
            } else if let failure = browser.failure {
                Text(failure)
            } else {
                ProgressView()
            }
        }
        .onAppear { browser.load(URL(string: "https://example.com/")!) }
        .toolbar {
            Button("Back", systemImage: "chevron.left") { browser.goBack() }.disabled(!browser.canGoBack)
            Button("Reload", systemImage: "arrow.clockwise") { browser.reload() }
        }
    }
}

// MARK: GETTING_STARTED: decide about every link

struct HelpPage: View {
    let url: URL
    @StateObject private var browser = HydraStreamBrowser()
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if let page = browser.page {
                HydraStreamView(page: page).id(ObjectIdentifier(page))
            } else if let failure = browser.failure {
                Text(failure)
            } else {
                ProgressView()
            }
        }
        .onAppear {
            guard browser.url == nil else { return }
            browser.decidePolicy = { [host = url.host()] request, decide in
                decide(request.url.host() == host ? .allow : .openElsewhere)      // or .cancel
            }
            browser.onOpenElsewhere = { openURL($0.url) }
            browser.load(url)
        }
    }
}

// MARK: GETTING_STARTED: HTML with scripts, and a message back to the app

@MainActor
func makePollPage(vote: @escaping (String) -> Void) -> HydraStreamPage {
    let page = HydraStreamPage(network: .hosts(["images.example.com"]),
                               limits: HydraScriptLimits(taskSeconds: 2, memoryBytes: 64 << 20))
    page.onAction = { name, json in
        if name == "vote" { vote(json) }        // json is what the page sent: check it like any outside input
    }
    page.append("""
        <h2>Lunch?</h2>
        <button onclick="app.send('vote', { choice: 'soup' })">Soup</button>
        <button onclick="app.send('vote', { choice: 'salad' })">Salad</button>
        """)
    page.finish()
    return page
}

// MARK: docs/FIRST_PORT: behind a switch

struct HelpScreen: View {
    let url: URL
    @AppStorage("useHydraDOM") private var useHydraDOM = false     // the web view stays the default

    var body: some View {
        if useHydraDOM {
            HelpPage(url: url)
        } else {
            Text("the existing web view")
        }
    }
}

// MARK: - Checks

@MainActor
final class DocSamplesTests: XCTestCase {
    private var window: UIWindow!

    /// Under XCTest, freeing main-actor objects made in a test aborts in the concurrency runtime before iOS 26.4.
    private func skipOnOldRuntime() throws {
        if #unavailable(iOS 26.4) { throw XCTSkip("needs an iOS 26.4 or later simulator under XCTest") }
    }

    private func show(_ view: some View) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
    }

    private func wait(_ what: String, seconds: Double = 20, until done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !done() {
            if ContinuousClock.now > end { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testPollPageSendsTheVoteToTheApp() async throws {
        try skipOnOldRuntime()
        var votes: [String] = []
        let page = makePollPage { votes.append($0) }
        show(HydraStreamView(page: page))
        try await wait("the page to load and paint") { page.loaded && page.stats.paints > 0 }
        XCTAssertTrue(page.simulateTap(buttonText: "Salad"))
        try await wait("the vote") { !votes.isEmpty }
        XCTAssertEqual(votes, [#"{"choice":"salad"}"#])
        XCTAssertEqual(page.scriptErrors, [])
        page.close()
    }

    func testEvaluateReadsThePage() async throws {
        try skipOnOldRuntime()
        let page = HydraStreamPage()
        show(HydraStreamView(page: page))
        page.append("<p id=total>42</p>")
        page.finish()
        try await wait("load") { page.loaded }
        var answer: String?
        page.evaluate("document.getElementById('total').textContent") { answer = $0 }
        try await wait("the answer") { answer != nil }
        XCTAssertEqual(answer, "42")
        page.close()
    }

    func testAPageCannotMessageTheAppWithoutATap() async throws {
        try skipOnOldRuntime()
        let page = HydraStreamPage()
        var actions = 0
        page.onAction = { _, _ in actions += 1 }
        show(HydraStreamView(page: page))
        page.append("<p id=r></p><script>document.getElementById('r').textContent = app.send('vote', 1)</script>")
        page.finish()
        try await wait("load") { page.loaded }
        XCTAssertEqual(page.text(ofElementID: "r"), "false")
        XCTAssertEqual(actions, 0)
        page.close()
    }

    func testTheUserAgentNamesHydraDOM() async throws {
        try skipOnOldRuntime()
        let page = HydraStreamPage()
        show(HydraStreamView(page: page))
        page.append("<p>hi</p>")
        page.finish()
        try await wait("load") { page.loaded }
        var agent: String?
        page.evaluate("navigator.userAgent") { agent = $0 }
        try await wait("the answer") { agent != nil }
        XCTAssertTrue(agent!.hasSuffix("Mobile/15E148 HydraDOM/\(HydraDOMVersion.string)"), agent!)
        XCTAssertFalse(agent!.contains("Safari/") || agent!.contains("Version/"), agent!)
        page.close()
    }

    func testTheAppDecidesAboutNavigations() async throws {
        try skipOnOldRuntime()
        let browser = HydraStreamBrowser()
        var asked: [URL] = [], elsewhere: [URL] = []
        let first = URL(string: "https://one.example/")!, second = URL(string: "https://two.example/")!
        browser.decidePolicy = { request, decide in
            asked.append(request.url)
            decide(request.url == first ? .cancel : .openElsewhere)
        }
        browser.onOpenElsewhere = { elsewhere.append($0.url) }
        browser.load(first)
        try await Task.sleep(for: .milliseconds(200))
        browser.load(second)
        try await wait("the second navigation") { !elsewhere.isEmpty }
        XCTAssertEqual(asked, [first, second])
        XCTAssertEqual(elsewhere, [second])
        XCTAssertNil(browser.page)
    }

    func testVoiceOverFindsThePage() async throws {
        try skipOnOldRuntime()
        let page = HydraStreamPage()
        show(HydraStreamView(page: page))
        page.append("<h1>Lunch</h1><p>Pick one.</p><button>Soup</button><img alt='A bowl' width=40 height=40 src='data:,'><a href='/menu'>Menu</a>")
        page.finish()
        try await wait("load") { page.loaded }
        func labels(_ item: Any) -> [String: UIAccessibilityTraits] {
            guard let object = item as? NSObject else { return [:] }
            var found: [String: UIAccessibilityTraits] = [:]
            if let label = object.accessibilityLabel, !label.isEmpty { found[label] = object.accessibilityTraits }
            for child in object.accessibilityElements ?? [] { found.merge(labels(child)) { a, _ in a } }
            for child in (object as? UIView)?.subviews ?? [] { found.merge(labels(child)) { a, _ in a } }
            return found
        }
        var found: [String: UIAccessibilityTraits] = [:]
        try await wait("the elements") { found = labels(window!); return found["Soup"] != nil }
        XCTAssertEqual(found["Lunch"]?.contains(.header), true, "\(found.keys.sorted())")
        XCTAssertEqual(found["Soup"]?.contains(.button), true)
        XCTAssertEqual(found["Menu"]?.contains(.link), true)
        XCTAssertEqual(found["A bowl"]?.contains(.image), true)
        XCTAssertNotNil(found["Pick one."])
        page.close()
    }

    func testKeyframesRunAndIdsAreGlobals() async throws {
        try skipOnOldRuntime()
        let page = HydraStreamPage(network: .all)     // getComputedStyle needs it
        show(HydraStreamView(page: page))
        page.append("""
            <style>@keyframes appear { from { opacity: 0 } to { opacity: 1 } }
            #late { opacity: 0; animation: appear 0.2s forwards }</style>
            <p id="late">Here</p>
            <script>var ended = 0; late.addEventListener('animationend', function () { ended += 1 });</script>
            """)
        page.finish()
        try await wait("load") { page.loaded }
        var answer: String?
        for _ in 0..<50 where answer != "1 1" {
            page.evaluate("ended + ' ' + getComputedStyle(late).opacity") { answer = $0 }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(answer, "1 1")
        XCTAssertEqual(page.scriptErrors, [])
        page.close()
    }

    func testAScriptOverItsLimitStopsAloneAndTheNextOneRuns() async throws {
        try skipOnOldRuntime()
        let page = HydraStreamPage(limits: HydraScriptLimits(taskSeconds: 0.5))
        show(HydraStreamView(page: page))
        page.append("<p id=r></p><script>while (true) {}</script><script>document.getElementById('r').textContent = 'ran'</script>")
        page.finish()
        try await wait("load") { page.loaded }
        XCTAssertEqual(page.text(ofElementID: "r"), "ran")
        page.close()
    }
}
