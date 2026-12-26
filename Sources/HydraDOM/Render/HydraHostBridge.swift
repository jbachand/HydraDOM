#if canImport(UIKit) && !os(watchOS)
import Foundation
import Just
import Synchronization

// MARK: - HydraHostBridge: what a streamed page may ask of the app, and how long it may run (2026-12-23, answer SDK)
//
// The page's side of `HydraAnswer`, on the page thread:
//   * `app.send(name, data)`: a frozen object with one function. `data` crosses as JSON text; the page gets no
//     native object. A call is delivered only within `gestureWindow` of the user's last tap or typing in this page,
//     so model-written code cannot act by itself on load or from a timer.
//   * `alert()` goes to the app without blocking the script; `confirm()` / `prompt()` answer as dismissed, with a
//     console warning.
//   * `HydraScriptLimits`: the thread CPU time one task may take (time parked waiting for main does not count) and
//     the runtime's memory. A task over its time is terminated (uncatchable); after `maxStrikes` such tasks every
//     later script is terminated at once, so a `setInterval` with an endless loop cannot keep the thread busy.

/// Limits for page scripts. `.none` = the engine's own.
nonisolated public struct HydraScriptLimits: Sendable {
    /// CPU seconds one task (a script, a tap's handlers, a timer) may take; 0 = no limit.
    public var taskSeconds: Double
    /// Bytes the page's JavaScript heap may hold; 0 = no limit.
    public var memoryBytes: Int
    public init(taskSeconds: Double = 0, memoryBytes: Int = 0) {
        self.taskSeconds = taskSeconds
        self.memoryBytes = memoryBytes
    }
    public static let none = HydraScriptLimits()
    /// For model-written answers: 2 s a task, 128 MB.
    public static let answer = HydraScriptLimits(taskSeconds: 2, memoryBytes: 128 << 20)
}

nonisolated final class HydraHostBridge: JustDialogHost, @unchecked Sendable {
    /// Counts entries into page JS (`HydraMainStall.js`): the time limit starts over at each.
    static let taskEpoch = Atomic<UInt64>(0)
    static let gestureWindow = 5.0
    static let maxStrikes = 3
    static let maxPayload = 64 << 10

    // Set on main before the page exists.
    var limits = HydraScriptLimits.none
    nonisolated(unsafe) var onAlert: (@MainActor (String) -> Void)?
    nonisolated(unsafe) var onAction: (@MainActor (_ name: String, _ json: String) -> Void)?

    // Page thread.
    private var warn: (String) -> Void = { _ in }
    private var epoch: UInt64 = .max
    private var taskStart = 0.0
    private var strikes = 0
    private var struckEpoch: UInt64 = .max
    private var lastInput = -Double.infinity
    /// A script was just terminated: the next interrupt check belongs to the next script of the same task (the engine
    /// polls no hook while an uncatchable termination unwinds), which gets its own budget.
    private var restartAfterStrike = false
    /// `HYDRADOM_SCRIPT_BUDGET_LEGACY=1`: one budget per task, so a terminated inline script also stopped the
    /// next inline script of the same load (old behaviour). `HYDRADOM_SCRIPT_BUDGET_DEBUG=1` logs restarts.
    static let perScriptBudgetLegacy = ProcessInfo.processInfo.environment["HYDRADOM_SCRIPT_BUDGET_LEGACY"] == "1"
    static let budgetDebug = ProcessInfo.processInfo.environment["HYDRADOM_SCRIPT_BUDGET_DEBUG"] == "1"

    private static func cpuNow() -> Double {
        var t = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)
        return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9
    }

    /// Before the page host is made: the time limit.
    func install(_ hooks: inout JustPageHost.Hooks) {
        guard limits.taskSeconds > 0 else { return }
        hooks.interrupt = { [weak self] in self?.overTime() ?? false }
    }

    private func overTime() -> Bool {
        if strikes >= Self.maxStrikes { return true }
        let now = Self.cpuNow()
        let e = Self.taskEpoch.load(ordering: .relaxed)
        if e != epoch { epoch = e; taskStart = now; restartAfterStrike = false; return false }
        if restartAfterStrike {
            // Safari's watchdog times each script: the script after a terminated one starts from zero.
            restartAfterStrike = false
            taskStart = now
            struckEpoch = .max
            if Self.budgetDebug { Swift.print("[HydraScriptLimits] new budget for the next script of the same task") }
            return false
        }
        guard now - taskStart > limits.taskSeconds else { return false }
        if struckEpoch != e {
            struckEpoch = e
            strikes += 1
            warn(strikes >= Self.maxStrikes ? "scripts turned off: too many ran over the time limit"
                                            : "script stopped: it ran longer than \(limits.taskSeconds) s")
            if !Self.perScriptBudgetLegacy { restartAfterStrike = true }
        }
        return true
    }

    func noteUserInput() { lastInput = ProcessInfo.processInfo.systemUptime }
    /// A tap or typing within the last second (media may start audibly, as the browser's user activation).
    var hadRecentUserInput: Bool { ProcessInfo.processInfo.systemUptime - lastInput < 1 }

    /// Once the page's context exists. `exposesApp: false` (a browser page): dialogs only, no `app` global, so the
    /// page sees the window Safari gives it.
    func attach(to page: JustPageHost, exposesApp: Bool = true, warn: @escaping (String) -> Void) {
        self.warn = warn
        guard let ctx = page.context else { return }
        ctx.window.dialogs = self
        guard exposesApp else { return }
        ctx.registerNativeFunction("__hydraSend", length: 2) { [weak self] ctx, _, args in
            let ok = self?.send(args.count > 0 ? ctx.string(of: args[0]) : nil, args.count > 1 ? ctx.string(of: args[1]) : nil) ?? false
            return .bool(ok)
        }
        // Configurable and writable, so a page's own `let app` or `var app` still works.
        _ = page.evaluate("""
        (function () {
          var send = globalThis.__hydraSend, stringify = JSON.stringify;
          delete globalThis.__hydraSend;
          var app = Object.freeze({ send: function send_(name, data) {
            var json = stringify(data === undefined ? null : data);
            return send(String(name), json === undefined ? 'null' : json);
          } });
          Object.defineProperty(globalThis, 'app', { value: app, writable: true, configurable: true, enumerable: false });
        })();
        """, filename: "hydra-answer.js")
    }

    private func send(_ name: String?, _ json: String?) -> Bool {
        guard let name, !name.isEmpty, let json else { return false }
        guard json.utf8.count <= Self.maxPayload else { warn("app.send(\"\(name)\") ignored: more than 64 KB"); return false }
        guard ProcessInfo.processInfo.systemUptime - lastInput <= Self.gestureWindow else {
            warn("app.send(\"\(name)\") ignored: it did not follow a tap or typing")
            return false
        }
        nonisolated(unsafe) let deliver = onAction
        HostHop.toMain { deliver?(name, json) }
        return true
    }

    // MARK: JustDialogHost

    func alert(_ message: String) {
        nonisolated(unsafe) let deliver = onAlert
        HostHop.toMain { deliver?(message) }
    }
    func confirm(_ message: String) -> Bool { warn("confirm() is not supported here: \(message)"); return false }
    func prompt(_ message: String, defaultValue: String) -> String? { warn("prompt() is not supported here: \(message)"); return nil }
}
#endif
