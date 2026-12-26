import XCTest
@testable import HydraDOM

/// Stream pages opened, run (parser-blocking scripts, a timer, a typed edit), closed or only dropped, again and again.
///
/// Root cause of the old abort ("pointer being freed was not allocated" in `TaskLocal::StopLookupScope`): every XCTest
/// method, sync or async, runs (and spins the main run loop) inside `XCTSwiftErrorObservation._observeErrors`, which
/// binds a task-local synchronously on the main thread. A MainActor-isolated class (the package's default isolation
/// gives implicit deinits the isolated hop) freed there takes `swift_task_deinitOnExecutor`'s inline path with no
/// current task, whose stop-lookup marker is freed with the wrong allocator: a Swift concurrency runtime bug in the
/// OS (iOS 26.2 runtime: aborts; iOS 27.1: fixed, this test passes; fix: "MarkerItem::create to use malloc when
/// there's no task"). An app hits it only if code binds a task-local synchronously around the place the last
/// release happens on an OS with the bug; nothing in the app or package does, so closing / dropping pages (HydraAnswer,
/// HydraStreamPage.close, deinit) is safe there. Run hosted tests that free pages on an iOS 26.4+ runtime.
@MainActor
final class StreamPageLifecycleTests: XCTestCase {
    static let html = """
    <style>p { margin: 0 }</style><p id="t">loading</p><input id="i" value="a">
    <script>document.getElementById('t').textContent = 'ran ' + (1 + 1);</script>
    <script>setTimeout(function () { document.body.setAttribute('data-timer', '1'); }, 10);</script>
    """

    private func spin(_ seconds: TimeInterval, until done: () -> Bool = { false }) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !done() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testOpenRunCloseRepeatedly() async throws {
        if #unavailable(iOS 26.4) {
            throw XCTSkip("the iOS < 26.4 concurrency runtime aborts freeing MainActor objects under XCTest's task-local scope")
        }
        for round in 0..<12 {
            var page: HydraStreamPage? = HydraStreamPage()
            weak var weakPage = page
            page!.append(Self.html)
            page!.finish()
            await spin(10) { page!.text(ofElementID: "t") == "ran 2" }
            XCTAssertEqual(page!.text(ofElementID: "t"), "ran 2", "round \(round)")
            if round % 2 == 0 { page!.simulateUserEdit(elementID: "i", value: "typed \(round)") }
            await spin(0.05)
            if round % 3 != 2 { page!.close() }   // every third page is only dropped (deinit closes it)
            page = nil
            await spin(0.2) { weakPage == nil }
        }
        await spin(0.5)   // late page-thread callbacks into freed pages
    }
}
