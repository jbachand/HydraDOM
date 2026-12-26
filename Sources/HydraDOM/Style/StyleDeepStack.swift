import Foundation

// Whole-document walks vs. threads whose stack we do not size (main-thread stack fix).
//
// **The iPhone's main thread has a 1 MB stack** (1008 KB usable; secondary pthreads and GCD workers 512 KB). The
// simulator's main thread has 8 MB, so a walk that needs stack proportional to document depth passes every simulator
// run and dies on the phone: a search site's results document is ~47 block levels deep, and the forced layout flush a
// script triggers (`getBoundingClientRect`, …) restyled it on the main thread —
// `StyleResolver.resolveIncremental(node:)` at 14.4 KB per level in the Release device build, 59 levels, on top of ~40
// interpreter frames: "Thread stack size exceeded" on an earlier build, both engines.
//
// Rule: nothing that walks the document may need stack proportional to its
// depth on a thread whose stack we do not control. Style does both halves:
// its walks are iterative (flat frames, explicit stacks), and every
// whole-document style entry point runs through `StyleDeepStack.run`, which
// executes the body inline on a thread with ≥ `minimumHeadroom` of stack left
// (the 64 MB layout/style threads) and otherwise on one persistent 64 MB
// worker while the caller blocks — the flush is synchronous for the caller
// anyway, so nothing else can touch the DOM meanwhile. The body must never
// call into JS or hop to the main actor (it would deadlock the blocked caller).
nonisolated enum StyleDeepStack {
    /// Stack of the worker thread; the same 64 MB as
    /// `CSSLayoutEngine.layoutStackSize` (Style must not depend on Layout).
    static let workerStackSize = 64 * 1024 * 1024
    /// Callers with less stack left than this run the body on the worker. The
    /// main thread (1 MB phone, 8 MB simulator), GCD workers (512 KB) and the
    /// JS threads all do; the 64 MB layout/style threads do not.
    static let minimumHeadroom = 16 * 1024 * 1024
    /// `HYDRADOM_DEEP_STACK=0`: A/B switch — run inline everywhere (the old behaviour).
    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_DEEP_STACK"] != "0"

    /// Bytes of stack left below the caller's frame on the current thread
    /// (pthread bounds; the stack grows down from `stackaddr`).
    @inline(never)
    static func headroom() -> Int {
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let size = UInt(pthread_get_stacksize_np(thread))
        var marker: UInt8 = 0
        let here = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        let bottom = top &- size
        return here > bottom ? Int(here - bottom) : 0
    }

    /// Runs `body` on a thread with a deep stack: inline when this thread has
    /// `minimumHeadroom` left, else on the worker (the caller waits).
    static func run<T>(_ body: () -> T) -> T {
        if !enabled || headroom() >= minimumHeadroom || Worker.isCurrent { return body() }
        return withoutActuallyEscaping(body) { escapable in
            Worker.shared.runSync(escapable)
        }
    }

    /// One persistent 64 MB thread. Jobs are serialised (a second caller waits
    /// for the first); the worker never takes the lock itself (`isCurrent`).
    nonisolated private final class Worker: @unchecked Sendable {
        static let shared = Worker()
        private static let key = "rn.StyleDeepStack.worker"
        static var isCurrent: Bool { Thread.current.threadDictionary[key] != nil }

        private let callers = NSLock()
        private let jobReady = DispatchSemaphore(value: 0)
        private let jobDone = DispatchSemaphore(value: 0)
        private var job: (() -> Void)?

        private init() {
            let thread = Thread { [unowned self] in
                Thread.current.threadDictionary[Self.key] = true
                while true {
                    self.jobReady.wait()
                    self.job?()
                    self.job = nil
                    self.jobDone.signal()
                }
            }
            thread.stackSize = StyleDeepStack.workerStackSize
            thread.qualityOfService = .userInteractive
            thread.name = "StyleDeepStack"
            thread.start()
        }

        func runSync<T>(_ body: @escaping () -> T) -> T {
            callers.lock()
            defer { callers.unlock() }
            var result: T?
            job = { result = body() }
            jobReady.signal()
            jobDone.wait()
            return result!
        }
    }
}

nonisolated extension HNode {
    /// This node and its descendants in tree order (pre-order), with an explicit stack: a walk that may run on the main
    /// thread must not recurse per level (main-thread stack fix). Children are read after `visit` returns, as in `func
    /// walk(n) { …; for c in n.children { walk(c) } }`.
    func forEachInTreeOrder(_ visit: (HNode) -> Void) {
        var pending: [HNode] = [self]
        while let node = pending.popLast() {
            visit(node)
            pending.append(contentsOf: node.children.reversed())
        }
    }
}
