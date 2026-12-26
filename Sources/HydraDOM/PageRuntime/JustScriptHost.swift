// JustScriptHost.swift — HOST-13 (JeffJS docs/JUST_PORT.md): a small main-thread script host on the Just engine,
// written against JustCompat's JeffJS names (`eval(input:…)`, `getGlobalObject`, `setPropertyFunc`, `toSwiftString`,
// `getException`, `freeValue`), with Just's timers driven from the main queue. It is the Just side of the call sites
// that `JSEngineSite.runsOnJust` routes to Just (today: HydraDOM's launch scene, HydraBootHost.swift); everything
// else the Just choice runs falls back to JeffJS (JSEngineSite in renderengine/JS/PageThread.swift says why).
//
// Contract (the same as JeffJSEnvironment's, which HydraBootHost used alone before): `eval` returns the completion
// value's ToString or the exception's text; `registerNativeFunction(name)` takes the call's arguments as strings and
// returns a string (nil = undefined). A runtime of its own (`globalScope` .none: the language, setTimeout / setInterval
// / queueMicrotask, no DOM); it never touches the page's JeffJS host actor, so it runs whatever the page thread does.

import Foundation
import Just

final class JustScriptHost {
    enum EvalResult {
        case success(String)
        case exception(String)
    }

    private let rt: JustRuntime
    private let ctx: JustContext
    private var pump: DispatchWorkItem?
    /// An exception a timer callback or microtask did not catch (HTML "report an exception").
    var onUncaughtError: ((String) -> Void)?

    init(consoleMessage: ((_ level: String, _ message: String) -> Void)? = nil) {
        rt = JustRuntime()
        ctx = rt.newContext()
        if let consoleMessage {
            rt.consoleSink = { m in consoleMessage(m.level.rawValue, m.text) }
        }
        ctx.installTimers()
        rt.onError = { [weak self, unowned ctx] e in
            let text = ctx.errorText(e) ?? "exception"
            self?.onUncaughtError?(text)
        }
    }

    /// `name(...args)` on the global object calls `body` with the arguments' ToString.
    func registerNativeFunction(_ name: String, _ body: @escaping ([String]) -> String?) {
        let global = ctx.getGlobalObject()
        defer { global.freeValue() }
        ctx.setPropertyFunc(obj: global, name: name, fn: { c, _, args in
            let strings = args.map { c.toSwiftString($0) ?? "" }
            guard let r = body(strings) else { return .undefined }
            return c.newStringValue(r)
        }, length: 0)
    }

    /// Runs `source` as a global script, then a microtask checkpoint; timers it armed fire from the main queue.
    func eval(_ source: String, filename: String) -> EvalResult {
        defer { schedulePump() }
        let v = ctx.eval(input: source, filename: filename, evalFlags: JS_EVAL_TYPE_GLOBAL)
        if v.isException {
            let e = ctx.getException()
            defer { e.freeValue() }
            return .exception(ctx.errorText(e) ?? "exception")
        }
        defer { v.freeValue() }
        let text = ctx.toSwiftString(v) ?? ""
        _ = rt.executePendingJobs()
        return .success(text)
    }

    /// Arms one main-queue wake-up at the earliest timer's deadline (Just's clock is milliseconds).
    private func schedulePump() {
        pump?.cancel()
        pump = nil
        guard let deadline = rt.nextTimerDeadline else { return }
        let delay = max(0, deadline - rt.clock.now) / 1000
        let item = DispatchWorkItem { [weak self] in self?.runDueTimers() }
        pump = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Every due timer (each turn ends with a microtask checkpoint), then the next wake-up.
    private func runDueTimers() {
        pump = nil
        JustCompat.bind(ctx)
        while rt.tick() {}
        schedulePump()
    }
}
